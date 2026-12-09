// The device mirror (§15.9): this account's other devices share state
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
    /// A whole account's read watermarks, sent with a backfill.
    var reads: [MirrorRead]?
}

struct MirrorRead: Codable {
    var conv: String // contact account id
    var at: Int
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
        // Read state meets in the middle: say how far this device has read
        // now, and keep saying it while the app is open, so two devices that
        // are online together converge even when a live read event was
        // missed (mirrors are never retried).
        Task { await broadcastReads(force: true) }
        if Self.readSyncTimer == nil {
            Self.readSyncTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
                guard let self else { return }
                Task { @MainActor in await self.broadcastReads() }
            }
        }
    }

    nonisolated(unsafe) static var readSyncTimer: Timer?
    nonisolated(unsafe) static var readsSent = [String: String]()

    /// Sends this device's read watermarks to the account's other devices.
    /// Watermarks only move forward and a receiver keeps the larger, so this
    /// is safe to repeat; it is skipped when nothing changed since the last send.
    func broadcastReads(force: Bool = false) async {
        guard let relay = relay, relay.account != nil else { return }
        var reads: [MirrorRead] = []
        for conv in vault.conversations.values where conv.relayId == relay.id && conv.groupId == nil {
            guard let contact = vault.contacts[conv.contactId] else { continue }
            let at = readWatermark(conv)
            if at > 0 { reads.append(MirrorRead(conv: contact.accountId, at: at)) }
        }
        reads.sort { $0.conv < $1.conv }
        let key = reads.map { "\($0.conv):\($0.at)" }.joined(separator: ",")
        guard !reads.isEmpty, force || Self.readsSent[relay.id] != key else { return }
        Self.readsSent[relay.id] = key
        for i in stride(from: 0, to: reads.count, by: 100) {
            await mirror(MirrorPayload(kind: "read", reads: Array(reads[i..<min(i + 100, reads.count)])))
        }
    }

    /// Answers a sibling's sync request with this device's letters since
    /// the given point, oldest first, in bounded batches.
    /// How far this device knows the account has read a conversation. An
    /// older vault has no watermark: derive it from the unread count.
    func readWatermark(_ conv: Conversation) -> Int {
        if let r = conv.readUntil, r > 0 { return r }
        guard let last = conv.messages.last else { return 0 }
        let unread = conv.unread ?? 0
        if unread == 0 { return last.at }
        let them = conv.messages.filter { $0.from != "me" }
        guard let first = them.dropFirst(max(0, them.count - unread)).first else { return 0 }
        return first.at - 1
    }

    func serveSyncReq(since: Int) async {
        guard let relay = relay else { return }
        var items: [MirrorItem] = []
        var reads: [MirrorRead] = []
        var full = false
        for conv in vault.conversations.values.sorted(by: { $0.updatedAt < $1.updatedAt }) {
            guard conv.relayId == relay.id, conv.groupId == nil else { continue }
            guard let contact = vault.contacts[conv.contactId] else { continue }
            // how far this account has read it, so the new device does not
            // show every backfilled letter as unread
            let at = readWatermark(conv)
            if at > 0 { reads.append(MirrorRead(conv: contact.accountId, at: at)) }
            if full { continue }
            for m in conv.messages {
                if m.at <= since || m.state == "sending" || m.state == "failed" { continue }
                if items.count >= Self.mirrorBackfillCap { full = true; break }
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
        for i in stride(from: 0, to: reads.count, by: 100) {
            await mirror(MirrorPayload(kind: "read", reads: Array(reads[i..<min(i + 100, reads.count)])))
        }
    }

    /// A sibling read this conversation up to `at`: raise the watermark and
    /// recount, so the result is right whichever of the letters and the
    /// watermark arrives first. The account's own letters up to there get
    /// their ticks even when a wire receipt was missed.
    private func applyReadMark(accountId: String, at: Int) {
        let now = Int(Date().timeIntervalSince1970)
        for (addr, var conv) in vault.conversations {
            guard let contact = vault.contacts[addr], contact.accountId == accountId else { continue }
            for i in conv.messages.indices where conv.messages[i].from == "me" && conv.messages[i].at <= at && conv.messages[i].readAt == nil {
                conv.messages[i].readAt = now
            }
            conv.readUntil = max(conv.readUntil ?? 0, at)
            let unread = conv.messages.filter { $0.from != "me" && $0.at > (conv.readUntil ?? 0) }.count
            conv.unread = unread > 0 ? unread : nil
            vault.conversations[addr] = conv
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
            // A sibling's read state, syncing unread across devices (§15.9).
            if let convId = p.conv, let at = p.at { applyReadMark(accountId: convId, at: at) }
            for r in p.reads ?? [] { applyReadMark(accountId: r.conv, at: r.at) }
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
