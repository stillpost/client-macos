// Groups (§32.1): membership as a hash-chained state the group's admin
// publishes, sender keys handed pairwise, and letters sealed under the
// sender's chain. The crypto lives in the protocol core - this file is
// the vault records, the wire flows, and the diffs that render as group
// events. Flow mirrors the web client op for op: create, invite, add,
// remove, rename, leave, receive state, receive sender keys, hold late
// letters for chains that have not arrived yet.

import Foundation
import SPCore

struct GroupMember: Codable, Equatable {
    let account_id: String
    let server_id: String
    let host: String
    let username: String
    let role: Int
}

struct GroupState: Codable {
    let group_id: String
    let epoch: Int
    var name: String
    var members: [GroupMember]
    let created_at: Int
    var prev_hash: String?
}

/// A sending or receiving chain, kept as raw JSON so the core's fields
/// round-trip losslessly; the few fields the client acts on are decoded
/// alongside.
struct GroupChain: Codable {
    let chain_id: String
    let group_id: String
    var owner_account: String?
    var owner_device: String?
    let epoch: Int
    var iteration: Int?
    var createdAt: Int?
    var receivedAt: Int?
}

struct MailGroup: Codable {
    let id: String
    var relayId: String
    var state: GroupState
    var payload: String
    var hash: String
    var parentPayload: String?
    var chains: [String: String]
    var devices: [String: [String]]
    var myChain: String?
    var myChainMeta: GroupChain?
    var removed: Bool
    var needsRotation: Bool
    var addedBy: String?

    func chainJSON(_ raw: String) -> [String: Any]? {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj
    }

    var myChainArgs: [String: Any]? { myChain.flatMap(chainJSON) }

    func member(_ account: String) -> GroupMember? {
        state.members.first { $0.account_id == account }
    }
}

enum Groups {
    static let rotateAfterMessages = 1000
    static let rotateAfterSeconds = 7 * 86_400
    static let ctState = 64
    static let ctSenderKey = 65
    static let ctText = 66

    static func convId(_ groupId: String) -> String { "group:\(groupId)" }
}

extension AppModel {
    var myAccount: String { identity?.account_id ?? "" }

    // MARK: Create

    @discardableResult
    func createGroup(name: String, addresses: [String]) async throws -> String {
        guard let relay = relay, let id = identity else { throw RelayError.unreachable("Create an account on this relay first.") }
        var members: [GroupMember] = [GroupMember(account_id: id.account_id, server_id: relay.id, host: relay.host, username: relay.account!.username, role: 1)]
        for raw in addresses {
            let address = raw.contains("@") ? raw.trimmingCharacters(in: .whitespaces) : "\(raw.trimmingCharacters(in: .whitespaces))@\(relay.host)"
            let b = try await lookup(address)
            let user = String(address[..<(address.lastIndex(of: "@") ?? address.startIndex)])
            if b["account_id"] as? String == id.account_id || members.contains(where: { $0.account_id == b["account_id"] as? String }) { continue }
            if let accountId = b["account_id"] as? String, let root = b["root_spki"] as? String, vault.contacts[address] == nil {
                vault.contacts[address] = Contact(id: address, accountId: accountId, rootSpki: root, username: user)
                await ingestSenderProfile(b["profile"] as? String, root: b["root_spki"] as? String ?? "", address: address)
            }
            members.append(GroupMember(account_id: b["account_id"] as? String ?? "", server_id: relay.id, host: relay.host, username: user, role: 0))
        }
        guard members.count >= 2 else { throw RelayError.unreachable("Add at least one other person.") }
        let groupId = (try Core.call("random_id", ["len": 48])) as? String ?? ""
        let enc = try Core.callObject("group_encode_state", [
            "state": [
                "group_id": groupId, "epoch": 0, "name": name,
                "members": members.map { JSONValue.of($0) },
                "created_at": Int(Date().timeIntervalSince1970),
            ] as [String: Any],
        ])
        let state = try JSONDecoder().decode(GroupState.self, from: JSONSerialization.data(withJSONObject: enc["state"] as! [String: Any]))
        let g = MailGroup(
            id: groupId, relayId: relay.id, state: state,
            payload: enc["payload"] as? String ?? "", hash: enc["hash"] as? String ?? "",
            parentPayload: nil, chains: [:], devices: [:], myChain: nil, myChainMeta: nil,
            removed: false, needsRotation: false, addedBy: nil
        )
        vault.groups[groupId] = g
        vault.conversations[Groups.convId(groupId)] = Conversation(
            id: Groups.convId(groupId), relayId: relay.id, contactId: "",
            messages: [], updatedAt: Int(Date().timeIntervalSince1970), unread: nil, groupId: groupId
        )


        groupEvent(groupId, "You created “\(state.name)”.")
        selectedConversation = Groups.convId(groupId)
        vault.save()
        let created = vault.groups[groupId]!
        try await broadcastState(created, contentType: Groups.ctState)
        try await rotateChain(created)
        return Groups.convId(groupId)
    }

    // MARK: State changes

    /// Admin: publishes the next state (§32.1.3) and applies it locally.
    private func commitState(_ g: inout MailGroup, next: (name: String?, members: [GroupMember]?)) async throws {
        guard g.member(myAccount)?.role == 1 else { throw RelayError.unreachable("Only group admins can change the group.") }
        let removedOld = g.state.members
        let enc = try Core.callObject("group_encode_state", [
            "state": [
                "group_id": g.id, "epoch": g.state.epoch + 1,
                "prev_hash": g.hash,
                "name": next.name ?? g.state.name,
                "members": (next.members ?? g.state.members).map { JSONValue.of($0) },
                "created_at": Int(Date().timeIntervalSince1970),
            ] as [String: Any],
        ])
        let state = try JSONDecoder().decode(GroupState.self, from: JSONSerialization.data(withJSONObject: enc["state"] as! [String: Any]))
        let before = g.state
        g.parentPayload = g.payload
        g.state = state
        g.payload = enc["payload"] as? String ?? ""
        g.hash = enc["hash"] as? String ?? ""
        let added = state.members.filter { m in !before.members.contains(where: { $0.account_id == m.account_id }) }
        let gone = before.members.filter { m in !state.members.contains(where: { $0.account_id == m.account_id }) }
        let who = "You"
        if before.name != state.name { groupEvent(g.id, "\(who) renamed the group “\(state.name)”.") }
        for m in added { groupEvent(g.id, "\(who) added \(m.username).") }
        for m in gone { groupEvent(g.id, "\(who) removed \(m.username).") }
        if gone.count > 0 { g.needsRotation = true }
        vault.groups[g.id] = g
        vault.save()
        // Everyone still in, plus the removed (they must learn they are out).
        let payload = g.payload
        for m in removedOld where m.account_id != myAccount {
            if let live = vault.groups[g.id] { _ = try? await sendPairwise(live, m, Groups.ctState, payload) }
        }
        let live = vault.groups[g.id]!
        // New members need this device's current chain.
        if added.count > 0, let chain = live.myChain, !live.needsRotation {
            let body = (try Core.call("group_sender_key", ["chain": live.chainJSON(chain) ?? [:]])) as? String ?? ""
            for m in added where m.account_id != myAccount {
                if let live = vault.groups[g.id] { _ = try? await sendPairwise(live, m, Groups.ctSenderKey, body) }
            }
        }
        if live.needsRotation, let current = vault.groups[g.id] { try await rotateChain(current) }
    }

    func addToGroup(_ groupId: String, address: String) async throws {
        guard var g = vault.groups[groupId] else { return }
        let relay = vault.relays.first { $0.id == g.relayId } ?? relay
        guard let relay else { return }
        let full = address.contains("@") ? address : "\(address)@\(relay.host)"
        let b = try await lookup(full)
        let user = String(full[..<(full.lastIndex(of: "@") ?? full.startIndex)])
        if g.state.members.contains(where: { $0.account_id == b["account_id"] as? String }) { return }
        if let accountId = b["account_id"] as? String, let root = b["root_spki"] as? String, vault.contacts[full] == nil {
            vault.contacts[full] = Contact(id: full, accountId: accountId, rootSpki: root, username: user)
            await ingestSenderProfile(b["profile"] as? String, root: b["root_spki"] as? String ?? "", address: full)
        }
        var members = g.state.members
        members.append(GroupMember(account_id: b["account_id"] as? String ?? "", server_id: relay.id, host: relay.host, username: user, role: 0))
        try await commitState(&g, next: (nil, members))
    }

    func removeFromGroup(_ groupId: String, member: GroupMember) async throws {
        guard var g = vault.groups[groupId] else { return }
        var members = g.state.members.filter { $0.account_id != member.account_id }
        guard members.count != g.state.members.count else { return }
        try await commitState(&g, next: (nil, members))
    }

    func renameGroup(_ groupId: String, to newName: String) async throws {
        guard var g = vault.groups[groupId] else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        try await commitState(&g, next: (trimmed, nil))
    }

    func leaveGroup(_ groupId: String) async throws {
        guard var g = vault.groups[groupId] else { return }
        let members = g.state.members.filter { $0.account_id != myAccount }
        guard !members.isEmpty else {
            // The last one out deletes the group locally.
            vault.groups[groupId] = nil
            vault.conversations[Groups.convId(groupId)] = nil
            vault.save()
            return
        }
        try await commitState(&g, next: (nil, members))
        vault.groups[groupId] = nil
        vault.conversations[Groups.convId(groupId)] = nil
        vault.save()
    }

    // MARK: Chains

    func rotateChain(_ g: MailGroup) async throws {
        var live = g
        let chain = try Core.callObject("group_new_chain", ["group_id": live.id, "epoch": live.state.epoch])
        var meta = try JSONDecoder().decode(GroupChain.self, from: JSONSerialization.data(withJSONObject: chain))
        meta.createdAt = Int(Date().timeIntervalSince1970)
        live.myChain = Self.jsonString(chain)
        live.myChainMeta = meta
        live.needsRotation = false
        vault.groups[live.id] = live
        vault.save() // the key exists locally before anyone can use it
        let body = (try Core.call("group_sender_key", ["chain": chain])) as? String ?? ""
        for m in live.state.members where m.account_id != myAccount {
            if let current = vault.groups[live.id] { _ = try? await sendPairwise(current, m, Groups.ctSenderKey, body) }
        }
    }

    // MARK: Sending

    func sendGroup(_ convId: String, _ text: String) async throws {
        guard var conv = vault.conversations[convId], let gid = conv.groupId,
              var g = vault.groups[gid], !g.removed else { return }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        guard let id = identity else { throw RelayError.unreachable("No identity.") }
        let localId = "local-\(UUID().uuidString)"
        var m = Message(id: localId, from: "me", text: body, at: Int(Date().timeIntervalSince1970), state: "sending")
        m.sender = myAccount
        conv.messages.append(m)
        conv.updatedAt = m.at
        vault.conversations[convId] = conv
        vault.save()
        do {
            // Rotate on age, count, or epoch drift.
            var rotate = false
            if let c = g.myChainMeta {
                if c.epoch > g.state.epoch || (c.iteration ?? 0) >= Groups.rotateAfterMessages
                    || Int(Date().timeIntervalSince1970) - (c.createdAt ?? 0) > Groups.rotateAfterSeconds { rotate = true }
            } else { rotate = true }
            if rotate || g.needsRotation, let current = vault.groups[gid] { try await rotateChain(current) }
            g = vault.groups[gid]!
            guard let chainArgs = g.myChainArgs else { throw RelayError.unreachable("No sending chain.") }
            // Recipient devices per member, grouped by relay.
            var byRelay: [String: [[String: Any]]] = [:]
            var missed: [String] = []
            for mem in g.state.members {
                if mem.account_id == myAccount { continue }
                guard let mrelay = vault.relays.first(where: { $0.id == mem.server_id }), mrelay.account != nil else {
                    missed.append("\(mem.username) (add \(mem.host))")
                    continue
                }
                var devs = g.devices[mem.account_id] ?? []
                if devs.isEmpty {
                    let b = try await lookup("\(mem.username)@\(mrelay.host)")
                    guard b["account_id"] as? String == mem.account_id else { throw RelayError.unreachable("\(mem.username)@\(mrelay.host) now belongs to a different account.") }
                    devs = ((b["devices"] as? [[String: Any]]) ?? []).map { $0["device_id"] as? String ?? "" }.filter { !$0.isEmpty }
                    g.devices[mem.account_id] = devs
                }
                byRelay[mrelay.id, default: []].append(contentsOf: devs.map { ["account_id": mem.account_id, "device_id": $0, "server_id": mrelay.id] })
            }
            let recipients = byRelay.values.flatMap { $0 }
            guard !recipients.isEmpty else { throw RelayError.unreachable(missed.isEmpty ? "There is nobody else in this group." : "Nobody here is reachable: \(missed.joined(separator: ", ")).") }
            let sealed = try Core.callObject("seal_group", [
                "identity": JSONValue.of(id),
                "chain": chainArgs,
                "text": body,
                "manifest": NSNull(),
                "locations": [] as [Any],
                "recipients": recipients,
                "now": Int(Date().timeIntervalSince1970),
                "ttl": 7 * 86_400,
            ])
            // Persist the advanced chain before anything leaves: no key is reused.
            if let newChain = sealed["chain"] as? [String: Any] {
                var meta = try JSONDecoder().decode(GroupChain.self, from: JSONSerialization.data(withJSONObject: newChain))
                meta.createdAt = g.myChainMeta?.createdAt
                g.myChain = Self.jsonString(newChain)
                g.myChainMeta = meta
                vault.groups[gid] = g
                vault.save()
            }
            var ok = 0
            for rid in byRelay.keys {
                guard let r = vault.relays.first(where: { $0.id == rid }) else { continue }
                let envs = (sealed["envelopes"] as? [[String: Any]] ?? []).filter { $0["server_id"] as? String == rid }.compactMap { $0["envelope"] as? String }
                guard !envs.isEmpty else { continue }
                let res = try await RelayTransport.control(id, r.info, r.url, Op.send, ["envelopes": envs])
                ok += ((res["results"] as? [[String: Any]]) ?? []).filter { $0["status_name"] as? String == "OK" }.count
            }
            guard ok > 0 else { throw RelayError.unreachable("No member's relay accepted the letter.") }
            if let mid = (sealed["envelopes"] as? [[String: Any]])?.first?["message_id"] as? String {
                if var c2 = vault.conversations[convId], let idx = c2.messages.firstIndex(where: { $0.id == localId }) {
                    c2.messages[idx].id = mid
                    c2.messages[idx].state = "sent"
                    vault.conversations[convId] = c2
                }
            }
            if !missed.isEmpty {
                if var c2 = vault.conversations[convId], let idx = c2.messages.firstIndex(where: { $0.id == (sealed["envelopes"] as? [[String: Any]])?.first?["message_id"] as? String }) {
                    c2.messages[idx].detail = "Not delivered to \(missed.joined(separator: ", "))."
                    vault.conversations[convId] = c2
                }
            }
        } catch {
            if var c2 = vault.conversations[convId], let idx = c2.messages.firstIndex(where: { $0.id == localId }) {
                c2.messages[idx].state = "failed"
                c2.messages[idx].error = String(describing: error)
                vault.conversations[convId] = c2
                vault.save()
            }
            throw error
        }
    }

    // MARK: Receiving

    func receiveGroupState(relayIndex: Int, msg: [String: Any]) async {
        guard let relay = vault.relays.indices.contains(relayIndex) ? vault.relays[relayIndex] : nil else { return }
        let gid = msg["conversation_id"] as? String ?? ""
        let body = msg["body"] as? String ?? ""
        let sender = msg["sender_account_id"] as? String ?? ""
        do {
            let existing = vault.groups[gid]
            let res = try Core.callObject("group_accept_state", [
                "current": existing?.payload ?? NSNull(),
                "parent": existing?.parentPayload ?? NSNull(),
                "payload": body,
                "sender": sender,
                "me": myAccount,
            ])
            guard res["accepted"] as? Bool == true else { return }
            let stateData = try JSONSerialization.data(withJSONObject: res["state"] as! [String: Any])
            let state = try JSONDecoder().decode(GroupState.self, from: stateData)
            let by = state.members.first { $0.account_id == sender }?.username ?? existing?.member(sender)?.username ?? "Someone"
            if existing == nil {
                var g = MailGroup(
                    id: state.group_id, relayId: relay.id, state: state,
                    payload: res["payload"] as? String ?? "", hash: res["hash"] as? String ?? "",
                    parentPayload: nil, chains: [:], devices: [:], myChain: nil, myChainMeta: nil,
                    removed: false, needsRotation: false, addedBy: sender
                )
                // Orphaned sender keys for a group that arrives late.
                for ch in vault.orphanChains where ch.groupId == gid {
                    g.chains[ch.chainId] = ch.raw
                }
                vault.orphanChains.removeAll { $0.groupId == gid }
                vault.groups[gid] = g
                if vault.conversations[Groups.convId(gid)] == nil {
                    vault.conversations[Groups.convId(gid)] = Conversation(
                        id: Groups.convId(gid), relayId: relay.id, contactId: "",
                        messages: [],
                        updatedAt: msg["created_at"] as? Int ?? Int(Date().timeIntervalSince1970), unread: nil, groupId: gid
                    )


                }
                groupEvent(gid, "\(by) added you to “\(state.name)”. You can see everyone in the member list; verify the people you don't know yet.", at: msg["created_at"] as? Int)
                let convKey = Groups.convId(gid)
                if var cv = vault.conversations[convKey] {
                    cv.unread = (cv.unread ?? 0) + 1
                    vault.conversations[convKey] = cv
                }
                retryHeld()
                vault.save()
                return
            }
            var g = existing!
            let before = g.state
            if res["reason"] as? String != "fork_won" { g.parentPayload = g.payload }
            g.state = state
            g.payload = res["payload"] as? String ?? ""
            g.hash = res["hash"] as? String ?? ""
            let added = state.members.filter { m in !before.members.contains(where: { $0.account_id == m.account_id }) }
            let gone = before.members.filter { m in !state.members.contains(where: { $0.account_id == m.account_id }) }
            if before.name != state.name { groupEvent(gid, "\(by) renamed the group “\(state.name)”.") }
            for m in added { groupEvent(gid, "\(by) added \(m.username).") }
            for m in gone {
                if m.account_id == myAccount {
                    g.removed = true
                    g.myChain = nil
                    g.myChainMeta = nil
                    groupEvent(gid, "\(by) removed you from the group. You won't receive anything new.")
                } else {
                    groupEvent(gid, "\(by) removed \(m.username).")
                    g.chains = g.chains.filter { entry in
                        guard let raw = g.chainJSON(entry.value), let owner = raw["owner_account"] as? String else { return true }
                        return owner != m.account_id
                    }
                }
            }
            if !g.removed {
                if gone.count > 0 { g.needsRotation = true }
                if added.count > 0, g.myChain != nil, !g.needsRotation {
                    let chainBody = (try Core.call("group_sender_key", ["chain": g.myChainArgs ?? [:]])) as? String ?? ""
                    for m in added where m.account_id != myAccount {
                        _ = try? await sendPairwise(g, m, Groups.ctSenderKey, chainBody)
                    }
                }
                if g.needsRotation { try? await rotateChain(g) }
            }
            vault.groups[gid] = g
            vault.save()
        } catch {
            // Malformed or stale state: dropped. The next epoch will land.
        }
    }

    func receiveSenderKey(msg: [String: Any]) {
        guard let body = msg["body"] as? String else { return }
        do {
            let ch = try Core.callObject("group_parse_sender_key", [
                "body": body,
                "owner_account": msg["sender_account_id"] as? String ?? "",
                "owner_device": msg["sender_device_id"] as? String ?? "",
            ])
            let gid = ch["group_id"] as? String ?? ""
            guard gid == msg["conversation_id"] as? String else { return }
            var meta = try JSONDecoder().decode(GroupChain.self, from: JSONSerialization.data(withJSONObject: ch))
            meta.receivedAt = Int(Date().timeIntervalSince1970)
            guard var g = vault.groups[gid] else {
                vault.orphanChains.append(OrphanChain(chainId: meta.chain_id, groupId: gid, relayId: msg["sender_server_id"] as? String ?? "", item: nil, raw: Self.jsonString(ch), heldAt: Int(Date().timeIntervalSince1970)))
                if vault.orphanChains.count > 200 { vault.orphanChains.removeFirst(vault.orphanChains.count - 200) }
                vault.save()
                return
            }
            guard g.state.members.contains(where: { $0.account_id == meta.owner_account }) else { return }
            g.chains[meta.chain_id] = Self.jsonString(ch)
            // Keep only the newest few chains per device; old ones serve late texts.
            let mine: [(String, GroupChain)] = g.chains.compactMap { _, raw -> (String, GroupChain)? in
                guard let obj = g.chainJSON(raw), let c = try? JSONDecoder().decode(GroupChain.self, from: JSONSerialization.data(withJSONObject: obj)) else { return nil }
                return (c.owner_device == meta.owner_device) ? (c.chain_id, c) : nil
            }
            for old in mine.dropFirst(3) { g.chains.removeValue(forKey: old.0) }
            vault.groups[gid] = g
            vault.save()
            retryHeld()
        } catch {
            // Not a sender key we can use; dropped.
        }
    }

    /// A group letter (CT 66) sealed under a member's sender key. The
    /// group is found by the chain that sealed it, not by an address.
    /// Returns true when the envelope is fully handled (delivered or
    /// held for a chain that has not arrived yet), so the fetch path
    /// can ack it.
    @discardableResult
    func receiveGroupText(relayIndex: Int, item: AppModel.FetchItem) async -> Bool {
        guard relayIndex < vault.relays.count else { return false }
        let relay = vault.relays[relayIndex]
        guard let id = identity else { return false }
        let chainId = (try? Core.call("group_chain_of", ["envelope": item.envelope])) as? String ?? ""
        guard !chainId.isEmpty else { return false }
        guard let found = vault.groups.values.first(where: { $0.chains[chainId] != nil }) else {
            if !vault.heldTexts.contains(where: { $0.item.envelope == item.envelope }) {
                vault.heldTexts.append(HeldText(chainId: chainId, relayId: relay.id, item: item, heldAt: Int(Date().timeIntervalSince1970)))
                if vault.heldTexts.count > 200 { vault.heldTexts.removeFirst(vault.heldTexts.count - 200) }
                vault.save()
            }
            return true
        }
        if found.removed { return true }
        var g = found
        do {
            let chains = g.chains.values.compactMap { g.chainJSON($0) }
            let out = try Core.callObject("open_group", [
                "identity": JSONValue.of(id),
                "item": JSONValue.of(item),
                "chains": chains,
                "state": JSONValue.of(g.state),
                "now": Int(Date().timeIntervalSince1970),
            ])
            // The chain advances on every received letter; keep the
            // same slot keyed by the key identifier.
            if let newChain = out["chain"] as? [String: Any] {
                g.chains[chainId] = Self.jsonString(newChain)
            }
            let sender = out["sender_account_id"] as? String ?? ""
            let mid = out["message_id"] as? String ?? ""
            let convId = Groups.convId(g.id)
            if var conv = vault.conversations[convId], !conv.messages.contains(where: { $0.id == mid }) {
                let mine = sender == myAccount
                var m = Message(
                    id: mid, from: mine ? "me" : "them",
                    text: out["text"] as? String ?? "",
                    at: out["created_at"] as? Int ?? Int(Date().timeIntervalSince1970),
                    state: mine ? "sent" : "received"
                )
                m.sender = sender
                conv.messages.append(m)
                conv.updatedAt = m.at
                if !mine, selectedConversation != convId {
                    conv.unread = (conv.unread ?? 0) + 1
                }
                vault.conversations[convId] = conv
            }
            vault.groups[g.id] = g
            vault.save()
            return true
        } catch {
            return false
        }
    }

    // MARK: Pairwise helpers

    /// Sends pairwise extension content (64/65) to every verified device
    /// of a member, on the relay the member is addressed on.
    @discardableResult
    func sendPairwise(_ g: MailGroup, _ member: GroupMember, _ contentType: Int, _ body: String) async throws -> Bool {
        guard let id = identity else { return false }
        guard let mrelay = vault.relays.first(where: { $0.id == member.server_id }), mrelay.account != nil else { return false }
        let b = try await lookup("\(member.username)@\(mrelay.host)")
        guard b["account_id"] as? String == member.account_id else {
            throw RelayError.unreachable("\(member.username)@\(mrelay.host) now belongs to a different account.")
        }
        if let accountId = b["account_id"] as? String, let root = b["root_spki"] as? String {
            let addr = "\(member.username)@\(mrelay.host)"
            if vault.contacts[addr] == nil {
                vault.contacts[addr] = Contact(id: addr, accountId: accountId, rootSpki: root, username: member.username)
            }
            await ingestSenderProfile(b["profile"] as? String, root: b["root_spki"] as? String ?? "", address: addr)
        }
        var live = vault.groups[g.id] ?? g
        live.devices[member.account_id] = ((b["devices"] as? [[String: Any]]) ?? []).compactMap { $0["device_id"] as? String }
        vault.groups[g.id] = live
        var envelopes: [String] = []
        for d in (b["devices"] as? [[String: Any]]) ?? [] {
            guard let pk = d["prekey_spki"] as? String, !pk.isEmpty,
                  (try? Core.callObject("fingerprint", ["spki": pk])) != nil else { continue }
            let sealed = try Core.callObject("seal_extension", [
                "identity": JSONValue.of(id),
                "to": ["account_id": b["account_id"] as? String ?? "", "device_id": d["device_id"] as? String ?? "", "prekey_spki": pk, "server_id": mrelay.id],
                "content_type": contentType,
                "conversation_id": g.id,
                "body": body,
                "now": Int(Date().timeIntervalSince1970),
                "ttl": 7 * 86_400,
            ])
            if let e = sealed["envelope"] as? String { envelopes.append(e) }
        }
        guard !envelopes.isEmpty else { return false }
        let res = try await RelayTransport.control(id, mrelay.info, mrelay.url, Op.send, ["envelopes": envelopes])
        return ((res["results"] as? [[String: Any]]) ?? []).contains { $0["status_name"] as? String == "OK" }
    }

    /// Broadcasts the group's state payload to every member (an invite
    /// carries the whole state; an update does too).
    private func broadcastState(_ g: MailGroup, contentType: Int) async throws {
        for m in g.state.members where m.account_id != myAccount {
            _ = try? await sendPairwise(g, m, contentType, g.payload)
        }
    }

    func groupEvent(_ groupId: String, _ text: String, at: Int? = nil) {
        guard var conv = vault.conversations[Groups.convId(groupId)] else { return }
        var m = Message(id: "event-\(UUID().uuidString)", from: "event", text: text, at: at ?? Int(Date().timeIntervalSince1970), state: "received")
        m.event = true
        conv.messages.append(m)
        conv.updatedAt = m.at
        vault.conversations[Groups.convId(groupId)] = conv
    }

    /// Late letters whose chain has since arrived.
    func retryHeld() {
        let held = vault.heldTexts
        guard !held.isEmpty else { return }
        vault.heldTexts = []
        Task {
            for h in held {
                guard let ri = vault.relays.firstIndex(where: { $0.id == h.relayId }) else { continue }
                await receiveGroupText(relayIndex: ri, item: h.item)
            }
        }
    }

    func dbg(_ line: String) {
        guard ProcessInfo.processInfo.environment["SP_DEBUG"] != nil else { return }
        print("    [group] \(line)")
    }

    static func jsonString(_ obj: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

/// An orphaned sender key: it arrived before its group did.
struct OrphanChain: Codable {
    let chainId: String
    let groupId: String
    let relayId: String
    var item: AppModel.FetchItem?
    var raw: String
    var heldAt: Int
}

/// A group letter held for a chain that has not arrived yet.
struct HeldText: Codable {
    let chainId: String
    let relayId: String
    var item: AppModel.FetchItem
    var heldAt: Int
}

// MARK: - Group UI (§32.1.4)

import SwiftUI

/// The group conversation: its own header (name, member count, member
/// sheet), system event rows, and a composer that seals under the
/// sender's chain. No reply, edit, retract or reactions: those are
/// 1:1-only on the wire (§16), exactly like the web's GroupView.
struct GroupScreen: View {
    let model: AppModel
    let conv: Conversation
    let theme: Theme
    @State private var draft = ""
    @State private var showMembers = false
    @State private var sending = false
    /// Ticks so typing-free headers and durations stay honest.
    @State private var tick = 0

    private var group: MailGroup? {
        conv.groupId.flatMap { model.vault.groups[$0] }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(theme.header)
            if let g = group {
                if g.removed {
                    VStack(spacing: 10) {
                        Spacer()
                        Text("You are no longer in this group.")
                            .font(.callout).foregroundColor(theme.secondary)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    messageList
                    composer
                }
            } else {
                Spacer()
            }
        }
        .background(theme.chatBg)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                tick += 1
            }
        }
        .sheet(isPresented: $showMembers) {
            if let g = group {
                MembersSheet(model: model, group: g, theme: theme)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(theme.accent.opacity(0.22))
                Text(String((group?.state.name ?? "Group").prefix(1)).uppercased())
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(theme.accent)
            }
            .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 1) {
                Text(group?.state.name ?? "Group")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(theme.text)
                Text("\(group?.state.members.count ?? 0) members · end-to-end encrypted")
                    .font(.system(size: 11))
                    .foregroundColor(theme.secondary)
            }
            Spacer()
            Button {
                showMembers = true
            } label: {
                Image(systemName: "person.2")
                    .font(.system(size: 13))
                    .foregroundColor(theme.secondary)
            }
            .buttonStyle(.plain)
            .help("Members")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(theme.header)
    }

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(conv.messages) { m in
                        if m.event == true {
                            Text(m.text)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundColor(theme.secondary.opacity(0.8))
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity)
                                .id(m.id)
                        } else {
                            Bubble(model: model, conv: conv, m: m, theme: theme, highlighted: false)
                                .id(m.id)
                        }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
            }
            .onChange(of: conv.messages.count) { _, _ in
                withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }

    private var composer: some View {
        HStack(spacing: 10) {
            TextField("Write to \(group?.state.name ?? "the group")", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .foregroundColor(theme.text)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(theme.field)
                .clipShape(RoundedRectangle(cornerRadius: 18))
                .onSubmit(send)
            Button(action: send) {
                Image(systemName: "paperplane.fill")
                    .foregroundColor(.white)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(theme.accent))
            }
            .buttonStyle(.plain)
            .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty || sending)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(theme.header)
    }

    private func send() {
        let body = draft
        guard !body.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        draft = ""
        sending = true
        Task {
            defer { Task { @MainActor in sending = false } }
            try? await model.sendGroup(conv.id, body)
        }
    }
}

/// The member sheet: who is in, admin actions (add, remove, rename),
/// and leaving. Mirrors the web's GroupView.
struct MembersSheet: View {
    let model: AppModel
    @State var group: MailGroup
    let theme: Theme
    @Environment(\.dismiss) private var dismiss
    @State private var newAddress = ""
    @State private var newName = ""
    @State private var busy = false
    @State private var error = ""

    private var isAdmin: Bool {
        group.member(model.myAccount)?.role == 1
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(group.state.name).font(.headline).foregroundColor(theme.text)
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark.circle.fill").foregroundColor(theme.secondary)
                }.buttonStyle(.plain)
            }
            .padding(14)

            List {
                ForEach(group.state.members, id: \.account_id) { m in
                    HStack(spacing: 10) {
                        AvatarBadge(name: m.username, theme: theme)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(m.username).font(.system(size: 14, weight: .medium)).foregroundColor(theme.text)
                            Text("\(m.username)@\(m.host)")
                                .font(.system(size: 11)).foregroundColor(theme.secondary)
                        }
                        if m.role == 1 {
                            Text("admin").font(.system(size: 10, weight: .semibold))
                                .foregroundColor(theme.accent)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(theme.accent.opacity(0.15)))
                        }
                        if m.account_id == model.myAccount {
                            Text("you").font(.system(size: 10)).foregroundColor(theme.secondary)
                        }
                        Spacer()
                        if isAdmin, m.account_id != model.myAccount {
                        Button {
                            Task { await act { try await model.removeFromGroup(group.id, member: m) } }
                        } label: {
                            Image(systemName: "minus.circle").foregroundColor(.red)
                        }.buttonStyle(.plain)
                    }
                    }
                    .padding(.vertical, 2)
                }
            }
            .listStyle(.plain)

            VStack(alignment: .leading, spacing: 8) {
                if isAdmin {
                    HStack {
                        TextField("Add someone by address", text: $newAddress)
                            .textFieldStyle(.plain)
                            .padding(8).background(theme.field)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .onSubmit { Task { await act(addMember) } }
                        Button("Add") { Task { await act { try await model.addToGroup(group.id, address: newAddress); newAddress = "" } } }
                            .buttonStyle(.plain)
                            .disabled(newAddress.trimmingCharacters(in: .whitespaces).isEmpty || busy)
                    }
                    HStack {
                        TextField("Rename the group", text: $newName)
                            .textFieldStyle(.plain)
                            .padding(8).background(theme.field)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        Button("Rename") { Task { await act { try await model.renameGroup(group.id, to: newName) } } }
                            .buttonStyle(.plain)
                            .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty || busy)
                    }
                }
                if !error.isEmpty {
                    Text(error).font(.caption).foregroundColor(.red)
                }
                Button(role: .destructive) {
                    Task { await act { try await model.leaveGroup(group.id) } }
                    dismiss()
                } label: {
                    Text("Leave group").font(.callout)
                }
                .buttonStyle(.plain)
                .foregroundColor(.red)
            }
            .padding(14)
        }
        .frame(width: 380, height: 480)
        .background(theme.header)
    }

    private func addMember() async throws {
        let a = newAddress
        newAddress = ""
        try await model.addToGroup(group.id, address: a)
    }


    private func act(_ work: @escaping () async throws -> Void) async {
        busy = true
        error = ""
        defer { busy = false }
        do {
            try await work()
            if let g = model.vault.groups[group.id] { group = g }
        } catch {
            self.error = String(describing: error)
        }
    }
}

/// Creating a group: a name and the people to put in it.
struct CreateGroupSheet: View {
    let model: AppModel
    let theme: Theme
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var picked: Set<String> = []
    @State private var extra = ""
    @State private var busy = false
    @State private var error = ""

    private var contacts: [Contact] {
        model.vault.contacts.values.sorted { ($0.displayName ?? $0.username) < ($1.displayName ?? $1.username) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("New group").font(.headline).foregroundColor(theme.text)
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark.circle.fill").foregroundColor(theme.secondary)
                }.buttonStyle(.plain)
            }
            .padding(14)

            TextField("Group name", text: $name)
                .textFieldStyle(.plain)
                .padding(10).background(theme.field)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal, 14)

            List(contacts, id: \.id) { c in
                Button {
                    if picked.contains(c.id) { picked.remove(c.id) } else { picked.insert(c.id) }
                } label: {
                    HStack {
                        AvatarBadge(name: c.displayName ?? c.username, theme: theme, imageData: c.avatarData)
                        Text(c.displayName ?? c.username).font(.system(size: 14)).foregroundColor(theme.text)
                        Spacer()
                        if picked.contains(c.id) {
                            Image(systemName: "checkmark.circle.fill").foregroundColor(theme.accent)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)

            TextField("Add by address (name@host)", text: $extra)
                .textFieldStyle(.plain)
                .padding(10).background(theme.field)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal, 14)
                .padding(.bottom, 8)

            if !error.isEmpty {
                Text(error).font(.caption).foregroundColor(.red).padding(.horizontal, 14)
            }

            HStack {
                Spacer()
                Button("Create") {
                    Task {
                        busy = true
                        error = ""
                        do {
                            var addresses = contacts.filter { picked.contains($0.id) }.map { $0.id }
                            if !extra.trimmingCharacters(in: .whitespaces).isEmpty {
                                addresses.append(extra.trimmingCharacters(in: .whitespaces))
                            }
                            _ = try await model.createGroup(name: name.trimmingCharacters(in: .whitespaces), addresses: addresses)
                            dismiss()
                        } catch {
                            self.error = String(describing: error)
                        }
                        busy = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || (picked.isEmpty && extra.isEmpty) || busy)
            }
            .padding(14)
        }
        .frame(width: 400, height: 520)
        .background(theme.header)
    }
}
