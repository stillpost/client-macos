// The device mirror (§15.8): this account's other devices share state
// through the relay as extension envelopes (content type 5). A device
// that pairs later asks its siblings for everything since its
// watermark; siblings answer with bounded batches; ordinary letters
// and reads mirror as they happen. Best effort throughout: a missed
// mirror costs a stale view, never a letter.

import Foundation
import SPCore

struct MirrorMessage: Codable {
    var id: String
    var from: String // "me" or "them" - from the sending device's view
    var sender: String?
    var text: String?
    var at: Int?
    var replyTo: String?
}

struct MirrorItem: Codable {
    var conv: String // contact account id
    var root: String?
    var username: String?
    var message: MirrorMessage
}

struct MirrorPayload: Codable {
    var kind: String // msg | batch | read | sync-req
    var conv: String?
    var root: String?
    var username: String?
    var message: MirrorMessage?
    var items: [MirrorItem]?
    var since: Int?
    var at: Int?
}

extension AppModel {
    static let ctDeviceMirror = 5
    static let mirrorTTL = 7 * 86400
    static let mirrorBatch = 40
    static let mirrorBackfillCap = 400
    /// No real conversation id is ever zero.
    static let noConversation = String(repeating: "00", count: 48)

    func siblingDump() async throws -> String {
        guard let relay = relay, let id = identity else { return "no relay" }
        let b = try await RelayTransport.control(id, relay.info, relay.url, Op.lookup, ["address": addressOf(relay)])
        let devices = b["devices"] as? [[String: Any]] ?? []
        return devices.map { "\($0["device_id"] as? String ?? "?") pk:\($0["prekey_spki"] != nil)" }.joined(separator: ",")
    }

    /// This account's other devices on this relay, each with a fresh
    /// reserved prekey - a spent one can never be opened.
    func siblings() async throws -> [[String: Any]] {
        guard let relay = relay, let id = identity else { return [] }
        let b = try await RelayTransport.control(id, relay.info, relay.url, Op.lookup, ["address": addressOf(relay)])
        let devices = b["devices"] as? [[String: Any]] ?? []
        return devices.filter { ($0["device_id"] as? String) != id.device_id && $0["prekey_spki"] != nil }
    }

    /// Shares a state change with the account's other devices.
    func mirror(_ payload: MirrorPayload) async {
        guard let relay = relay, let id = identity, relay.account != nil else { lastMirrorNote = "no relay/account"; return }
        guard let data = try? JSONEncoder().encode(payload),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        guard let body = try? JSONSerialization.data(withJSONObject: obj),
              !body.isEmpty else { return }
        let bodyHex = body.map { String(format: "%02x", $0) }.joined()
        guard let devs = try? await siblings() else { lastMirrorNote = "siblings lookup failed"; return }
        if devs.isEmpty {
            lastMirrorNote = "no siblings (devices: \((try? await siblingDump()) ?? "?"))"
            return
        }
        var envelopes: [String] = []
        for d in devs {
            guard let sealed = try? Core.callObject("seal_extension", [
                "identity": JSONValue.of(id),
                "to": [
                    "account_id": id.account_id,
                    "device_id": d["device_id"] as? String ?? "",
                    "prekey_spki": d["prekey_spki"] as? String ?? "",
                    "server_id": relay.id,
                ],
                "content_type": Self.ctDeviceMirror,
                "conversation_id": Self.noConversation,
                "body": bodyHex,
                "now": Int(Date().timeIntervalSince1970),
                "ttl": Self.mirrorTTL,
            ]) else { continue }
            if let e = sealed["envelope"] as? String, !e.isEmpty { envelopes.append(e) }
        }
        guard !envelopes.isEmpty else { lastMirrorNote = "seal failed for all siblings"; return }
        do {
            _ = try await RelayTransport.control(id, relay.info, relay.url, Op.send, ["envelopes": envelopes])
            lastMirrorNote = "mirrored to \(envelopes.count) device(s)"
        } catch { lastMirrorNote = "send failed: \(error.localizedDescription)" }
    }

    /// One letter, as a sibling needs it: content and facts, not outbox
    /// bookkeeping.
    func mirrorMessage(conv: Conversation, message: Message) {
        guard let contact = vault.contacts[conv.contactId] else { return }
        let m = MirrorMessage(id: message.id,
                              from: message.from == "me" ? "me" : "them",
                              sender: message.from == "me" ? nil : message.from,
                              text: message.text,
                              at: message.at,
                              replyTo: message.replyTo)
        Task {
            await mirror(MirrorPayload(kind: "msg", conv: contact.accountId, root: contact.rootSpki,
                                       username: contact.username, message: m))
        }
    }

    /// Asks the account's other devices for everything this one lacks.
    /// Runs once per relay per session, on the first successful fetch.
    func requestBackfillIfNeeded() {
        guard let relay = relay, relay.account != nil else { lastMirrorNote = "backfill: no relay"; return }
        let key = relay.id
        guard !backfillDone.contains(key) else { return }
        backfillDone.insert(key)
        let since = relay.account?.mirrorSince ?? 0
        if var acct = relay.account {
            acct.mirrorSince = Int(Date().timeIntervalSince1970)
            if let i = vault.relays.firstIndex(where: { $0.id == relay.id }) {
                vault.relays[i].account = acct
                vault.save()
            }
        }
        Task { await mirror(MirrorPayload(kind: "sync-req", since: since)) }
    }

    /// Answers a sibling's sync request with this device's letters since
    /// the given point, oldest first, in bounded batches.
    func serveSyncReq(since: Int) async {
        guard let relay = relay else { return }
        var items: [MirrorItem] = []
        for conv in vault.conversations.values.sorted(by: { $0.updatedAt < $1.updatedAt }) {
            guard conv.relayId == relay.id else { continue }
            guard let contact = vault.contacts[conv.contactId] else { continue }
            for m in conv.messages {
                if m.at <= since || m.state == "sending" || m.state == "failed" { continue }
                if items.count >= Self.mirrorBackfillCap { return }
                items.append(MirrorItem(conv: contact.accountId, root: contact.rootSpki,
                                        username: contact.username,
                                        message: MirrorMessage(id: m.id,
                                                               from: m.from == "me" ? "me" : "them",
                                                               sender: m.from == "me" ? nil : m.from,
                                                               text: m.text, at: m.at)))
            }
        }
        items.sort { ($0.message.at ?? 0) < ($1.message.at ?? 0) }
        for i in stride(from: 0, to: items.count, by: Self.mirrorBatch) {
            await mirror(MirrorPayload(kind: "batch", items: Array(items[i..<min(i + Self.mirrorBatch, items.count)])))
        }
    }

    /// Applies a mirror envelope opened from the fetch/stream path.
    func applyMirror(bodyHex: String) async {
        guard let bytes = Data(hex: bodyHex),
              let obj = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: obj),
              let p = try? JSONDecoder().decode(MirrorPayload.self, from: data) else { return }
        switch p.kind {
        case "msg":
            if let m = p.message { applyMirrorItem(MirrorItem(conv: p.conv ?? "", root: p.root, username: p.username, message: m)) }
        case "batch":
            for item in p.items ?? [] { applyMirrorItem(item) }
        case "sync-req":
            await serveSyncReq(since: p.since ?? 0)
        case "read":
            // A sibling's read state, syncing unread across devices
            // (§15.8): the sibling read this conversation up to `at`.
            // Clear the badge and mark this account's own letters read
            // past that point - the ticks say what is true even when a
            // wire receipt was missed.
            if let convId = p.conv, let at = p.at {
                let now = Int(Date().timeIntervalSince1970)
                for (addr, var conv) in vault.conversations {
                    guard let contact = vault.contacts[addr], contact.accountId == convId,
                          let last = conv.messages.last, last.at <= at else { continue }
                    for i in conv.messages.indices where conv.messages[i].from == "me" && conv.messages[i].at <= at && conv.messages[i].readAt == nil {
                        conv.messages[i].readAt = now
                    }
                    conv.unread = nil
                    conv.readUntil = max(conv.readUntil ?? 0, at)
                    vault.conversations[addr] = conv
                }
            }
        default:
            break
        }
        vault.save()
    }

    private func applyMirrorItem(_ item: MirrorItem) {
        guard !item.conv.isEmpty else { return }
        let m = item.message
        guard let relay = relay else { return }
        // A contact we know nothing about can only be created when the
        // item carries its root key to verify against.
        let address = (item.username ?? "").isEmpty ? nil : "\(item.username ?? "")@\(relay.host)"
        guard let address else { return }
        if vault.contacts[address] == nil {
            guard let root = item.root, !root.isEmpty else { return }
            vault.contacts[address] = Contact(id: address, accountId: item.conv, rootSpki: root, username: item.username ?? "")
        }
        var conv = vault.conversations[address] ?? Conversation(id: address, relayId: relay.id, contactId: address)
        if conv.messages.contains(where: { $0.id == m.id }) { return }
        let from = m.from == "me" ? "me" : item.conv
        var msg = Message(id: m.id, from: from, text: m.text ?? "", at: m.at ?? Int(Date().timeIntervalSince1970), state: "received")
        if let quote = m.replyTo { msg.replyTo = quote }
        conv.messages.append(msg)
        conv.messages.sort { $0.at < $1.at }
        conv.updatedAt = max(conv.updatedAt, msg.at)
        if from != "me", selectedConversation != address,
           msg.at > (conv.readUntil ?? 0) {
            conv.unread = (conv.unread ?? 0) + 1
        }
        vault.conversations[address] = conv
    }
}
