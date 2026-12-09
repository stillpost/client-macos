// The app model: onboarding, sending, receiving, live delivery. The
// flows mirror client-web's app.svelte.ts — same ops, same order, same
// honesty about failures — because both speak SPT/1 to the same relays.

import Foundation
import Observation
import SPCore

enum Op {
    static let register = 1
    static let lookup = 2
    static let prekeyUpload = 3
    static let send = 4
    static let fetch = 5
    static let ack = 6
    static let subscribe = 11
    static let iceServers = 14
    static let profilePublish = 9
    static let profileAvatar = 10
    static let pairingOpen = 16
    static let pairingRead = 17
    static let pairingWrite = 18
    static let deviceAdd = 19
    /// SPT/1.1 §5.1: publish the complete root-signed manifest set.
    static let manifestUpdate = 22
    /// SPT/1.1 §8: account sync slot (the backup container).
    static let syncPut = 23
    static let syncGet = 24
    /// SPT/1.1 §12.2: report transfer-storage usage and quota.
    static let quotaGet = 25
    static let pairingRespond = 20
    static let accountDelete = 21
}

let PREKEY_TARGET = 100
/// Replenish only below this mark, and always upload a full pool: the
/// relay REPLACES the unreserved pool on every upload (§13.1), so a
/// small top-up would swap a healthy pool for a tiny one.
let PREKEY_LOW_WATER = 20
let PREKEY_TTL = 14 * 86400
/// SPT/1.1 §7.1/§7.4: the flagged last-resort prekey's validity. The
/// device rotates it at half-life so a fresh one is always in place
/// before the old lapses.
let LAST_RESORT_TTL = 24 * 3600
let MESSAGE_TTL = 7 * 86400

@MainActor
@Observable
final class AppModel {
    /// Which rail tab is selected: 0 chats, 2 settings. The menu bar
    /// commands drive this too.
    var railTab = 0
    /// Which settings category is open, so menu items can land on it.
    var settingsCategory = "profile"
    /// Last mirror outcome, for smoke tests and debugging.
    var lastMirrorNote: String?
    /// Relays this session already asked for a mirror backfill (§15.9),
    /// in memory like the web client's backfillDone set.
    var backfillDone: Set<String> = []
    /// Last profile-sweep time per relay (§31.7), in memory.
    var profileSweptAt: [String: Int] = [:]
    /// A stillpost://pair link that arrived while onboarding is showing.
    struct PairIntent: Equatable {
        let host: String
        let code: String
    }
    var pendingPair: PairIntent?
    /// An address link that arrived: open its conversation or prefill
    /// the start field.
    var pendingAddress: String?
    var vault: Vault
    var onboardingError: String?
    var busy = false
    var selectedConversation: String?
    /// The last send failure, for diagnostics and the smoke run.
    var lastSendError: String?
    /// The last receive failure, same purpose.
    var lastReceiveError: String?
    /// The last prekey top-up failure: a dry pool is how an address
    /// goes dark, so it is recorded, never swallowed.
    var lastPrekeyError: String?
    /// Live delivery (§15.6); created on demand, one per process.
    private(set) var stream: LiveStream?
    func startStream() {
        if stream == nil { stream = LiveStream(model: self) }
        stream?.start()
    }
    func stopStream() { stream?.stop() }

    /// Calls (§16): one per app; the model wires signalling to it.
    let calls = CallModel()

    init(vault: Vault = .load()) {
        self.vault = vault
        if vault.blockedByNewerState {
            stateRefusal = "This Mac's Stillpost data was written by a newer version of the app (state \(vault.stateVersion ?? 0); this build supports \(Vault.currentStateVersion)). Update Stillpost to open it — the data is untouched."
        }
        if let refused = vault.keychainRefused { stateRefusal = refused }
        calls.model = self
    }

    /// SPT/1.1 §3.3: set when the local vault's state ladder is newer than
    /// this build supports; the UI blocks with an update notice instead of
    /// opening (and possibly corrupting) future storage.
    var stateRefusal: String?

    var relay: Relay? { vault.relays.first }
    var identity: Identity? { vault.identity }

    // MARK: Onboarding

    /// Adds a relay after the user has seen and trusted its fingerprint.
    func addRelay(host: String) async throws {
        // §13: resolve again (cheap; TTL-cached upstream) so the endpoint
        // travels with the relay while the host stays the identity.
        let d = try await Discovery.discover(host)
        let found = try await RelayTransport.fetchDescriptor(d.url)
        // Without a record, the descriptor's own host wins (1.0 fallback);
        // with one, base_url == the identity host was verified upstream.
        let identityHost = d.root != nil ? d.host : found.host
        // Re-present the fingerprint here: the UI shows it before this runs.
        // One entry per pinned identity. Trusting the same relay again (the
        // repair path, or a re-sync) must not append a second copy: the
        // Relays pane listed it twice while the pickers deduped by host.
        if let i = vault.relays.firstIndex(where: { $0.id == found.info.server_id }) {
            vault.relays[i].url = found.url
            vault.relays[i].host = identityHost
            vault.relays[i].info = found.info
        } else {
            vault.relays.append(Relay(id: found.info.server_id, url: found.url, host: identityHost, info: found.info, account: nil))
        }
        vault.save()
    }

    /// Creates the account: fresh identity, device manifest, a full pool
    /// of one-time prekeys, then the register op. Keys never leave.
    func createAccount(handle: String?) async throws {
        guard let relay = relay else { throw RelayError.unreachable("No relay trusted yet.") }
        let id = try Core.call("new_identity")
        let identity = try JSONDecoder().decode(Identity.self, from: JSONSerialization.data(withJSONObject: id))
        let manifest = (try Core.callObject("manifest", ["identity": id, "now": Int(Date().timeIntervalSince1970)]))["manifest"] as? String ?? ""
        var records: [String] = []
        var keep: [Prekey] = []
        for _ in 0..<PREKEY_TARGET {
            let p = try Core.callObject("new_prekey", ["identity": id, "now": Int(Date().timeIntervalSince1970), "ttl": PREKEY_TTL])
            keep.append(Prekey(seed: p["seed"] as? String ?? "", ski: p["ski"] as? String ?? "", expires_at: p["expires_at"] as? Int ?? 0))
            records.append(p["record"] as? String ?? "")
        }
        // SPT/1.1 §7.1: a fresh device is last-resort-reachable from its
        // first publish.
        // Only on relays that advertise DEVICE_REVOCATION (code 2, §2.3): any
        // other relay would read the flag as an ordinary one-time prekey.
        if (relay.info.capabilities ?? []).contains(2), let flagged = try? flaggedPrekey(identity) {
            keep.append(flagged.prekey)
            records.append(flagged.record)
        }
        let reg = try await RelayTransport.control(identity, relay.info, relay.url, Op.register, [
            "username": handle?.trimmingCharacters(in: .whitespaces).lowercased() ?? "",
            "manifest": manifest,
            "prekeys": records,
        ])
        guard let regAccount = reg["account_id"] as? String, regAccount == identity.account_id else {
            throw RelayError.transport("The relay registered a different account than this device holds. Aborted.")
        }
        let username = reg["username"] as? String ?? handle ?? ""
        vault.identity = identity
        vault.relays[relayIndex].account = Account(username: username, prekeys: keep, createdAt: Int(Date().timeIntervalSince1970), manifest: manifest)
        vault.save()
    }

    /// Repairs a vault that still holds the account identity but lost its
    /// relay entry (seen after a Keychain/signature mishap). Re-registers the
    /// EXISTING identity: the relay takes a returning device back when the
    /// root matches (relay api.go handleUnregisteredRegister), so the
    /// username and account return without a new identity.
    func repairAccount() async throws {
        guard let relay = relay else { throw RelayError.unreachable("No relay trusted yet.") }
        guard let id = vault.identity else { throw RelayError.unreachable("This vault has no identity to repair.") }
        let idDict = (try JSONSerialization.jsonObject(with: JSONEncoder().encode(id))) as? [String: Any] ?? [:]
        let now = Int(Date().timeIntervalSince1970)
        var manifest = try Core.callObject("manifest", ["identity": idDict, "now": now])["manifest"] as? String ?? ""
        var records: [String] = []
        var keep: [Prekey] = []
        for _ in 0..<PREKEY_TARGET {
            let p = try Core.callObject("new_prekey", ["identity": idDict, "now": now, "ttl": PREKEY_TTL])
            keep.append(Prekey(seed: p["seed"] as? String ?? "", ski: p["ski"] as? String ?? "", expires_at: p["expires_at"] as? Int ?? 0))
            records.append(p["record"] as? String ?? "")
        }
        var username = ""
        for attempt in 0..<2 {
            do {
                let reg = try await RelayTransport.control(id, relay.info, relay.url, Op.register, [
                    "manifest": manifest,
                    "prekeys": records,
                ])
                guard let regAccount = reg["account_id"] as? String, regAccount == id.account_id else {
                    throw RelayError.transport("The relay registered a different account than this device holds. Aborted.")
                }
                username = reg["username"] as? String ?? ""
                break
            } catch let e as RelayError {
                if case let .statusDetail(_, body) = e, attempt == 0,
                   let minEpoch = body["min_epoch"] as? Int, minEpoch > 1 {
                    manifest = try Core.callObject("manifest", ["identity": idDict, "now": now, "epoch": minEpoch])["manifest"] as? String ?? ""
                    continue
                }
                throw e
            }
        }
        vault.relays[relayIndex].account = Account(username: username, prekeys: keep, createdAt: now, manifest: manifest)
        vault.save()
    }

    var relayIndex: Int { vault.relays.indices.first ?? 0 }

    // MARK: Messaging

    func addressOf(_ relay: Relay) -> String {
        "\(relay.account?.username ?? "")@\(relay.host)"
    }

    func contact(address: String) -> Contact? { vault.contacts[address] }

    /// Looks an address up and opens (or finds) its conversation.
    func openConversation(_ address: String) async throws {
        guard let relay = relay, relay.account != nil else { throw RelayError.unreachable("No account yet.") }
        if vault.contacts[address] == nil {
            let b = try await lookup(address)
            guard let accountId = b["account_id"] as? String, let root = b["root_spki"] as? String else {
                throw RelayError.status("ACCOUNT_NOT_FOUND", "No account with that address on this relay.")
            }
            let username = address.split(separator: "@").first.map(String.init) ?? address
            vault.contacts[address] = Contact(id: address, accountId: accountId, rootSpki: root, username: username)
        }
        if vault.conversations[address] == nil {
            vault.conversations[address] = Conversation(id: address, relayId: relay.id, contactId: address)
        }
        vault.save()
        selectedConversation = address
        clearUnread(address: address)
    }

    func lookup(_ address: String) async throws -> [String: Any] {
        try await lookupOn(relay, address)
    }

    func lookupOn(_ relay: Relay?, _ address: String) async throws -> [String: Any] {
        guard let relay = relay, let id = identity else { throw RelayError.unreachable("No account.") }
        return try await RelayTransport.control(id, relay.info, relay.url, Op.lookup, ["address": address])
    }

    /// This account's OTHER devices that hold fresh prekeys, for mirror
    /// and pack copies (§15.9).
    func siblingDevices() async throws -> [(device_id: String, prekey_spki: String)] {
        guard let relay = relay, let id = identity else { return [] }
        let b = try await RelayTransport.control(id, relay.info, relay.url, Op.lookup, ["address": addressOf(relay)])
        let me = id.device_id
        return ((b["devices"] as? [[String: Any]]) ?? []).compactMap { d in
            guard let pk = d["prekey_spki"] as? String, d["device_id"] as? String != me else { return nil }
            return (d["device_id"] as? String ?? "", pk)
        }
    }

    /// The name a conversation shows for a contact: "You" for the account's
    /// own chat (note to self), otherwise the nickname, the username, or the id.
    func title(_ contactId: String) -> String {
        if let c = vault.contacts[contactId], let me = identity?.account_id, !me.isEmpty, c.accountId == me { return "You" }
        return name(contactId)
    }

    /// The contact's own name (nickname, username or id), for avatars and search.
    func name(_ contactId: String) -> String {
        guard let c = vault.contacts[contactId] else { return contactId }
        if let n = c.displayName, !n.isEmpty { return n }
        return c.username.isEmpty ? contactId : c.username
    }

    /// Clears the unread count when a conversation is opened, and tells
    /// the account's other devices how far this one read (§15.9): the
    /// web's badge drops and its letters earn their ticks without
    /// waiting for a wire receipt.
    func clearUnread(address: String) {
        guard var conv = vault.conversations[address] else { return }
        let hadUnread = (conv.unread ?? 0) > 0
        conv.unread = nil
        if let last = conv.messages.last {
            conv.readUntil = max(conv.readUntil ?? 0, last.at)
        }
        vault.conversations[address] = conv
        vault.save()
        // Groups have no device mirror: their read state lives in the
        // group conversation only (§32.1 has no read receipts).
        if conv.groupId == nil, hadUnread, let contact = vault.contacts[conv.contactId], let last = conv.messages.last {
            Task { await mirror(MirrorPayload(kind: "read", conv: contact.accountId, at: last.at)) }
        }
    }

    /// Snapshots how far this device read when a conversation closes:
    /// letters that arrived on screen count as read even though no
    /// badge ever rose.
    func markReadUpTo(address: String) {
        guard var conv = vault.conversations[address], let last = conv.messages.last else { return }
        let until = max(conv.readUntil ?? 0, last.at)
        guard until > (conv.readUntil ?? 0) else { return }
        conv.readUntil = until
        vault.conversations[address] = conv
        vault.save()
        // the watermark moved without a badge ever rising: tell the other devices
        if conv.groupId == nil, let contact = vault.contacts[conv.contactId] {
            Task { await mirror(MirrorPayload(kind: "read", conv: contact.accountId, at: until)) }
        }
    }

    /// Sends a text letter: look up, verify the account, seal to every
    /// ready device, submit. One letter, one ID across all seals.
    /// `replyTo`: the message id this letter quotes (§ replies).
    /// A voice note (§14, attachment kind "voice"): AAC in an m4a at
    /// the web's settings, named like the web names it. The recording
    /// file is deleted once its bytes are in the vault.
    func sendVoice(_ convId: String, url: URL, durationMs: Int) async {
        guard let data = try? Data(contentsOf: url) else { return }
        do {
            let ref = try await Attachment.prepare(data, name: "Voice note", type: "audio/mp4", voice: true, durationMs: durationMs)
            await send(to: convId, "", attachment: ref)
        } catch {
            lastSendError = "Couldn't send the voice note: \(error.localizedDescription)"
        }
        try? FileManager.default.removeItem(at: url)
    }

    func send(to address: String, _ text: String, attachment: Attachment.Ref? = nil, replyTo: String? = nil) async {
        guard let relay = relay, let id = identity, let contact = vault.contacts[address], !relay.isBroken else { return }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty || attachment != nil else { return }
        let msgId = "local-\(UUID().uuidString)"
        var msg = Message(id: msgId, from: "me", text: body, at: Int(Date().timeIntervalSince1970), state: "sending")
        msg.attachment = attachment
        vault.conversations[address]?.messages.append(msg)
        if var cv = vault.conversations[address] {
            cv.updatedAt = msg.at
            vault.conversations[address] = cv
        }
        vault.save()
        do {
            let b: [String: Any]
            do { b = try await lookup(address) } catch { lastSendError = "lookup: \(error)"; throw error }
            guard b["account_id"] as? String == contact.accountId else {
                throw RelayError.status("UNTRUSTED_CONTACT", "This address now belongs to a different account. Nothing was sent.")
            }
            // The sender's own device already holds the letter; sealing
            // to it would only burn a prekey and queue a duplicate (§12.2).
            let devices = (b["devices"] as? [[String: Any]] ?? []).filter { $0["device_id"] as? String != id.device_id }
            var ready = devices.filter { d in
                guard let pk = d["prekey_spki"] as? String, !pk.isEmpty else { return false }
                // A prekey the core cannot parse cannot receive anything;
                // sealing to it would fail the whole letter (the
                // "der: truncated header" devices left by re-join churn).
                return (try? Core.callObject("fingerprint", ["spki": pk])) != nil
            }
            if ready.isEmpty, b["account_id"] as? String == id.account_id {
                // Sending to ourselves with an empty pool is fixable here:
                // top up and look again once.
                try await replenish(force: true)
                let again = try await lookup(address)
                ready = ((again["devices"] as? [[String: Any]]) ?? []).filter { $0["prekey_spki"] != nil }
            }
            guard !ready.isEmpty else {
                throw RelayError.status("PREKEYS_EXHAUSTED", "The recipient has no fresh keys right now. Nothing was sent; try again after they come online.")
            }
            let realId = (try Core.call("new_message_id", [:])) as? String ?? msgId
            var envelopes: [String] = []
            for d in ready {
                let sealed: [String: Any]
                if let att = msg.attachment {
                    // Upload the ciphertext first: the letter names where
                    // the chunks sit (§14.5).
                    let uploaded = try await Attachment.upload(id, relay, att: att) { f in
                        Task { @MainActor in
                            self.mark(address, id: msgId) { m in
                                m.attachment?.progress = f
                                m.attachment?.status = f >= 1 ? "sent" : "uploading"
                            }
                        }
                    }
                    mark(address, id: msgId) { m in
                        m.attachment = uploaded
                        m.attachment?.status = "sent"
                    }
                    msg.attachment = uploaded
                    do { sealed = try Core.callObject("seal_attachment", [
                        "identity": JSONValue.of(id),
                        "to": [
                            "account_id": b["account_id"] as? String ?? "",
                            "device_id": d["device_id"] as? String ?? "",
                            "prekey_spki": d["prekey_spki"] as? String ?? "",
                            "server_id": relay.id,
                            "last_resort": (d["last_resort"] as? Int) == 1,
                        ],
                        "manifest": uploaded.manifest,
                        "locations": uploaded.locations.map { ["server_id": $0.server_id, "transfer_id": $0.transfer_id] },
                        "caption": body,
                        "now": Int(Date().timeIntervalSince1970),
                        "ttl": MESSAGE_TTL,
                        "message_id": realId,
                    ]) } catch let e { lastSendError = "seal: \(e)"; throw e }
                } else {
                var textArgs: [String: Any] = [
                    "identity": JSONValue.of(id),
                    "to": [
                        "account_id": b["account_id"] as? String ?? "",
                        "device_id": d["device_id"] as? String ?? "",
                        "prekey_spki": d["prekey_spki"] as? String ?? "",
                        "server_id": relay.id,
                        "last_resort": (d["last_resort"] as? Int) == 1,
                    ],
                    "text": body,
                    "now": Int(Date().timeIntervalSince1970),
                    "ttl": MESSAGE_TTL,
                    "message_id": realId,
                ]
                if let quote = replyTo { textArgs["reply_to"] = quote }
                do { sealed = try Core.callObject("seal_text", textArgs)
                } catch let e { lastSendError = "seal: \(e)"; throw e }
                }
                if let e = sealed["envelope"] as? String { envelopes.append(e) }
            }
            do { _ = try await RelayTransport.control(id, relay.info, relay.url, Op.send, ["envelopes": envelopes]) }
            catch let e { lastSendError = "submit: \(e)"; throw e }
            // SPT/1.1 §7.3: disclose the degraded channel when this letter
            // went to any device through its flagged last-resort prekey.
            let sealedDevices = ((b["devices"] as? [[String: Any]]) ?? []).filter { d in
                (d["prekey_spki"] as? String ?? "").isEmpty == false
            }
            let degraded = sealedDevices.contains { ($0["last_resort"] as? Int) == 1 }
            mark(address, id: msgId) {
                $0.state = "sent"
                $0.id = realId
                if degraded { $0.degraded = true }
                // A note to yourself is read the moment you write it.
                if contact.accountId == id.account_id { $0.readAt = Int(Date().timeIntervalSince1970) }
            }
            if let conv = vault.conversations[address], let sent = conv.messages.first(where: { $0.id == realId }) {
                mirrorMessage(conv: conv, message: sent)
            }
        } catch {
            lastSendError = error.localizedDescription
            mark(address, id: msgId) {
                $0.state = "failed"
                $0.error = error.localizedDescription
            }
        }
    }

    // MARK: Read receipts (§ signals): ephemeral CT 7 letters, never
    // stored, never mirrored, never retried.

    /// Conversations this session already receipted, per conversation id.
    private var receiptedUpTo: [String: String] = [:]
    private var receiptInFlight: Set<String> = []

    /// Tells the peer how far this device has read. One-to-one only.
    func sendReadReceipt(convId: String) async {
        guard let conv = vault.conversations[convId],
              let relay = relay, let id = identity,
              let contact = vault.contacts[conv.contactId],
              contact.accountId != id.account_id, let last = conv.messages.last,
              last.from != "me" else { return }
        if receiptedUpTo[convId] == last.id || receiptInFlight.contains(convId) { return }
        receiptInFlight.insert(convId)
        defer { receiptInFlight.remove(convId) }
        do {
            let b = try await lookup(convId)
            guard b["account_id"] as? String == contact.accountId else { return }
            let convId2 = try Core.call("conversation_id", ["a": id.account_id, "b": contact.accountId]) as? String ?? ""
            // Deterministic CBOR: {0: bstr(n) up-to message id}.
            let idBytes = Self.bytes(last.id) ?? Data()
            var raw = Data([0xa1, 0x00, 0x58, UInt8(idBytes.count)])
            raw.append(idBytes)
            var envelopes: [String] = []
            for d in (b["devices"] as? [[String: Any]]) ?? [] {
                guard let pk = d["prekey_spki"] as? String, !pk.isEmpty,
                      (try? Core.callObject("fingerprint", ["spki": pk])) != nil else { continue }
                let sealed = try Core.callObject("seal_extension", [
                    "identity": JSONValue.of(id),
                    "to": ["account_id": b["account_id"] as? String ?? "", "device_id": d["device_id"] as? String ?? "", "prekey_spki": pk, "server_id": relay.id],
                    "content_type": 7,
                    "conversation_id": convId2,
                    "body": Self.hex(raw),
                    "now": Int(Date().timeIntervalSince1970),
                    "ttl": MESSAGE_TTL,
                ])
                if let e = sealed["envelope"] as? String { envelopes.append(e) }
            }
            guard !envelopes.isEmpty else { return }
            _ = try await RelayTransport.control(id, relay.info, relay.url, Op.send, ["envelopes": envelopes])
            receiptedUpTo[convId] = last.id
        } catch {
            // Receipts are advisory: a failed one is retried on the next
            // open, exactly like the web.
        }
    }

    /// Applies a received read receipt: {0: bstr(n) up-to id} — own
    /// letters up to that id get their second tick.
    func applyReadReceipt(contactAddress: String, bodyHex: String) {
        guard let raw = Self.bytes(bodyHex), raw.count >= 5,
              raw[0] == 0xa1, raw[1] == 0x00, raw[2] == 0x58 else { return }
        let n = Int(raw[3])
        guard n > 0, 4 + n <= raw.count else { return }
        let upTo = Self.hex(raw[4..<4 + n])
        guard var conv = vault.conversations[contactAddress],
              let idx = conv.messages.firstIndex(where: { $0.id == upTo }) else { return }
        let at = Int(Date().timeIntervalSince1970)
        for i in 0...idx where conv.messages[i].from == "me" && conv.messages[i].readAt == nil {
            conv.messages[i].readAt = at
        }
        vault.conversations[contactAddress] = conv
        vault.save()
    }

    // MARK: Typing notices (§ signals): ephemeral CT 6 letters — the
    // empty CBOR map, thirty seconds to live, never stored.

    /// One notice per conversation per 2.5 seconds while the keystrokes
    /// keep coming, exactly the web's rate.
    private var lastTypingSent: [String: Int] = [:]

    func sendTyping(address: String) {
        guard let relay = relay, let id = identity,
              let contact = vault.contacts[address],
              contact.accountId != id.account_id else { return }
        let t = Int(Date().timeIntervalSince1970)
        if t - (lastTypingSent[address] ?? 0) < 2 { return } // 2.5s, whole seconds
        lastTypingSent[address] = t
        Task {
            do {
                let b = try await lookup(address)
                guard b["account_id"] as? String == contact.accountId else { return }
                let convId = (try Core.call("conversation_id", ["a": id.account_id, "b": contact.accountId])) as? String ?? ""
                var envelopes: [String] = []
                for d in (b["devices"] as? [[String: Any]]) ?? [] {
                    guard let pk = d["prekey_spki"] as? String, !pk.isEmpty,
                          (try? Core.callObject("fingerprint", ["spki": pk])) != nil else { continue }
                    let sealed = try Core.callObject("seal_extension", [
                        "identity": JSONValue.of(id),
                        "to": ["account_id": b["account_id"] as? String ?? "", "device_id": d["device_id"] as? String ?? "", "prekey_spki": pk, "server_id": relay.id],
                        "content_type": 6,
                        "conversation_id": convId,
                        "body": "a0",
                        "now": t,
                        "ttl": 30,
                    ])
                    if let e = sealed["envelope"] as? String { envelopes.append(e) }
                }
                guard !envelopes.isEmpty else { return }
                _ = try await RelayTransport.control(id, relay.info, relay.url, Op.send, ["envelopes": envelopes])
            } catch {
                // Ephemeral: the next keystroke retries.
            }
        }
    }

    /// A peer's typing notice lights for six seconds.
    func noteTyping(senderAccount: String) {
        guard let addr = vault.contacts.first(where: { $0.value.accountId == senderAccount })?.key,
              var c = vault.contacts[addr] else { return }
        c.typingUntil = Int(Date().timeIntervalSince1970) + 6
        vault.contacts[addr] = c
        vault.save()
    }

    // MARK: Revisions (§ signals): edits (CT 8), retractions (CT 9),
    // reactions (CT 10). Durable letters sealed to the peer's devices and
    // this account's other devices, so every screen converges. A
    // redelivered copy applies to nothing.

    /// One deterministic CBOR item header, exactly the web's hand-rolled
    /// bytes: <24 inline, 0x58/0x78 one-byte length, 0x79 two-byte.
    nonisolated static func cborHeader(major: UInt8, length: Int) -> [UInt8] {
        let m = major << 5
        if length < 24 { return [m | UInt8(length)] }
        if length <= 0xff { return [m | 24, UInt8(length)] }
        return [m | 25, UInt8(length >> 8), UInt8(length & 0xff)]
    }

    /// Reads one CBOR text item: (string, next offset). Accepts the four
    /// definite forms the clients emit.
    nonisolated static func cborText(_ raw: Data, at o: Int) -> (String, Int)? {
        guard o < raw.count, raw[o] >> 5 == 3 else { return nil }
        let info = Int(raw[o] & 0x1f)
        var len = -1
        var start = o + 1
        if info < 24 { len = info }
        else if info == 24, o + 1 < raw.count, raw[o + 1] < 24 { len = Int(raw[o + 1]); start = o + 2 }
        else if info == 25, o + 2 < raw.count { len = (Int(raw[o + 1]) << 8) | Int(raw[o + 2]); start = o + 3 }
        else if info == 26, o + 4 < raw.count {
            len = (Int(raw[o + 1]) << 24) | (Int(raw[o + 2]) << 16) | (Int(raw[o + 3]) << 8) | Int(raw[o + 4])
            start = o + 5
        }
        guard len >= 0, start + len <= raw.count else { return nil }
        return (String(decoding: raw[start..<start + len], as: UTF8.self), start + len)
    }

    /// Seals one revision letter to everyone the original reached: the
    /// peer's devices (fresh prekeys only) plus this account's siblings.
    private func revision(to contactAddress: String, contentType: Int, bodyHex: String) async {
        guard let relay = relay, let id = identity, let contact = vault.contacts[contactAddress] else { return }
        do {
            let b = try await lookup(contactAddress)
            guard b["account_id"] as? String == contact.accountId else { return }
            let convId = (try Core.call("conversation_id", ["a": id.account_id, "b": contact.accountId])) as? String ?? ""
            var targets: [[String: String]] = []
            for d in (b["devices"] as? [[String: Any]]) ?? [] {
                guard let pk = d["prekey_spki"] as? String, !pk.isEmpty,
                      (try? Core.callObject("fingerprint", ["spki": pk])) != nil else { continue }
                targets.append(["account_id": b["account_id"] as? String ?? "", "device_id": d["device_id"] as? String ?? "", "prekey_spki": pk, "server_id": relay.id])
            }
            for s in try await siblingDevices() where (try? Core.callObject("fingerprint", ["spki": s.prekey_spki])) != nil {
                targets.append(["account_id": id.account_id, "device_id": s.device_id, "prekey_spki": s.prekey_spki, "server_id": relay.id])
            }
            var envelopes: [String] = []
            for to in targets {
                let sealed = try Core.callObject("seal_extension", [
                    "identity": JSONValue.of(id),
                    "to": to,
                    "content_type": contentType,
                    "conversation_id": convId,
                    "body": bodyHex,
                    "now": Int(Date().timeIntervalSince1970),
                    "ttl": MESSAGE_TTL,
                ])
                if let e = sealed["envelope"] as? String { envelopes.append(e) }
            }
            guard !envelopes.isEmpty else { return }
            _ = try await RelayTransport.control(id, relay.info, relay.url, Op.send, ["envelopes": envelopes])
        } catch {
            // Advisory: the next revision or a sibling sync converges
            // state; a missed revision dies with the letter's expiry.
        }
    }

    /// Edits a sent letter: new text to everyone it reached, author-only
    /// by construction — the receiver checks the editor against the
    /// letter. Deterministic CBOR: {0: bstr(16) id, 1: text}.
    func sendEdit(address: String, messageId: String, text: String) async {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let conv = vault.conversations[address],
              let i = conv.messages.firstIndex(where: { $0.id == messageId }),
              conv.messages[i].from == "me", conv.messages[i].retracted != true,
              !body.isEmpty else { return }
        let idBytes = Self.bytes(messageId) ?? Data()
        var raw = Data([0xa2, 0x00, 0x58, UInt8(idBytes.count)])
        raw.append(idBytes)
        raw.append(0x01)
        let t = Array(body.utf8)
        raw.append(contentsOf: Self.cborHeader(major: 3, length: t.count))
        raw.append(contentsOf: t)
        mark(address, id: messageId) { m in
            m.text = body
            m.editedAt = Int(Date().timeIntervalSince1970)
        }
        await revision(to: address, contentType: 8, bodyHex: Self.hex(raw))
    }

    /// Withdraws a sent letter everywhere it was delivered: {0: bstr id}.
    func sendRetract(address: String, messageId: String) async {
        guard let conv = vault.conversations[address],
              let i = conv.messages.firstIndex(where: { $0.id == messageId }),
              conv.messages[i].from == "me", conv.messages[i].retracted != true else { return }
        let fileId = conv.messages[i].attachment?.manifest["file_id"] as? String
        let idBytes = Self.bytes(messageId) ?? Data()
        var raw = Data([0xa1, 0x00, 0x58, UInt8(idBytes.count)])
        raw.append(idBytes)
        mark(address, id: messageId) { m in
            m.retracted = true
            m.text = ""
            m.attachment = nil
        }
        // A withdrawn attachment is dead weight on this device too.
        if let fileId { Attachment.deleteFile(fileId) }
        await revision(to: address, contentType: 9, bodyHex: Self.hex(raw))
    }

    /// Toggles this account's reaction on a letter and tells everyone the
    /// letter reached. Deterministic CBOR:
    /// {0: bstr(16) id, 1: text emoji, 2: uint op (1 add, 2 remove)}.
    func toggleReaction(address: String, messageId: String, emoji: String) async {
        guard let id = identity, let conv = vault.conversations[address],
              let i = conv.messages.firstIndex(where: { $0.id == messageId }),
              conv.messages[i].retracted != true else { return }
        let me = id.account_id
        let op: UInt8 = (conv.messages[i].reactions?[emoji]?.contains(me) ?? false) ? 2 : 1
        mark(address, id: messageId) { m in
            if m.reactions == nil { m.reactions = [:] }
            var list = m.reactions?[emoji] ?? []
            list.removeAll { $0 == me }
            if op == 1 { list.append(me) }
            if list.isEmpty { m.reactions?[emoji] = nil } else { m.reactions?[emoji] = list }
        }
        let idBytes = Self.bytes(messageId) ?? Data()
        var raw = Data([0xa2, 0x00, 0x58, UInt8(idBytes.count)])
        raw.append(idBytes)
        raw.append(0x01)
        let e = Array(emoji.utf8)
        raw.append(contentsOf: Self.cborHeader(major: 3, length: e.count))
        raw.append(contentsOf: e)
        raw.append(0x02)
        raw.append(op)
        await revision(to: address, contentType: 10, bodyHex: Self.hex(raw))
    }

    /// Applies a peer's (or a sibling device's) edit or retraction. The
    /// revision body names no conversation: the target id is globally
    /// unique. The editor must be the letter's author — mine may only be
    /// revised by my own account, theirs by theirs.
    func applyRevision(senderAccount: String, contentType: Int, bodyHex: String) {
        guard let raw = Self.bytes(bodyHex), raw.count >= 8,
              raw[0] == 0xa1 || raw[0] == 0xa2, raw[1] == 0x00, raw[2] == 0x58 else { return }
        let n = Int(raw[3])
        guard n > 0, 4 + n <= raw.count else { return }
        let targetId = Self.hex(raw[4..<4 + n])
        let o = 4 + n
        guard let mine = identity?.account_id else { return }
        for (addr, var conv) in vault.conversations {
            guard let i = conv.messages.firstIndex(where: { $0.id == targetId }) else { continue }
            if (conv.messages[i].from == "me") != (senderAccount == mine) { return } // not the author
            if contentType == 9 {
                conv.messages[i].retracted = true
                conv.messages[i].text = ""
            } else {
                guard raw[o] == 0x01, o + 1 < raw.count else { return } // key 1: text
                guard let (text, _) = Self.cborText(raw, at: o + 1) else { return }
                conv.messages[i].text = text
                conv.messages[i].editedAt = Int(Date().timeIntervalSince1970)
            }
            vault.conversations[addr] = conv
            vault.save()
            return
        }
    }

    /// Applies a peer's reaction. The removal path is self-authorising:
    /// it only ever removes entries naming the sender.
    func applyReaction(senderAccount: String, bodyHex: String) {
        guard let raw = Self.bytes(bodyHex), raw.count >= 8,
              raw[0] == 0xa2, raw[1] == 0x00, raw[2] == 0x58 else { return }
        let n = Int(raw[3])
        guard n > 0, 4 + n <= raw.count else { return }
        let targetId = Self.hex(raw[4..<4 + n])
        var o = 4 + n
        guard raw[o] == 0x01, o + 1 < raw.count, let (emoji, next) = Self.cborText(raw, at: o + 1) else { return }
        o = next
        guard o < raw.count, raw[o] == 0x02, o + 1 < raw.count, raw[o + 1] == 1 || raw[o + 1] == 2 else { return }
        let op = raw[o + 1]
        for (addr, var conv) in vault.conversations {
            guard let i = conv.messages.firstIndex(where: { $0.id == targetId }), conv.messages[i].retracted != true else { continue }
            if conv.messages[i].reactions == nil { conv.messages[i].reactions = [:] }
            var list = conv.messages[i].reactions?[emoji] ?? []
            list.removeAll { $0 == senderAccount }
            if op == 1 { list.append(senderAccount) }
            if list.isEmpty { conv.messages[i].reactions?[emoji] = nil } else { conv.messages[i].reactions?[emoji] = list }
            vault.conversations[addr] = conv
            vault.save()
            return
        }
    }

    /// Copies a letter into another conversation and sends it fresh.
    /// Attachments ride along when this device still holds the chunks.
    func forwardMessage(fromConvId: String, messageId: String, toConvId: String) async {
        guard fromConvId != toConvId,
              let m = vault.conversations[fromConvId]?.messages.first(where: { $0.id == messageId }),
              m.retracted != true else { return }
        await send(to: toConvId, m.text, attachment: m.attachment)
    }

    /// Retries a failed letter with its original text and attachment
    /// (the web's outbox, manual here): a fresh send under the same
    /// conversation, replacing the dead bubble.
    func retrySend(address: String, messageId: String) async {
        guard let conv = vault.conversations[address],
              let m = conv.messages.first(where: { $0.id == messageId }) else { return }
        vault.conversations[address]?.messages.removeAll { $0.id == messageId }
        vault.save()
        await send(to: address, m.text, attachment: m.attachment)
    }

    private func mark(_ address: String, id: String, _ change: (inout Message) -> Void) {
        guard var conv = vault.conversations[address],
              let i = conv.messages.firstIndex(where: { $0.id == id }) else { return }
        change(&conv.messages[i])
        vault.conversations[address] = conv
        vault.save()
    }

    // MARK: Receiving

    struct FetchItem: Codable {
        let envelope: String
        let sender_username: String
        let sender_root_spki: String
        let sender_manifest: String
        let sender_signing_spki: String
        let sender_profile: String?
    }

    /// Pulls the backlog once; the live stream keeps it current.
    func fetchOnce() async throws -> Int {
        defer { requestBackfillIfNeeded() }
        guard let relay = relay, let id = identity, relay.account != nil else { return 0 }
        // §6.3: a lapsed manifest makes the relay refuse everything but
        // MANIFEST_UPDATE (§6.2), so the refresh must come first or an
        // account that sat unattended past its validity could never recover.
        await ensureFreshManifest()
        // SPT/1.1 §7.2: top up the last-resort pool before the lookup
        // consumes a prekey from every active device.
        // Only against a relay that advertises DEVICE_REVOCATION (code 2,
        // §2.3: it also carries §7).
        if (relay.info.capabilities ?? []).contains(2) { await ensureLastResort(relayIndex: relayIndex) }
        let body = try await RelayTransport.control(id, relay.info, relay.url, Op.fetch, [:])
        let itemsData = try JSONSerialization.data(withJSONObject: body["items"] ?? [])
        let items = try JSONDecoder().decode([FetchItem].self, from: itemsData)
        try await handle(items)
        // The relay reports the pool level with every fetch (§13): trust
        // it over the local list. A failed top-up is recorded, not
        // swallowed — a silently dry pool is how the address goes dark.
        if let left = body["prekeys_left"] as? Int {
            do { try await replenish(relayLeft: left) } catch { lastPrekeyError = "replenish: \(error)" }
        }
        await healOwnPrekeys()
        await syncContainer()
        await refreshDescriptor()
        await probeQuota()
        return items.count
    }

    /// §2.2 descriptor refresh: the descriptor is a living document.
    /// Re-fetch each trusted relay's descriptor at most every six hours.
    /// A changed server id is a broken pin — the relay is refused
    /// outright (the pane's own promise: "if it ever presents a different
    /// key, Stillpost refuses the address"); a match adopts the advisory
    /// fields (capabilities, profile policy, VAPID key).
    func refreshDescriptor() async {
        guard let relay = relay, relay.account != nil, !relay.isBroken else { return }
        let now = Int(Date().timeIntervalSince1970)
        guard now - (relay.descriptorCheckedAt ?? 0) >= 6 * 3600 else { return }
        do {
            let found = try await RelayTransport.fetchDescriptor(relay.url)
            guard found.info.server_id == relay.id else {
                setBrokenPin(relayId: relay.id, reason: "This relay presented a different identity than the one you trusted. Stillpost refuses the address until you remove and re-add it.")
                return
            }
            if let i = vault.relays.firstIndex(where: { $0.id == relay.id }) {
                vault.relays[i].info = found.info
                vault.relays[i].descriptorCheckedAt = now
                vault.save()
            }
        } catch {
            /* unreachable this once; the next cadence retries */
        }
    }

    /// SPT/1.1 §12.1: the stream received a fresh resume token; keep it
    /// for the next reconnect.
    func noteResumeToken(_ token: String) {
        guard let relay = relay, let i = vault.relays.firstIndex(where: { $0.id == relay.id }) else { return }
        vault.relays[i].resumeToken = token
        vault.save()
    }

    /// SPT/1.1 §12.2: probe the account's transfer-storage quota once; a
    /// relay that answers UNSUPPORTED_OPERATION is not asked again.
    func probeQuota() async {
        guard let relay = relay, relay.account != nil, relay.quota == nil, !relay.isBroken else { return }
        do {
            guard let id = identity else { return }
            let out = try await RelayTransport.control(id, relay.info, relay.url, Op.quotaGet, [:])
            guard let used = out["0"] as? Int, let quota = out["1"] as? Int else { return }
            if let i = vault.relays.firstIndex(where: { $0.id == relay.id }) {
                vault.relays[i].quota = QuotaUsage(used: used, quota: quota)
                vault.save()
            }
        } catch {
            if case let RelayError.status(name, _) = error, name == "UNSUPPORTED_OPERATION" {
                quotaUnsupported = true
            }
            /* anything else is transient; the next sync retries */
        }
    }

    private func setBrokenPin(relayId: String, reason: String) {
        if let i = vault.relays.firstIndex(where: { $0.id == relayId }) {
            vault.relays[i].brokenPin = reason
            vault.save()
        }
    }

    func handle(_ items: [FetchItem]) async throws {
        guard let relay = relay, let id = identity, relay.account != nil, !items.isEmpty else { return }
        var acks: [String] = []
        for item in items {
            // A blocked sender's letters are acknowledged and dropped
            // before decryption - silent and deniable (§9.4). The envelope
            // id is enough to ack; nothing is opened.
            if let blocked = vault.contacts.values.first(where: { $0.blockedAt != nil && $0.rootSpki == item.sender_root_spki }) {
                if let eid = try? Core.call("envelope_id", ["envelope": item.envelope]) as? String { acks.append(eid) }
                _ = blocked
                continue
            }
            // A call signal is routed like a peer message (§16.1) but is
            // never a letter: open it in the call model and ack the
            // envelope id. Nothing is stored, nothing renders.
            if (try? Core.call("envelope_class", ["envelope": item.envelope]) as? String) == "call_signal" {
                await calls.receive(item)
                if let eid = try? Core.call("envelope_id", ["envelope": item.envelope]) as? String { acks.append(eid) }
                continue
            }
            if (try? Core.call("cms_kind", ["envelope": item.envelope]) as? String) == "kek" {
                // A group letter under a sender chain (§32.1.5): opened
                // by open_group, not open_peer. Held texts are acked too —
                // the device keeps them until the key lands.
                _ = await receiveGroupText(relayIndex: relayIndex, item: item)
                if let eid = try? Core.call("envelope_id", ["envelope": item.envelope]) as? String { acks.append(eid) }
                continue
            }
            do {
                // §7.2: a flagged last-resort prekey is reusable — the
                // open pool is the one-time keys plus retained flagged
                // ones (active and rotated-out within the window).
                let acct = relay.account!
                let pool = acct.prekeys
                let retired = acct.retired ?? []
                let msg = try Core.callObject("open_peer", [
                    "identity": JSONValue.of(id),
                    "item": JSONValue.of(item),
                    "prekeys": JSONValue.of(pool + retired),
                    "now": Int(Date().timeIntervalSince1970),
                ])
                // One-time prekey consumed: delete the private half (§13.2).
                // The flagged one is reusable (§7.2) — never consumed.
                if (msg["opened_last_resort"] as? Bool) != true, let ski = msg["prekey_ski"] as? String {
                    vault.relays[relayIndex].account?.prekeys.removeAll { $0.ski == ski }
                }
                // Device mirror (§15.9): state from a sibling device,
                // not a letter. Apply and ack.
                if msg["content_type"] as? Int == Self.ctDeviceMirror {
                    if let body = msg["body"] as? String { await applyMirror(bodyHex: body) }
                    if let mid = msg["message_id"] as? String { acks.append(mid) }
                    continue
                }
                guard let senderAccount = msg["sender_account_id"] as? String,
                      let senderUsername = msg["sender_username"] as? String,
                      let senderRoot = msg["sender_root_spki"] as? String else { continue }
                let text = msg["text"] as? String ?? ""
                let contentType = msg["content_type"] as? Int ?? 1
                // A shared pack uses content type 11 (§30.3).
                if contentType == Packs.CT_PACK {
                    if let hex = msg["body"] as? String, let decoded = Packs.decodeBody(hex) {
                        _ = Packs.importPack(self, decoded: decoded)
                    }
                    if let mid = msg["message_id"] as? String { acks.append(mid) }
                    continue
                }
                // Control letters (typing 6, read 7, edit 8, retract 9,
                // reaction 10, group 64/65) are protocol traffic, never
                // rendered: ack them and move on. Rendering them is what
                // produced columns of empty bubbles.
                if contentType == 7 {
                    // The receipt names the conversation by sender, not
                    // by a username we've resolved yet: derive the address
                    // from the envelope the same way letters do.
                    let addr = "\(senderUsername)@\(relay.host)"
                    applyReadReceipt(contactAddress: addr, bodyHex: msg["body"] as? String ?? "")
                    if let mid = msg["message_id"] as? String { acks.append(mid) }
                    continue
                }
                // Revisions (edit 8, retract 9) and reactions (10) are
                // addressed by target id, not conversation: apply and ack.
                if contentType == 6 {
                    noteTyping(senderAccount: senderAccount)
                    if let mid = msg["message_id"] as? String { acks.append(mid) }
                    continue
                }
                if contentType == 8 || contentType == 9 {
                    applyRevision(senderAccount: senderAccount, contentType: contentType, bodyHex: msg["body"] as? String ?? "")
                    if let mid = msg["message_id"] as? String { acks.append(mid) }
                    continue
                }
                if contentType == 10 {
                    applyReaction(senderAccount: senderAccount, bodyHex: msg["body"] as? String ?? "")
                    if let mid = msg["message_id"] as? String { acks.append(mid) }
                    continue
                }
                // Group control (§32.1): state (64) and sender keys (65)
                // travel pairwise; group letters (66) under sender keys.
                if contentType == Groups.ctState {
                    await receiveGroupState(relayIndex: relayIndex, msg: msg)
                    if let mid = msg["message_id"] as? String { acks.append(mid) }
                    continue
                }
                if contentType == Groups.ctSenderKey {
                    receiveSenderKey(msg: msg)
                    if let mid = msg["message_id"] as? String { acks.append(mid) }
                    continue
                }
                if ![1, 2].contains(contentType) {
                    if let mid = msg["message_id"] as? String { acks.append(mid) }
                    continue
                }
                let address = "\(senderUsername)@\(relay.host)"
                if vault.contacts[address] == nil {
                    vault.contacts[address] = Contact(id: address, accountId: senderAccount, rootSpki: senderRoot, username: senderUsername)
                }
                var remote: Attachment.Ref?
                if contentType == 2, let a = msg["attachment"] as? [String: Any] {
                    var manifest = a
                    let locs = (manifest.removeValue(forKey: "locations") as? [[String: Any]]) ?? []
                    var ref = Attachment.Ref.from(manifest: manifest)
                    ref.locations = locs.compactMap { l in
                        guard let sid = l["server_id"] as? String, let tid = l["transfer_id"] as? String else { return nil }
                        return Attachment.Location(server_id: sid, transfer_id: tid)
                    }
                    ref.status = "remote"
                    remote = ref
                    let downloadRef = ref
                    // Small images and voice notes download on arrival,
                    // like the web's auto-fetch (8 MiB cap). The bytes
                    // land in the attachment cache; the bubble finds
                    // them there on its first render.
                    if let kind = manifest["kind"] as? String, ["image", "voice"].contains(kind),
                       let size = manifest["size"] as? Int, size <= 8 << 20,
                       let fid = manifest["file_id"] as? String,
                       let aid = identity {
                        let relays = vault.relays.filter { $0.account != nil }
                        Task {
                            guard AttachmentCache.load(fid) == nil else { return }
                            if let bytes = try? await Attachment.download(aid, relays, downloadRef, onProgress: { _ in }) {
                                AttachmentCache.store(fid, bytes)
                            }
                        }
                    }
                }
                // Profiles travel with letters (§31.7).
                await ingestSenderProfile(item.sender_profile, root: senderRoot, address: address)
                var conv = vault.conversations[address] ?? Conversation(id: address, relayId: relay.id, contactId: address)
                let messageId = msg["message_id"] as? String ?? UUID().uuidString
                if !conv.messages.contains(where: { $0.id == messageId }) {
                    var received = Message(id: messageId, from: senderAccount, text: text,
                                           at: msg["created_at"] as? Int ?? Int(Date().timeIntervalSince1970), state: "delivered")
                    received.attachment = remote
                    if let quote = msg["reply_to"] as? String { received.replyTo = quote }
                    // A letter that arrives while nobody is looking raises a
                    // local notification (no letter text in it).
                    let who = vault.contacts[address]?.displayName ?? senderUsername
                    Task { @MainActor in
                        await Notifier.shared.requestIfUndetermined()
                        await Notifier.shared.letterArrived(address: address, name: who)
                    }
                    // §7.3: the notice keys on this device's own flagged
                    // prekey having opened the letter, not the sender's claim.
                    if (msg["last_resort"] as? Bool) == true { received.degraded = true }
                    conv.messages.append(received)
                    conv.updatedAt = conv.messages.last!.at
                    // Unread: a letter that arrived while this conversation
                    // was not open (§ like the web's hidden-tab rule). No
                    // watermark here — a direct letter is unread even when
                    // it shares a second with an older read; only mirrored
                    // letters (Mirror.swift) are watermarked, because a
                    // sibling's read event can race its own letter copy.
                    if selectedConversation != address {
                        conv.unread = (conv.unread ?? 0) + 1
                    }
                    if selectedConversation == address {
                        conv.readUntil = max(conv.readUntil ?? 0, received.at)
                    }
                }
                vault.conversations[address] = conv
                if let stored = conv.messages.last { mirrorMessage(conv: conv, message: stored) }
                if let mid = msg["message_id"] as? String { acks.append(mid) }
            } catch {
                // An unopenable letter stays queued; it is not acked and
                // will be retried on the next fetch. Never drop silently.
                lastReceiveError = error.localizedDescription
                continue
            }
        }
        vault.save()
        if !acks.isEmpty {
            _ = try? await RelayTransport.control(id, relay.info, relay.url, Op.ack, ["message_ids": acks])
        }
        // Keep the pool healthy after consumption (§13).
        try? await replenish()
    }

    /// Re-uploads this device's prekeys when its own directory entry
    /// cannot receive: a prekey missing or unparseable on the relay (the
    /// "der: truncated header" residue of re-join churn) means every
    /// sender skips this device. Once per session; the upload is
    /// idempotent and the relay accepts fresh records.
    private var healedPrekeys = false
    /// SPT/1.1 §12.2: this relay answered UNSUPPORTED_OPERATION to
    /// QUOTA_GET, so the probe is not repeated.
    private var quotaUnsupported = false
    func healOwnPrekeys() async {
        guard !healedPrekeys, let relay = relay, let id = identity, relay.account != nil else { return }
        healedPrekeys = true
        guard let b = try? await RelayTransport.control(id, relay.info, relay.url, Op.lookup, ["address": addressOf(relay)]) else { return }
        guard let me = (b["devices"] as? [[String: Any]])?.first(where: { $0["device_id"] as? String == id.device_id }) else { return }
        let pk = me["prekey_spki"] as? String
        if pk == nil || pk!.isEmpty || (try? Core.callObject("fingerprint", ["spki": pk!])) == nil {
            try? await replenish(force: true)
        }
    }

    /// Tops the one-time prekey pool back up when it runs low. The
    /// relay's `prekeys_left` is authoritative when known: the local
    /// list can drift (restore, erase, expiry on the relay side) and a
    /// device that trusts only its own list goes quiet exactly when it
    /// is needed most.
    /// SPT/1.1 §7.1/§7.4: every device publishes one flagged last-resort
    /// prekey alongside its one-time pool and rotates it at half-life. The
    /// rotated-out key's private half is retained for MESSAGE_TTL (the
    /// letters' retention window) so letters sealed just before rotation
    /// still open (§7.4); the relay replaces its copy when the new record
    /// lands (§7.4: at most one flagged key per device is held).
    private func flaggedPrekey(_ id: Identity) throws -> (prekey: Prekey, record: String) {
        let now = Int(Date().timeIntervalSince1970)
        let p = try Core.callObject("new_prekey", [
            "identity": JSONValue.of(id),
            "now": now,
            "ttl": LAST_RESORT_TTL,
            "last_resort": true,
        ])
        let prekey = Prekey(seed: p["seed"] as? String ?? "", ski: p["ski"] as? String ?? "",
                            expires_at: p["expires_at"] as? Int ?? 0, last_resort: true)
        return (prekey, p["record"] as? String ?? "")
    }

    func ensureLastResort(relayIndex: Int) async {
        guard let id = identity, var acct = vault.relays[relayIndex].account else { return }
        let now = Int(Date().timeIntervalSince1970)
        // Retired flagged keys age out with the letters that could use them.
        acct.retired = (acct.retired ?? []).filter { now - ($0.dropped_at ?? 0) < MESSAGE_TTL }
        let flagged = acct.prekeys.first { $0.last_resort == true }
        if let flagged, flagged.expires_at > now + LAST_RESORT_TTL / 2 {
            if acct.retired != (vault.relays[relayIndex].account?.retired ?? []) {
                vault.relays[relayIndex].account?.retired = acct.retired
                vault.save()
            }
            return
        }
        guard let made = try? flaggedPrekey(id) else { return }
        // Publish first: committing a key the relay never saw would leave
        // the device believing it is last-resort-reachable when it is not.
        // The new private half is kept either way once the upload lands.
        guard (try? await RelayTransport.control(id, vault.relays[relayIndex].info, vault.relays[relayIndex].url, Op.prekeyUpload, ["records": [made.record]])) != nil else { return }
        if let flagged {
            var old = flagged
            old.dropped_at = now
            acct.retired = (acct.retired ?? []) + [old]
            acct.prekeys.removeAll { $0.ski == flagged.ski }
        }
        acct.prekeys.append(made.prekey)
        // Re-read: the await above may have interleaved with a replenish.
        if var latest = vault.relays[relayIndex].account {
            latest.retired = acct.retired
            latest.prekeys = latest.prekeys.filter { $0.last_resort != true } + [made.prekey]
            vault.relays[relayIndex].account = latest
        }
        vault.save()
    }

    func replenish(force: Bool = false, relayLeft: Int? = nil) async throws {
        guard let relay = relay, let id = identity, var acct = relay.account else { return }
        let fresh = acct.prekeys.filter { $0.expires_at > Int(Date().timeIntervalSince1970) }
        let have = relayLeft ?? fresh.count
        // Uploads replace the relay-side pool, so a replenish is only
        // worth doing below the low-water mark, and it always publishes
        // a full target pool - never a delta. The healthy path touches
        // nothing: with the five-second check this runs all day, and a
        // vault write every five seconds would be pure churn.
        if !force, have >= PREKEY_LOW_WATER {
            if fresh.count != acct.prekeys.count {
                acct.prekeys = fresh
                var acct = vault.relays[relayIndex].account
            acct?.prekeys = fresh
            vault.relays[relayIndex].account = acct
                vault.save()
            }
            return
        }
        acct.prekeys = fresh
        var records: [String] = []
        var keep: [Prekey] = fresh
        let need = PREKEY_TARGET
        for _ in 0..<need {
            guard let p = try? Core.callObject("new_prekey", ["identity": JSONValue.of(id), "now": Int(Date().timeIntervalSince1970), "ttl": PREKEY_TTL]) else { break }
            keep.append(Prekey(seed: p["seed"] as? String ?? "", ski: p["ski"] as? String ?? "", expires_at: p["expires_at"] as? Int ?? 0))
            records.append(p["record"] as? String ?? "")
        }
        if !records.isEmpty {
            // The wire body key for op 3 is "records" (label 0) - the
            // register op's "prekeys" key is a different label. A wrong
            // key here failed the whole upload silently and left this
            // device unreceivable while the vault piled up fresh keys.
            _ = try await RelayTransport.control(id, relay.info, relay.url, Op.prekeyUpload, ["records": records])
            var acct = vault.relays[relayIndex].account
            acct?.prekeys = keep
            vault.relays[relayIndex].account = acct
            vault.save()
        }
    }
}

// MARK: - SPT-012 backup container (SPECIFICATION-1.1 §4): one byte
// envelope for export, device-to-device restore, and migration. The
// container carries DATA, never identity keys; the recovery phrase is the
// root seed's carrier. All cryptography (Argon2id profile, SPBC envelope)
// happens inside the core via backup_write/backup_open; the client only
// builds the payload and ships bytes. This replaces the 1.0 PBKDF2 export,
// whose web and macOS variants could not read each other (audit #17).

enum Backup {
    /// The §4.5 payload for this vault: contacts by host-scoped address,
    /// group metadata, per-conversation flags. Identity keys, per-device
    /// key material, and chain keys are deliberately absent.
    static func payload(_ vault: Vault) throws -> [String: Any] {
        guard let id = vault.identity else {
            throw RelayError.unreachable("Create your account before exporting a backup.")
        }
        let contacts = vault.contacts.values.map { c -> [String: Any] in
            var d: [String: Any] = [
                "account_id": c.accountId,
                "root_spki": c.rootSpki,
            ]
            if let h = host(c.id), !c.username.isEmpty { d["addresses"] = [h: c.username] }
            if let n = c.displayName, !n.isEmpty { d["nickname"] = n }
            if c.verified { d["verified"] = 1 }
            if c.blockedAt != nil { d["blocked"] = 1 }
            return d
        }
        let conversations = vault.conversations.values.map { c -> [String: Any] in
            var d: [String: Any] = [
                "address": c.id,
                "kind": c.groupId != nil ? 2 : 1,
            ]
            if c.pinned != nil { d["pinned"] = 1 }
            if let r = c.readUntil { d["last_read"] = r }
            return d
        }
        let groups = vault.groups.values.filter { !$0.removed }.map { g -> [String: Any] in
            [
                "group_id": g.state.group_id,
                "name": g.state.name,
                "created_at": g.state.created_at,
                "members": g.state.members.map { m in
                    ["account_id": m.account_id, "host": m.host, "username": m.username, "role": m.role] as [String: Any]
                },
            ]
        }
        return [
            "state_version": vault.stateVersion ?? 0,
            "account": ["account_id": id.account_id, "root_spki": id.root_spki],
            "contacts": contacts,
            "settings": [:] as [String: Any],
            "conversations_meta": conversations,
            "groups": groups,
        ]
    }

    private static func host(_ address: String) -> String? {
        let parts = address.split(separator: "@", maxSplits: 1)
        return parts.count == 2 ? String(parts[1]) : nil
    }

    /// Seals the vault into a container (.spbc bytes) under the passphrase
    /// profile (§4.4: Argon2id, honestly a backup passphrase, never a
    /// recovery phrase).
    static func export(vault: Vault, passphrase: String) throws -> Data {
        guard !passphrase.isEmpty else { throw RelayError.unreachable("Choose a passphrase first.") }
        let out = try Core.callObject("backup_write", [
            "profile": 2,
            "passphrase": passphrase,
            "payload": payload(vault),
            "now": Int(Date().timeIntervalSince1970),
        ])
        guard let hex = out["container"] as? String, let data = Data(hexString: hex) else {
            throw RelayError.unreachable("The core returned a malformed container.")
        }
        return data
    }

    /// Opens a container and returns its payload plus metadata. The core
    /// errors carry the human messages (wrong passphrase, not a container,
    /// too large).
    static func open(_ data: Data, passphrase: String) throws -> (payload: [String: Any], created: Int) {
        guard !passphrase.isEmpty else { throw RelayError.unreachable("Enter the backup passphrase.") }
        let out = try Core.callObject("backup_open", [
            "container": data.hexString,
            "passphrase": passphrase,
        ])
        guard let p = out["payload"] as? [String: Any] else {
            throw RelayError.unreachable("That container does not hold a backup payload.")
        }
        let meta = out["meta"] as? [String: Any] ?? [:]
        if (meta["profile"] as? Int) == 1 {
            throw RelayError.unreachable("That container is a sync copy: unlock it with your recovery phrase.")
        }
        return (p, meta["created"] as? Int ?? 0)
    }

    /// The recovery phrase for this account, derived on demand from the
    /// root seed; shown once per reveal, never stored.
    static func phrase(vault: Vault) throws -> String {
        guard let id = vault.identity else { throw RelayError.unreachable("Create your account first.") }
        let out = try Core.callObject("backup_phrase_from_seed", ["seed": id.root_seed])
        guard let phrase = out["phrase"] as? String else {
            throw RelayError.unreachable("The core could not derive the phrase.")
        }
        return phrase
    }

    /// Applies a container payload to a vault (§4.6). `replace` starts from
    /// an empty vault; `merge` keeps this device's contacts and unions the
    /// container's in. Group metadata is surfaced as a count only: chain
    /// keys do not survive restore and the group re-entry flow is a
    /// declared SPT/1.1 open item.
    static func apply(_ payload: [String: Any], mode: String, to vault: Vault) -> Vault {
        var v = vault
        if mode == "replace" {
            var fresh = Vault()
            fresh.stateVersion = Vault.currentStateVersion
            v = fresh
        }
        let hosts = Set(v.relays.map { $0.host })
        var contacts = v.contacts
        let container = payload["contacts"] as? [[String: Any]] ?? []
        for c in container {
            guard let accountId = c["account_id"] as? String else { continue }
            let addresses = c["addresses"] as? [String: String] ?? [:]
            // Prefer an address on a relay this device already holds; any
            // host still yields an addressbook entry that resolves once the
            // relay is added.
            let (host, username) = addresses.sorted { hosts.contains($0.key) && !hosts.contains($1.key) }.first
                .map { ($0.key, $0.value) } ?? ("", "")
            guard !username.isEmpty else { continue }
            let address = "\(username)@\(host)"
            let existing = contacts[address]
            contacts[address] = Contact(
                id: address,
                accountId: accountId,
                rootSpki: (c["root_spki"] as? String) ?? existing?.rootSpki ?? "",
                username: username,
                verified: (c["verified"] as? Int) == 1 ? true : existing?.verified ?? false,
                blockedAt: (c["blocked"] as? Int) == 1 ? (existing?.blockedAt ?? Int(Date().timeIntervalSince1970)) : existing?.blockedAt,
                displayName: (c["nickname"] as? String) ?? existing?.displayName,
                verifiedAt: (c["verified"] as? Int) == 1 ? (existing?.verifiedAt ?? Int(Date().timeIntervalSince1970)) : existing?.verifiedAt,
            )
        }
        v.contacts = contacts
        return v
    }

    /// How many groups the container knows about, for the restore summary.
    static func groupCount(_ payload: [String: Any]) -> Int {
        (payload["groups"] as? [[String: Any]] ?? []).count
    }
}

extension Data {
    /// Lowercase hex text, the container codec's byte convention (§4.5).
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
    init?(hexString: String) {
        guard hexString.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(hexString.count / 2)
        var index = hexString.startIndex
        while index < hexString.endIndex {
            guard let b = UInt8(hexString[index...hexString.index(index, offsetBy: 1)], radix: 16) else { return nil }
            bytes.append(b)
            index = hexString.index(index, offsetBy: 2)
        }
        self.init(bytes)
    }
}
