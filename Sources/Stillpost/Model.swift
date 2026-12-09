// The vault: every secret this device holds, persisted as one JSON
// document in Application Support with complete file protection. The
// Keychain-backed store is the next hardening step; this file says so
// honestly rather than pretending.

import Foundation

struct Contact: Codable {
    let id: String // address on the relay, e.g. "sam@host"
    let accountId: String
    let rootSpki: String
    var username: String
    var verified: Bool = false
    /** Unix time the account blocked this contact. Their letters are
     * acknowledged and dropped on arrival - never decrypted into view. */
    var blockedAt: Int?
    /** The name from the contact's published profile, when one arrived
     * with a letter or a lookup (§31.7). */
    var displayName: String?
    /** Sequence of the last profile record ingested for this contact. */
    var profileSequence: Int?
    /** The contact's published avatar: reference plus verified bytes. */
    var avatar: AvatarRef?
    var avatarData: Data?
    /** The relay the contact designates as its preferred one
     * (SPECIFICATION-1.1 §9, the signed `relay.primary` profile key).
     * Advisory: letters still flow through any shared relay. */
    var primaryRelay: PrimaryRelayRef?
    /** Unix time the user compared safety codes in person and marked
     * this contact verified (§ safety codes). */
    var verifiedAt: Int?
    /** Unix time until which this contact last looked typing (§ signals:
     * ephemeral, six seconds per notice). */
    var typingUntil: Int?
}

struct Message: Codable, Identifiable {
    var id: String
    let from: String // "me" or the sender's account id
    var text: String
    let at: Int
    var state: String // sending | sent | failed
    /// An attached file (§14): manifest + locations, prepared locally,
    /// uploaded as opaque ciphertext.
    var attachment: Attachment.Ref?
    /// Unix time the peer acknowledged reading this letter (§ read
    /// receipts): a second tick on own letters.
    var readAt: Int?
    /// Why a send failed, shown on the bubble instead of staying mute.
    var error: String?
    /// Sealed through a recipient's flagged last-resort prekey (SPT/1.1
    /// §7.3): their one-time pool was empty. Disclosed under the bubble.
    var degraded: Bool?
    /// Message id (hex) this letter quotes, when it is a reply (§16).
    var replyTo: String?
    /// Unix time the author last edited this letter (CT 8).
    var editedAt: Int?
    /// Withdrawn everywhere it was delivered (CT 9): shown as a stub.
    var retracted: Bool?
    /// Emoji -> accounts that reacted, including this account (CT 10).
    var reactions: [String: [String]]?
    /// The sender's account id, when it is neither "me" nor a 1:1 peer
    /// (group letters are keyed by sender).
    var sender: String?
    /// A group event (§32.1.4): membership and rename notices render as
    /// centred system rows, never bubbles.
    var event: Bool?
    /// A delivery note for a letter that reached some members only.
    var detail: String?
}

struct Conversation: Codable, Identifiable {
    let id: String // the contact's address
    let relayId: String
    let contactId: String
    var messages: [Message] = []
    var updatedAt: Int = 0
    /// Unix time pinned to the top of the chat list (§ like the web).
    var pinned: Int?
    /// Unix time archived; archived conversations leave the main list.
    var archivedAt: Int?
    /// Letters that arrived while this conversation was not open. Cleared
    /// when the conversation is opened.
    var unread: Int?
    /// How far this account has read (§ unread): a mirrored letter older
    /// than this was already read on a sibling - it must not raise the
    /// badge, no matter which mirror packet lands first.
    var readUntil: Int?
    /// Set on a group conversation (§32.1): the group's id.
    var groupId: String?
}

struct Vault: Codable {
    var identity: Identity?
    var relays: [Relay] = []
    var contacts: [String: Contact] = [:] // by address
    var conversations: [String: Conversation] = [:] // by address
    /// Sticker and emoji packs (§30.3).
    var packs: [Packs.Pack] = []
    /// Groups (§32.1), by group id.
    var groups: [String: MailGroup] = [:]
    /// Sender keys that arrived before their group did.
    var orphanChains: [OrphanChain] = []
    /// Group letters held for chains that have not arrived yet.
    var heldTexts: [HeldText] = []
    /// SPT/1.1 §3.1 state ladder: absent = 0 (pre-field vault), 1 = current
    /// Boletus baseline. A value above `currentStateVersion` refuses to open
    /// (loud downgrade refusal, never silent reinterpretation).
    var stateVersion: Int?
    /// Transient, never persisted (excluded from CodingKeys): set by load()
    /// when the stored ladder is newer than this build understands.
    var blockedByNewerState = false
    /// Transient, never persisted: set by load() when the Keychain refused
    /// access to the vault. The app must then refuse to open AND refuse to
    /// save — writing an empty vault over an unreadable one destroys the
    /// account (this happened once after an ad-hoc rebuild).
    var keychainRefused: String?
    /// Where this vault persists. Tests and smoke runs point this at a
    /// temp directory so they can never touch a real user's vault.
    var dir: URL? = Vault.defaultDir()

    /// SPT/1.1 §2.1: the current state-ladder baseline this build writes.
    static let currentStateVersion = 1

    enum CodingKeys: String, CodingKey {
        case identity, relays, contacts, conversations, packs, groups
        case orphanChains, heldTexts, dir
        case stateVersion = "state_version"
    }

    static func defaultDir() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Stillpost", isDirectory: true)
    }

    static func load() -> Vault {
        var v = Vault()
        // Tests and smoke runs point dir at a temp directory; those stay on
        // plain files so they can never touch a real user's Keychain.
        if let dir = v.dir, dir != Vault.defaultDir() {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("vault.json"), options: .mappedIfSafe),
                  var loaded = try? JSONDecoder().decode(Vault.self, from: data) else { return v }
            Self.dropResidue(&loaded)
            Self.mergeDuplicateRelays(&loaded)
            Self.stateCheck(&loaded)
            return loaded
        }
        // The vault lives in the Keychain; a leftover plaintext vault.json
        // from before the migration is imported once and then removed.
        switch KeychainVault.read() {
        case .data(let data):
            guard var loaded = try? JSONDecoder().decode(Vault.self, from: data) else {
                v.keychainRefused = "Stillpost found its vault in the Keychain but could not read it. It will not overwrite it. Restore from a backup or another device."
                return v
            }
            Self.dropResidue(&loaded)
            Self.mergeDuplicateRelays(&loaded)
            Self.stateCheck(&loaded)
            return loaded
        case .refused(let status):
            v.keychainRefused = "macOS refused Stillpost access to its Keychain vault (error \(status)). The app will not overwrite it. Open the build that created it, or restore from a backup."
            return v
        case .notFound:
            break
        }
        guard let dir = v.dir,
              let data = try? Data(contentsOf: dir.appendingPathComponent("vault.json"), options: .mappedIfSafe),
              var loaded = try? JSONDecoder().decode(Vault.self, from: data) else { return v }
        Self.dropResidue(&loaded)
        Self.mergeDuplicateRelays(&loaded)
        Self.stateCheck(&loaded)
        let migrated = loaded
        migrated.save()
        return migrated
    }

    /// One record per pinned relay identity. Older builds appended a new
    /// entry every time the same relay was trusted again, so a vault can
    /// hold the same relay twice (the Relays pane showed it twice). Keep
    /// the record that carries the account; heal on every load.
    private static func mergeDuplicateRelays(_ loaded: inout Vault) {
        var firstIndex: [String: Int] = [:]
        var out: [Relay] = []
        for r in loaded.relays {
            if let i = firstIndex[r.id] {
                if out[i].account == nil && r.account != nil { out[i] = r }
                continue
            }
            firstIndex[r.id] = out.count
            out.append(r)
        }
        loaded.relays = out
    }

    /// SPT/1.1 §3.1/§3.3: vaults from the future refuse to open. The flag is
    /// transient; the stored bytes stay untouched until a newer app opens
    /// them or the user restores from a container.
    private static func stateCheck(_ loaded: inout Vault) {
        if (loaded.stateVersion ?? 0) > currentStateVersion {
            loaded.blockedByNewerState = true
        } else if (loaded.stateVersion ?? 0) < currentStateVersion {
            loaded.stateVersion = currentStateVersion
        }
    }

    /// Control letters once landed as empty received bubbles (a
    /// rendering bug since fixed); drop the stored residue: a real
    /// letter always has text or an attachment, in either direction,
    /// unless it was withdrawn.
    private static func dropResidue(_ loaded: inout Vault) {
        for (id, var conv) in loaded.conversations {
            let before = conv.messages.count
            conv.messages.removeAll { $0.text.isEmpty && $0.attachment == nil && $0.retracted != true }
            if conv.messages.count != before { loaded.conversations[id] = conv }
        }
    }

    /** Wipes every local secret and record: identity, relays, contacts,
     * conversations. The relay-side account is untouched. */
    mutating func erase() {
        identity = nil
        relays = []
        contacts = [:]
        conversations = [:]
    }

    func save() {
        guard let dir else { return }
        // Never overwrite a vault this build could not read: that is how a
        // rebuild with a new signature once destroyed a real account.
        if keychainRefused != nil { return }
        // Temp-dir vaults (tests, smoke) stay on plain files.
        if dir != Vault.defaultDir() {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(self) {
                try? data.write(to: dir.appendingPathComponent("vault.json"), options: [.atomic, .completeFileProtection])
            }
            return
        }
        guard let data = try? JSONEncoder().encode(self), KeychainVault.write(data) else {
            // Keychain refused: keep the plaintext file rather than lose
            // the account. A failed write is the one case where the old
            // storage stays authoritative.
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(self) {
                try? data.write(to: dir.appendingPathComponent("vault.json"), options: [.atomic, .completeFileProtection])
            }
            return
        }
        // The Keychain now holds the vault; the legacy plaintext file,
        // if any, must not linger.
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("vault.json"))
    }
}

// Persistence note (§5 platform commitments): the vault holds root and
// signing seeds — the account itself. It now lives in the Keychain
// (Keychain.swift) with `.completeFileProtection` kept only as the
// fallback for tests and for the rare case the Keychain refuses a write.
