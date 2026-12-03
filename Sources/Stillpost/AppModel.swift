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
}

let PREKEY_TARGET = 100
let PREKEY_TTL = 14 * 86400
let MESSAGE_TTL = 7 * 86400

@Observable
final class AppModel {
    var vault: Vault
    var onboardingError: String?
    var busy = false
    var selectedConversation: String?
    /// The last send failure, for diagnostics and the smoke run.
    var lastSendError: String?
    /// The last receive failure, same purpose.
    var lastReceiveError: String?
    /// Live delivery (§15.6); created on demand, one per process.
    private(set) var stream: LiveStream?
    func startStream() {
        if stream == nil { stream = LiveStream(model: self) }
        stream?.start()
    }
    func stopStream() { stream?.stop() }

    init(vault: Vault = .load()) {
        self.vault = vault
    }

    var relay: Relay? { vault.relays.first }
    var identity: Identity? { vault.identity }

    // MARK: Onboarding

    /// Adds a relay after the user has seen and trusted its fingerprint.
    func addRelay(host: String) async throws {
        let base = RelayTransport.normalizeUrl(host)
        let found = try await RelayTransport.fetchDescriptor(base)
        // Re-present the fingerprint here: the UI shows it before this runs.
        vault.relays.append(Relay(id: found.info.server_id, url: found.url, host: found.host, info: found.info, account: nil))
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
        vault.relays[relayIndex].account = Account(username: username, prekeys: keep, createdAt: Int(Date().timeIntervalSince1970))
        vault.save()
    }

    private var relayIndex: Int { vault.relays.indices.first ?? 0 }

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
    }

    private func lookup(_ address: String) async throws -> [String: Any] {
        guard let relay = relay, let id = identity else { throw RelayError.unreachable("No account.") }
        return try await RelayTransport.control(id, relay.info, relay.url, Op.lookup, ["address": address])
    }

    /// Sends a text letter: look up, verify the account, seal to every
    /// ready device, submit. One letter, one ID across all seals.
    func send(to address: String, _ text: String) async {
        guard let relay = relay, let id = identity, let contact = vault.contacts[address] else { return }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        let msgId = "local-\(UUID().uuidString)"
        let msg = Message(id: msgId, from: "me", text: body, at: Int(Date().timeIntervalSince1970), state: "sending")
        vault.conversations[address]?.messages.append(msg)
        vault.conversations[address]?.updatedAt = msg.at
        vault.save()
        do {
            let b: [String: Any]
            do { b = try await lookup(address) } catch { lastSendError = "lookup: \(error)"; throw error }
            guard b["account_id"] as? String == contact.accountId else {
                throw RelayError.status("UNTRUSTED_CONTACT", "This address now belongs to a different account. Nothing was sent.")
            }
            let devices = b["devices"] as? [[String: Any]] ?? []
            let ready = devices.filter { $0["prekey_spki"] != nil }
            guard !ready.isEmpty else {
                throw RelayError.status("PREKEYS_EXHAUSTED", "The recipient has no fresh keys right now. Nothing was sent; try again after they come online.")
            }
            let realId = (try Core.call("new_message_id", [:])) as? String ?? msgId
            var envelopes: [String] = []
            for d in ready {
                let sealed: [String: Any]
                do { sealed = try Core.callObject("seal_text", [
                    "identity": JSONValue.of(id),
                    "to": [
                        "account_id": b["account_id"] as? String ?? "",
                        "device_id": d["device_id"] as? String ?? "",
                        "prekey_spki": d["prekey_spki"] as? String ?? "",
                        "server_id": relay.id,
                    ],
                    "text": body,
                    "now": Int(Date().timeIntervalSince1970),
                    "ttl": MESSAGE_TTL,
                    "message_id": realId,
                ])
                } catch let e { lastSendError = "seal: \(e)"; throw e }
                if let e = sealed["envelope"] as? String { envelopes.append(e) }
            }
            do { _ = try await RelayTransport.control(id, relay.info, relay.url, Op.send, ["envelopes": envelopes]) }
            catch let e { lastSendError = "submit: \(e)"; throw e }
            mark(address, id: msgId) { $0.state = "sent"; $0.id = realId }
        } catch {
            lastSendError = error.localizedDescription
            mark(address, id: msgId) { $0.state = "failed" }
        }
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
        guard let relay = relay, let id = identity, relay.account != nil else { return 0 }
        let body = try await RelayTransport.control(id, relay.info, relay.url, Op.fetch, [:])
        let itemsData = try JSONSerialization.data(withJSONObject: body["items"] ?? [])
        let items = try JSONDecoder().decode([FetchItem].self, from: itemsData)
        try await handle(items)
        return items.count
    }

    func handle(_ items: [FetchItem]) async throws {
        guard let relay = relay, let id = identity, relay.account != nil, !items.isEmpty else { return }
        var acks: [String] = []
        for item in items {
            do {
                let msg = try Core.callObject("open_peer", [
                    "identity": JSONValue.of(id),
                    "item": JSONValue.of(item),
                    "prekeys": JSONValue.of(relay.account!.prekeys),
                    "now": Int(Date().timeIntervalSince1970),
                ])
                // One-time prekey consumed: delete the private half (§13.2).
                if let ski = msg["prekey_ski"] as? String {
                    vault.relays[relayIndex].account?.prekeys.removeAll { $0.ski == ski }
                }
                guard let text = msg["text"] as? String,
                      let senderAccount = msg["sender_account_id"] as? String,
                      let senderUsername = msg["sender_username"] as? String,
                      let senderRoot = msg["sender_root_spki"] as? String else { continue }
                let address = "\(senderUsername)@\(relay.host)"
                if vault.contacts[address] == nil {
                    vault.contacts[address] = Contact(id: address, accountId: senderAccount, rootSpki: senderRoot, username: senderUsername)
                }
                var conv = vault.conversations[address] ?? Conversation(id: address, relayId: relay.id, contactId: address)
                let messageId = msg["message_id"] as? String ?? UUID().uuidString
                if !conv.messages.contains(where: { $0.id == messageId }) {
                    conv.messages.append(Message(id: messageId, from: senderAccount, text: text,
                                                 at: msg["created_at"] as? Int ?? Int(Date().timeIntervalSince1970), state: "delivered"))
                    conv.updatedAt = conv.messages.last!.at
                }
                vault.conversations[address] = conv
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
        await replenish()
    }

    /// Tops the one-time prekey pool back up when it runs low.
    func replenish() async {
        guard let relay = relay, let id = identity, var acct = relay.account else { return }
        let fresh = acct.prekeys.filter { $0.expires_at > Int(Date().timeIntervalSince1970) }
        guard fresh.count < PREKEY_TARGET else { return }
        acct.prekeys = fresh
        var records: [String] = []
        var keep: [Prekey] = fresh
        let need = PREKEY_TARGET - fresh.count
        for _ in 0..<need {
            guard let p = try? Core.callObject("new_prekey", ["identity": JSONValue.of(id), "now": Int(Date().timeIntervalSince1970), "ttl": PREKEY_TTL]) else { break }
            keep.append(Prekey(seed: p["seed"] as? String ?? "", ski: p["ski"] as? String ?? "", expires_at: p["expires_at"] as? Int ?? 0))
            records.append(p["record"] as? String ?? "")
        }
        if !records.isEmpty {
            _ = try? await RelayTransport.control(id, relay.info, relay.url, Op.prekeyUpload, ["prekeys": records])
            vault.relays[relayIndex].account?.prekeys = keep
            vault.save()
        }
    }
}
