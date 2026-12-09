// Settings operations: profile publish, device directory, pairing,
// blocking, account deletion. Parity with the web client's settings.

import Foundation
import SPCore

extension AppModel {
    struct DeviceInfo: Identifiable {
        let id: String // device_id
        let hasPrekeys: Bool
        let lastResort: Bool // this entry's prekey is the flagged reusable one (§7.1)
        let epoch: Int
        let status: Int // 0 active, 1 revoked, 2 expired
        let signingFingerprint: String
        let encryptionFingerprint: String
        let createdAt: Int
        func isThisDevice(_ me: String?) -> Bool { id == me }
    }

    /// The account's devices, from the relay's directory (§6.2).
    func ownDevices() async throws -> [DeviceInfo] {
        guard let relay = relay, let id = identity else { return [] }
        let b = try await RelayTransport.control(id, relay.info, relay.url, Op.lookup, ["address": addressOf(relay)])
        let devices = b["devices"] as? [[String: Any]] ?? []
        return devices.map { d in
            let mf = (try? Core.callObject("manifest_info", ["manifest": d["manifest"] as? String ?? ""])) ?? [:]
            return DeviceInfo(
                id: d["device_id"] as? String ?? "",
                hasPrekeys: d["prekey_spki"] != nil,
                lastResort: (d["last_resort"] as? Int) == 1,
                epoch: mf["epoch"] as? Int ?? 0,
                status: mf["status"] as? Int ?? 0,
                signingFingerprint: mf["signing_fingerprint"] as? String ?? "",
                encryptionFingerprint: mf["encryption_fingerprint"] as? String ?? "",
                createdAt: mf["created_at"] as? Int ?? 0)
        }
    }

    /// Builds and submits a MANIFEST_UPDATE (SPT/1.1 §5.1): every active
    /// device from the directory re-signed at the next epoch; `overrides`
    /// maps device id to 0/1/2 and absent entries keep their status.
    /// Returns the number of queued letters the relay discarded (§5.2).
    @discardableResult
    func manifestUpdate(overrides: [String: Int] = [:]) async throws -> Int {
        guard let relay = relay, let id = identity else { throw RelayError.unreachable("No account.") }
        let b = try await RelayTransport.control(id, relay.info, relay.url, Op.lookup, ["address": addressOf(relay)])
        let acctEpoch = ((try? Core.callObject("manifest_info", ["manifest": b["manifest"] as? String ?? ""])) ?? [:])["epoch"] as? Int ?? 0
        var entries: [[String: Any]] = []
        var epoch = acctEpoch
        for d in (b["devices"] as? [[String: Any]]) ?? [] {
            guard let cose = d["manifest"] as? String, !cose.isEmpty else { continue }
            let mf = (try? Core.callObject("manifest_info", ["manifest": cose])) ?? [:]
            epoch = max(epoch, mf["epoch"] as? Int ?? 0)
            let devID = mf["device_id"] as? String ?? ""
            entries.append([
                "device_id": devID,
                "status": overrides[devID] ?? (mf["status"] as? Int ?? 0),
                "signing_fingerprint": mf["signing_fingerprint"] as? String ?? "",
                "encryption_fingerprint": mf["encryption_fingerprint"] as? String ?? "",
                "created_at": mf["created_at"] as? Int ?? 0,
            ])
        }
        let set = try Core.callObject("manifest_update", [
            "identity": JSONValue.of(id),
            "entries": entries,
            "epoch": epoch + 1,
            "now": Int(Date().timeIntervalSince1970),
            "validity": 30 * 86400,
        ])
        let manifests = set["manifests"] as? [String] ?? []
        let res = try await RelayTransport.control(id, relay.info, relay.url, Op.manifestUpdate, ["manifests": manifests])
        if let idx = vault.relays.indices.first(where: { vault.relays[$0].id == relay.id }), let acct = vault.relays[idx].account {
            var a = acct
            a.manifest = manifests.first ?? a.manifest
            vault.relays[idx].account = a
            vault.save()
        }
        return res["dropped"] as? Int ?? 0
    }

    /// Revokes one device of this account (§5). Returns the number of
    /// queued letters the relay discarded — the user sees this number.
    @discardableResult
    func revokeDevice(_ deviceId: String) async throws -> Int {
        if deviceId == identity?.device_id {
            throw RelayError.unreachable("This device cannot revoke itself; do it from another device.")
        }
        return try await manifestUpdate(overrides: [deviceId: 1])
    }

    /// SPT/1.1 §6.2 cadence: refresh when less than half the validity
    /// window remains or fewer than 24 h are left, checked on each
    /// successful fetch. A lapsed manifest still answers MANIFEST_UPDATE.
    func ensureFreshManifest() async {
        guard let relay = relay, relay.account?.manifest != nil, relay.account?.manifest != "" else { return }
        guard let mfInfo = try? Core.callObject("manifest_info", ["manifest": relay.account!.manifest!]),
              let validUntil = mfInfo["valid_until"] as? Int, let validFrom = mfInfo["valid_from"] as? Int else { return }
        let nowSec = Int(Date().timeIntervalSince1970)
        let remaining = validUntil - nowSec
        let window = validUntil - validFrom
        guard remaining <= max(24 * 3600, window / 2) else { return }
        _ = try? await manifestUpdate()
    }

    // MARK: Note-to-Self sync (SPT/1.1 §8)

    private static var containerSyncedAt: [String: Int] = [:]

    /// §8.6: refresh the account's sync slot with a fresh container
    /// snapshot, debounced to at most one write per 60 s and only when the
    /// relay advertises NOTE_TO_SELF_SYNC (capability 1). Never fatal: a
    /// failed write just means the recovery point stays one step older.
    func syncContainer() async {
        guard let relay = relay, let ident = identity, relay.account != nil,
              (relay.info.capabilities ?? []).contains(1) else { return }
        let nowSec = Int(Date().timeIntervalSince1970)
        if nowSec - (Self.containerSyncedAt[relay.id] ?? 0) < 60 { return }
        Self.containerSyncedAt[relay.id] = nowSec
        do {
            let payload = try Backup.payload(vault)
            let gen = (relay.account?.syncGen ?? 0) + 1
            let idx = vault.relays.indices.first ?? 0
            vault.relays[idx].account?.syncGen = try await putContainer(relay, ident, gen, payload)
            vault.save()
        } catch {
            /* the next fetch retries; recovery falls back to a manual import */
        }
    }

    /// One SYNC_PUT with the §8.4 rebase: on SYNC_CONFLICT, fetch the
    /// current generation, write at the next free one, and retry once.
    private func putContainer(_ relay: Relay, _ id: Identity, _ gen: Int, _ payload: [String: Any]) async throws -> Int {
        do {
            return try await syncPut(relay, id, gen, payload)
        } catch RelayError.statusDetail("SYNC_CONFLICT", _) {
            let got = try await RelayTransport.control(id, relay.info, relay.url, Op.syncGet, [:])
            let current = got["generation"] as? Int ?? 0
            return try await syncPut(relay, id, current + 1, payload)
        }
    }

    private func syncPut(_ relay: Relay, _ id: Identity, _ gen: Int, _ payload: [String: Any]) async throws -> Int {
        let out = try Core.callObject("backup_write", [
            "profile": 1,
            "seed": id.root_seed,
            "payload": payload,
            "now": Int(Date().timeIntervalSince1970),
            "generation": gen,
        ])
        guard let container = out["container"] as? String else {
            throw RelayError.unreachable("The core returned a malformed container.")
        }
        let res = try await RelayTransport.control(id, relay.info, relay.url, Op.syncPut, [
            "generation": gen,
            "blob": container,
        ])
        return res["generation"] as? Int ?? gen
    }

    /// §8.7 fresh-install recovery: the 24-word phrase plus the relay the
    /// user just added. Derives the root seed from the phrase, joins the
    /// account as a new device (retrying at the tombstone-disclosed
    /// minimum epoch), pulls the container from the sync slot, and
    /// restores contacts and settings. An empty or unreadable slot still
    /// leaves a working account (identity + username from the root).
    func recoverAccount(phrase rawPhrase: String) async throws -> (username: String, restored: Bool) {
        guard let relay = relay else { throw RelayError.unreachable("No relay trusted yet.") }
        let words = rawPhrase.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .components(separatedBy: CharacterSet.whitespacesAndNewlines)
            .filter { !$0.isEmpty }
        guard words.count == 24 else {
            throw RelayError.unreachable("A recovery phrase is 24 words.")
        }
        let seedOut = try Core.callObject("backup_seed_from_phrase", ["phrase": words.joined(separator: " ")])
        guard let seed = seedOut["seed"] as? String else {
            throw RelayError.unreachable("That phrase does not parse.")
        }
        let idOut = try Core.callObject("device_identity", ["root_seed": seed])
        let ident = try JSONDecoder().decode(Identity.self, from: JSONSerialization.data(withJSONObject: idOut))
        vault.identity = ident
        var records: [String] = []
        var keep: [Prekey] = []
        for _ in 0..<PREKEY_TARGET {
            let p = try Core.callObject("new_prekey", ["identity": idOut, "now": Int(Date().timeIntervalSince1970), "ttl": PREKEY_TTL])
            keep.append(Prekey(seed: p["seed"] as? String ?? "", ski: p["ski"] as? String ?? "", expires_at: p["expires_at"] as? Int ?? 0))
            records.append(p["record"] as? String ?? "")
        }
        var manifest = try Core.callObject("manifest", ["identity": idOut, "now": Int(Date().timeIntervalSince1970)])["manifest"] as? String ?? ""
        var username = ""
        for attempt in 0..<2 {
            do {
                let reg = try await RelayTransport.control(ident, relay.info, relay.url, Op.register, [
                    "manifest": manifest,
                    "prekeys": records,
                ])
                guard let regAccount = reg["account_id"] as? String, regAccount == ident.account_id else {
                    throw RelayError.unreachable("The relay registered a different account than this device holds. Aborted.")
                }
                username = reg["username"] as? String ?? ""
                break
            } catch let e as RelayError {
                if case let .statusDetail(_, body) = e, attempt == 0,
                   let minEpoch = body["min_epoch"] as? Int, minEpoch > 1 {
                    // The tombstone refusal disclosed the minimum epoch; retry there.
                    manifest = try Core.callObject("manifest", ["identity": idOut, "now": Int(Date().timeIntervalSince1970), "epoch": minEpoch])["manifest"] as? String ?? ""
                    continue
                }
                vault.identity = nil
                throw e
            }
        }
        vault.relays[relayIndex].account = Account(username: username, prekeys: keep, createdAt: Int(Date().timeIntervalSince1970), manifest: manifest)
        vault.relays[relayIndex].account?.syncGen = 0
        vault.save()
        var restored = false
        do {
            let got = try await RelayTransport.control(ident, relay.info, relay.url, Op.syncGet, [:])
            vault.relays[relayIndex].account?.syncGen = got["generation"] as? Int ?? 0
            if let blob = got["blob"] as? String,
               let opened = try? Core.callObject("backup_open", ["container": blob, "seed": seed]),
               let payload = opened["payload"] as? [String: Any] {
                // Merge keeps the relays and this fresh device's empty
                // contact list while adopting the container's contacts.
                vault = Backup.apply(payload, mode: "merge", to: vault)
                vault.identity = ident
                vault.save()
                restored = true
            }
        } catch {
            /* bare account: identity and username still recovered (§8.7) */
        }
        return (username, restored)
    }

    /// Publishes a profile: signed by the account root (§31), sequence
    /// advanced past whatever the relay currently holds.
    /// Publishes the profile, optionally with a new avatar. `avatar` is
    /// the picked image data (any format NSImage can read); 'keep' reuses
    /// the published one; nil removes it. Sequence is time-based like the
    /// web (§31): max(prev+1, now), so a restored device never collides.
    func publishProfile(_ text: [String: String], avatar: Data? = nil, avatarType: String = "image/png", keepAvatar: Bool = false, on target: Relay? = nil) async throws {
        guard let relay = target ?? relay, let id = identity else { throw RelayError.unreachable("No account.") }
        let b = try await RelayTransport.control(id, relay.info, relay.url, Op.lookup, ["address": addressOf(relay)])
        var sequence = 0
        var prevAvatar: AvatarRef?
        if let recordHex = b["profile"] as? String,
           let prev = try? Core.callObject("verify_profile", ["root_spki": id.root_spki, "record": recordHex]) {
            sequence = prev["sequence"] as? Int ?? 0
            prevAvatar = Self.avatarRef(from: prev["records"] as? [String: Any])
        }
        var records: [String: Any] = text.filter { !$0.value.isEmpty }
        // The preferred relay uses the signed profile (SPECIFICATION-1.1
        // §9) — published on the account's designated (first) relay only,
        // so a mirror never claims to be what it is not. Advisory:
        // readers may still reach us on any relay they share with us.
        if relay.id == vault.relays.first?.id {
            records["relay.primary"] = "\(relay.id)@\(relay.host)"
        }
        var upload: String?
        var newRef: AvatarRef?
        if let bytes = avatar {
            upload = Self.hex(bytes)
            let digest = try Core.call("sha384", ["data": upload ?? ""]) as? String ?? ""
            newRef = AvatarRef(media_type: avatarType, digest: digest, length: bytes.count)
        } else if keepAvatar, let prevAvatar {
            newRef = prevAvatar
        }
        if let ref = newRef {
            records["avatar"] = ["media_type": ref.media_type, "digest": ref.digest, "length": ref.length]
        }
        let nowSec = Int(Date().timeIntervalSince1970)
        let signed = try Core.callObject("sign_profile", [
            "identity": JSONValue.of(id),
            "records": records,
            "sequence": max(sequence + 1, nowSec),
            "now": nowSec,
        ])
        var body: [String: Any] = ["record": signed["record"] as? String ?? ""]
        if let upload { body["avatar"] = upload }
        _ = try await RelayTransport.control(id, relay.info, relay.url, Op.profilePublish, body)
        // Adopt our own publish immediately (the sweep would too).
        await adoptOwnProfile(record: signed["record"] as? String, on: relay)
        if let bytes = avatar, let ref = newRef {
            storeOwnAvatar(ref, bytes: bytes, on: relay)
        }
    }

    /// The current published profile, verified, for the settings pane.
    /// Text records only - the avatar uses the Account cache.
    func ownProfile() async throws -> [String: String] {
        guard let relay = relay, let id = identity else { return [:] }
        let b = try await RelayTransport.control(id, relay.info, relay.url, Op.lookup, ["address": addressOf(relay)])
        guard let recordHex = b["profile"] as? String else { return [:] }
        let p = try Core.callObject("verify_profile", ["root_spki": id.root_spki, "record": recordHex])
        return Self.textRecords(p["records"] as? [String: Any])
    }

    /// Text records only: the avatar is an object and goes to its own
    /// reference. This split is why a naive [String: String] cast
    /// silently produced an empty profile (§31 fix).
    static func textRecords(_ records: [String: Any]?) -> [String: String] {
        guard let records else { return [:] }
        return records.filter { $0.value is String && $0.key != "avatar" }.mapValues { $0 as! String }
    }

    /// Parses the signed `relay.primary` value (SPECIFICATION-1.1 §9):
    /// `{server id (96 hex)}@{host}[:port]`, split on the first `@`.
    /// A malformed value is ignored — the designation is advisory
    /// (§9.2), never an error.
    static func parsePrimaryRelay(_ v: String) -> PrimaryRelayRef? {
        guard let at = v.firstIndex(of: "@"), at > v.startIndex else { return nil }
        let id = String(v[v.startIndex..<at])
        let host = String(v[v.index(after: at)...])
        guard id.count == 96, id.allSatisfy({ $0.isHexDigit }), !host.isEmpty else { return nil }
        return PrimaryRelayRef(serverId: id.lowercased(), host: host)
    }

    static func avatarRef(from records: [String: Any]?) -> AvatarRef? {
        guard let a = records?["avatar"] as? [String: Any],
              let mt = a["media_type"] as? String, let d = a["digest"] as? String,
              let n = a["length"] as? Int else { return nil }
        return AvatarRef(media_type: mt, digest: d, length: n)
    }

    nonisolated static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    /// Downloads and verifies an avatar by digest (§31.4): the bytes are
    /// only shown when their sha384 matches the published reference.
    func fetchAvatar(accountId: String, ref: AvatarRef) async -> Data? {
        guard let relay = relay, let id = identity else { return nil }
        guard let b = try? await RelayTransport.control(id, relay.info, relay.url, Op.profileAvatar, ["account_id": accountId, "digest": ref.digest]),
              let hexData = b["avatar"] as? String,
              let bytes = Self.bytes(hexData) else { return nil }
        guard (try? Core.call("sha384", ["data": hexData]) as? String) == ref.digest else { return nil }
        return bytes
    }

    nonisolated static func bytes(_ hexString: String) -> Data? {
        var data = Data(capacity: hexString.count / 2)
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2, limitedBy: hexString.endIndex) ?? hexString.endIndex
            guard let byte = UInt8(hexString[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }

    func storeOwnAvatar(_ ref: AvatarRef, bytes: Data, on target: Relay? = nil) {
        guard let relay = target ?? relay, let i = vault.relays.firstIndex(where: { $0.id == relay.id }) else { return }
        vault.relays[i].account?.avatar = ref
        vault.relays[i].account?.avatarData = bytes
        vault.save()
    }

    // MARK: Pairing (§17.1) — this device holds the account and provisions another.

    struct PairingSession {
        let code: String
        let secret: String
        let beaconKey: String
    }

    /// Mints a pairing code and publishes the beacon for the new device.
    func pairingBegin() async throws -> PairingSession {
        guard let relay = relay, let id = identity, relay.account != nil else { throw RelayError.unreachable("No account.") }
        let s = try Core.callObject("pairing_new")
        let session = PairingSession(code: s["code"] as? String ?? "",
                                     secret: s["secret"] as? String ?? "",
                                     beaconKey: s["beacon_key"] as? String ?? "")
        let beacon = try Core.callObject("pairing_beacon_new", [
            "identity": JSONValue.of(id),
            "username": relay.account!.username,
            "secret": session.secret,
            "now": Int(Date().timeIntervalSince1970),
        ])["beacon"] as? String ?? ""
        _ = try await RelayTransport.control(id, relay.info, relay.url, Op.pairingOpen, ["beacon_key": session.beaconKey, "beacon": beacon])
        return session
    }

    struct PairingRequestInfo {
        let deviceLabel: String
        let encryptionSpki: String
    }

    /// One poll of the beacon: returns a pending request, if any.
    func pairingPoll(_ session: PairingSession) async throws -> PairingRequestInfo? {
        guard let relay = relay, let id = identity else { return nil }
        let read = try await RelayTransport.control(id, relay.info, relay.url, Op.pairingRead, ["beacon_key": session.beaconKey])
        guard let request = read["request"] as? String else { return nil }
        let info = try Core.callObject("pairing_request_read", ["request": request, "code": session.code])
        return PairingRequestInfo(deviceLabel: info["device_id"] as? String ?? "new device",
                                  encryptionSpki: info["encryption_spki"] as? String ?? "")
    }

    /// Seals the account root to the requesting device and answers (§17.1).
    func pairingApprove(_ session: PairingSession, _ request: PairingRequestInfo) async throws {
        guard let relay = relay, let id = identity, relay.account != nil else { return }
        let b = try await RelayTransport.control(id, relay.info, relay.url, Op.lookup, ["address": addressOf(relay)])
        let epoch = (try Core.callObject("manifest_info", ["manifest": b["manifest"] as? String ?? ""]))["epoch"] as? Int ?? 1
        let response = try Core.callObject("pairing_response_new", [
            "identity": JSONValue.of(id),
            "username": relay.account!.username,
            "epoch": epoch,
            "encryption_spki": request.encryptionSpki,
            "now": Int(Date().timeIntervalSince1970),
        ])["response"] as? String ?? ""
        _ = try await RelayTransport.control(id, relay.info, relay.url, Op.pairingRespond, ["beacon_key": session.beaconKey, "response": response])
    }

    // MARK: Blocking (§9.4) — silent, deniable: ack and drop before decrypt.

    func toggleBlock(_ address: String) {
        guard var c = vault.contacts[address] else { return }
        c.blockedAt = c.blockedAt == nil ? Int(Date().timeIntervalSince1970) : nil
        vault.contacts[address] = c
        vault.save()
    }

    var blockedAddresses: [String] {
        vault.contacts.values.filter { $0.blockedAt != nil }.map { $0.id }.sorted()
    }

    // MARK: Danger zone

    /// Deletes the account on the relay (§21): the address, its directory
    /// entry, queued letters, and attachment storage. Then forgets the
    /// relay locally. Any device holding the root may do this.
    func deleteAccount() async throws {
        guard let relay = relay, let id = identity else { return }
        _ = try await RelayTransport.control(id, relay.info, relay.url, Op.accountDelete, [:])
        vault.relays.removeAll { $0.id == relay.id }
        vault.conversations = vault.conversations.filter { $0.value.relayId != relay.id }
        vault.save()
    }

    /// Replaces the vault wholesale (backup restore, §8.2).
    func restore(_ v: Vault) {
        vault = v
        vault.save()
    }

    /// Erases this device: every key, relay, contact and letter held
    /// locally (§8.2's local half). The relay keeps the account; with a
    /// backup the identity can be restored, without one it can't.
    func eraseThisDevice() {
        vault.erase()
        vault.save()
    }
}

// MARK: - Linking this device to an existing account (§17.1, new-device side)

extension AppModel {
    struct LinkProbe {
        let url: String
        let info: RelayInfo
        let host: String
        let secret: String
        let code: String
        let beaconKey: String
        let device: [String: Any]
        let account: [String: Any]
    }

    /// New device, before approval: recover the secret from the code,
    /// verify the relay and the beacon, and hold fresh device keys in
    /// memory. Nothing is persisted (§17.1).
    func linkProbe(hostInput: String, code: String) async throws -> LinkProbe {
        let key = try Core.callObject("pairing_key", ["code": code])
        let base = RelayTransport.normalizeUrl(hostInput)
        let found = try await RelayTransport.fetchDescriptor(base)
        let device = try Core.callObject("pairing_identity_new")
        let read: [String: Any]
        do {
                    read = try await RelayTransport.controlDevice(device, found.info, found.url, Op.pairingRead,
                                                    ["unregistered": true, "beacon_key": key["beacon_key"] as? String ?? ""])
        } catch let e as RelayError {
            if case .status("PAIRING_NOT_FOUND", _) = e {
                throw RelayError.unreachable("That code isn't live on \(found.host). Check the relay address and ask the other device for a fresh code.")
            }
            throw e
        }
        guard read["beacon"] != nil else {
            throw RelayError.unreachable("That code isn't live on \(found.host). It may have expired; ask for a fresh one.")
        }
        let account = try Core.callObject("pairing_beacon_read", [
            "beacon": read["beacon"] as? String ?? "",
            "code": key["code"] as? String ?? "",
        ])
        return LinkProbe(url: found.url, info: found.info, host: found.host,
                         secret: key["secret"] as? String ?? "",
                         code: key["code"] as? String ?? "",
                         beaconKey: key["beacon_key"] as? String ?? "",
                         device: device, account: account)
    }

    /// New device, after approval: publish the request, wait for the
    /// sealed account root, adopt the identity, register this device
    /// with fresh prekeys, and persist the relay (§17.1).
    func linkComplete(_ p: LinkProbe, onStep: @escaping (String) -> Void) async throws {
        onStep("Asking the other device…")
        let device = p.device
        let request = try Core.callObject("pairing_request_new", ["identity": device, "code": p.code, "now": Int(Date().timeIntervalSince1970)])["request"] as? String ?? ""
                _ = try await RelayTransport.controlDevice(device, p.info, p.url, Op.pairingWrite,
                                             ["beacon_key": p.beaconKey, "request": request])

        onStep("Waiting for the other device to approve…")
        var response: String? = nil
        for _ in 0..<150 {
            if Task.isCancelled { throw CancellationError() }
            try await Task.sleep(nanoseconds: 2_000_000_000)
                        let read = try await RelayTransport.controlDevice(device, p.info, p.url, Op.pairingRead,
                                                        ["unregistered": true, "beacon_key": p.beaconKey])
            response = read["response"] as? String
            if response != nil { break }
        }
        guard let response else {
            throw RelayError.unreachable("The other device didn't approve in time. Ask for a fresh code and start again.")
        }

        onStep("Opening the sealed account…")
        let prov = try Core.callObject("pairing_response_read", [
            "identity": device,
            "response": response,
            "signing_spki": p.account["signing_spki"] as? String ?? "",
            "account_id": p.account["account_id"] as? String ?? "",
        ])
        guard prov["account_id"] as? String == p.account["account_id"] as? String else {
            throw RelayError.unreachable("The account in the sealed response does not match the one shown. Nothing was changed.")
        }
        let id = try Core.callObject("device_identity_seeded", [
            "root_seed": prov["root_seed"] as? String ?? "",
            "sign_seed": device["sign_seed"] as? String ?? "",
            "enc_seed": device["enc_seed"] as? String ?? "",
            "device_id": device["device_id"] as? String ?? "",
        ])
        let identity = try JSONDecoder().decode(Identity.self, from: JSONSerialization.data(withJSONObject: id))

        onStep("Registering this device…")
        let prekeys = try makePrekeys(identity)
        let addDevice = { (epoch: Int) async throws -> Void in
            let manifest = try Core.callObject("manifest_at", ["identity": id, "epoch": epoch, "now": Int(Date().timeIntervalSince1970)])["manifest"] as? String ?? ""
            _ = try await RelayTransport.control(identity, p.info, p.url, Op.deviceAdd, ["manifest": manifest, "prekeys": prekeys.records])
        }
        do {
            try await addDevice((prov["epoch"] as? Int ?? 1) + 1)
        } catch let e as RelayError {
            // Another device may have added itself first, moving the epoch.
            guard case .status("AUTHORIZATION_FAILED", _) = e else { throw e }
            let b = try await RelayTransport.control(identity, p.info, p.url, Op.lookup,
                                                     ["address": "\(prov["username"] as? String ?? "")@\(p.host)"])
            let info = try Core.callObject("manifest_info", ["manifest": b["manifest"] as? String ?? ""])
            try await addDevice((info["epoch"] as? Int ?? 1) + 1)
        }

        let relay = Relay(id: p.info.server_id, url: p.url, host: p.host, info: p.info,
                          account: Account(username: prov["username"] as? String ?? "",
                                           prekeys: prekeys.keep,
                                           createdAt: Int(Date().timeIntervalSince1970)))
        vault.identity = identity
        // Replace any earlier entry for this relay (e.g. one added by
        // the trust step before the code was shown) - never duplicate.
        vault.relays.removeAll { $0.id == relay.id || $0.host == relay.host }
        vault.relays.append(relay)
        vault.save()
    }

    private struct Prekeys {
        let keep: [Prekey]
        let records: [String]
    }

    private func makePrekeys(_ id: Identity) throws -> Prekeys {
        var keep: [Prekey] = []
        var records: [String] = []
        let idAny = try JSONSerialization.jsonObject(with: JSONEncoder().encode(id))
        for _ in 0..<PREKEY_TARGET {
            let p = try Core.callObject("new_prekey", ["identity": idAny, "now": Int(Date().timeIntervalSince1970), "ttl": PREKEY_TTL])
            keep.append(Prekey(seed: p["seed"] as? String ?? "", ski: p["ski"] as? String ?? "", expires_at: p["expires_at"] as? Int ?? 0))
            records.append(p["record"] as? String ?? "")
        }
        return Prekeys(keep: keep, records: records)
    }
}

extension AppModel {
    /// stillpost://pair?host=<host>&code=<code> — a scanned pairing QR
    /// opening this app directly as the new device.
    func acceptPairLink(_ url: URL) {
        guard url.scheme == "stillpost", url.host == "pair" else { return }
        let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard let h = q.first(where: { $0.name == "host" })?.value,
              let c = q.first(where: { $0.name == "code" })?.value else { return }
        // A device that already holds the account doesn't join again.
        guard vault.relays.allSatisfy({ $0.account == nil }) else { return }
        pendingPair = PairIntent(host: h, code: c)
    }

    /// stillpost://raj@stillpost.dev (or stillpost://to?address=…) —
    /// an address link: open the conversation, or prefill the start
    /// field. The plain address stays the canonical shareable form;
    /// this is the convenience layer.
    func acceptAddressLink(_ url: URL) {
        guard url.scheme == "stillpost" else { return }
        var address: String? = nil
        if url.host == "to" {
            let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            address = q.first(where: { $0.name == "address" })?.value
        } else if let user = url.user, let host = url.host, !user.isEmpty {
            address = "\(user)@\(host)"
        }
        guard let address, address.contains("@"), !address.hasPrefix("pair") else { return }
        pendingAddress = address
        railTab = 0
    }

    /// Drops a relay that was appended during onboarding but never got
    /// an account (creation failed or was cancelled).
    /// The 60-digit safety code two identities derive together; both
    /// sides must read the same digits in person (§ verification).
    /// Takes the contact's ACCOUNT ID - the core parses both arguments
    /// as key hex, so an address here fails with "odd-length hex".
    func safetyCode(contactId: String) async throws -> String {
        guard let id = identity else { throw RelayError.unreachable("No identity.") }
        let account = vault.contacts[contactId]?.accountId ?? contactId
        return try Core.call("safety_code", ["a": id.account_id, "b": account]) as? String ?? ""
    }

    // MARK: Conversation ops (context menu, like the web's chat list)

    func pinConversation(_ id: String) {
        guard var c = vault.conversations[id] else { return }
        c.pinned = c.pinned == nil ? Int(Date().timeIntervalSince1970) : nil
        vault.conversations[id] = c
        vault.save()
    }

    func archiveConversation(_ id: String) {
        guard var c = vault.conversations[id] else { return }
        if c.archivedAt == nil { c.archivedAt = Int(Date().timeIntervalSince1970) } else { c.archivedAt = nil }
        vault.conversations[id] = c
        vault.save()
    }

    /// Deletes the conversation on this device only; the contact's copy
    /// and the relay's stored letters are untouched.
    func deleteConversation(_ id: String) {
        vault.conversations.removeValue(forKey: id)
        if selectedConversation == id { selectedConversation = nil }
        vault.save()
    }

    /// Removes one letter from this device's view only.
    func deleteMessageLocally(convId: String, messageId: String) {
        guard var c = vault.conversations[convId] else { return }
        c.messages.removeAll { $0.id == messageId }
        vault.conversations[convId] = c
        vault.save()
    }

    func unverify(contactId: String) {
        guard var c = vault.contacts[contactId] else { return }
        c.verifiedAt = nil
        vault.contacts[contactId] = c
        vault.save()
    }

    func markVerified(contactId: String) {
        guard var c = vault.contacts[contactId] else { return }
        c.verifiedAt = Int(Date().timeIntervalSince1970)
        vault.contacts[contactId] = c
        vault.save()
    }

    /// Device-side forget: this Mac stops using the relay. The account
    /// on the relay stays until deleted (danger zone of the account).
    func forgetRelay(host: String) {
        guard vault.relays.count > 1 else { return }
        vault.relays.removeAll { $0.host == host }
        vault.save()
    }

    func forgetUnclaimedRelay(host: String) {
        vault.relays.removeAll { $0.host == host && $0.account == nil }
        vault.save()
    }
}

// MARK: - Reverse pairing (§17.1, both directions)

extension AppModel {
    /// Newcomer side: mint a code locally (no account, no relay call)
    /// and show it; the account holder answers by publishing its beacon
    /// under this code's beacon key. The poll is `linkProbe`, which
    /// keeps saying PAIRING_NOT_FOUND until the holder answers.
    func pairingStartLocal() throws -> PairingSession {
        let s = try Core.callObject("pairing_new")
        return PairingSession(code: s["code"] as? String ?? "",
                              secret: s["secret"] as? String ?? "",
                              beaconKey: s["beacon_key"] as? String ?? "")
    }

    /// Holder side: adopt a code the NEW device generated. Recovers the
    /// beacon key from the code and publishes this account's beacon
    /// under it; the newcomer's poll then finds the account and the
    /// normal request/approve flow takes over.
    func pairingAdopt(code: String) async throws -> PairingSession {
        guard let relay = relay, let id = identity, relay.account != nil else {
            throw RelayError.unreachable("No account on this relay.")
        }
        let key = try Core.callObject("pairing_key", ["code": code])
        let session = PairingSession(code: key["code"] as? String ?? code,
                                     secret: key["secret"] as? String ?? "",
                                     beaconKey: key["beacon_key"] as? String ?? "")
        let beacon = try Core.callObject("pairing_beacon_new", [
            "identity": JSONValue.of(id),
            "username": relay.account!.username,
            "secret": session.secret,
            "now": Int(Date().timeIntervalSince1970),
        ])["beacon"] as? String ?? ""
        _ = try await RelayTransport.control(id, relay.info, relay.url, Op.pairingOpen, ["beacon_key": session.beaconKey, "beacon": beacon])
        return session
    }
}

// MARK: - Profile sync (§31, §31.7): per-relay, converging on the relay's
// directory. Whichever device published last wins; every device adopts on
// the sweep, and profiles also ride letters.

extension AppModel {
    private var profileSweptKey: String { "profileSwept:\(relay?.id ?? "?")" }

    /// Adopts a profile record published by any device of this account:
    /// verify against our own root, then accept only if it advances the
    /// sequence we already hold.
    func adoptOwnProfile(record: String?, on target: Relay? = nil) async {
        guard let record, !record.isEmpty, let relay = target ?? relay, let id = identity,
              relay.account != nil else { return }
        guard let p = try? Core.callObject("verify_profile", ["root_spki": id.root_spki, "record": record]),
              let seq = p["sequence"] as? Int else { return }
        // An empty cache holds no sequence: a decode bug once left
        // profile {} at a high sequence, which would have blocked every
        // later adoption. Records decide, not a bare number.
        if let prev = relay.account?.profileSequence, !(relay.account?.profile ?? [:]).isEmpty, seq <= prev { return }
        let all = p["records"] as? [String: Any]
        let records = Self.textRecords(all)
        let ref = Self.avatarRef(from: all)
        guard let i = vault.relays.firstIndex(where: { $0.id == relay.id }) else { return }
        vault.relays[i].account?.profile = records
        // Sequence is only meaningful alongside records: an empty record
        // set resets the gate so the next real publish adopts.
        vault.relays[i].account?.profileSequence = records.isEmpty ? nil : seq
        // Avatar: adopt the reference; fetch bytes if we don't hold them.
        let prevRef = vault.relays[i].account?.avatar
        vault.relays[i].account?.avatar = ref
        if ref?.digest != prevRef?.digest { vault.relays[i].account?.avatarData = nil }
        vault.save()
        if let ref, vault.relays[i].account?.avatarData == nil,
           let bytes = await fetchAvatar(accountId: id.account_id, ref: ref) {
            storeOwnAvatar(ref, bytes: bytes, on: relay)
        }
    }

    /// Ingests a profile that arrived with a letter (§31.7): the sender's
    /// display name, verified against their root key.
    func ingestSenderProfile(_ record: String?, root: String, address: String) async {
        guard let record, !record.isEmpty, let contact = vault.contacts[address] else { return }
        guard let p = try? Core.callObject("verify_profile", ["root_spki": root, "record": record]),
              let seq = p["sequence"] as? Int else { return }
        let prev = (contact.displayName == nil && contact.avatar == nil) ? 0 : (contact.profileSequence ?? 0)
        guard seq > prev else { return }
        let all = p["records"] as? [String: Any]
        let name = Self.textRecords(all)["name"] ?? ""
        let ref = Self.avatarRef(from: all)
        guard var c = vault.contacts[address] else { return }
        c.displayName = name.isEmpty ? nil : name
        if let pr = all?["relay.primary"] as? String {
            c.primaryRelay = Self.parsePrimaryRelay(pr)
        }
        c.profileSequence = seq
        let prevRef = c.avatar
        c.avatar = ref
        if ref?.digest != prevRef?.digest { c.avatarData = nil }
        vault.contacts[address] = c
        vault.save()
        if let ref, vault.contacts[address]?.avatarData == nil,
           let bytes = await fetchAvatar(accountId: c.accountId, ref: ref) {
            c.avatarData = bytes
            vault.contacts[address] = c
            vault.save()
        }
    }

    /// The slow sweep (§31.7): a quiet contact would never refresh, and
    /// a device that joined later would never see the profile a sibling
    /// published. One lookup for self, one per contact, every two
    /// minutes per relay.
    func sweepProfiles(force: Bool = false) async {
        guard let relay = relay, let id = identity, relay.account != nil else { return }
        let last = profileSweptAt[relay.id] ?? 0
        let nowSec = Int(Date().timeIntervalSince1970)
        guard force || nowSec - last >= 120 else { return }
        profileSweptAt[relay.id] = nowSec
        if let b = try? await RelayTransport.control(id, relay.info, relay.url, Op.lookup, ["address": addressOf(relay)]) {
            await adoptOwnProfile(record: b["profile"] as? String)
        }
        for contact in vault.contacts.values {
            let addr = contact.id
            if contact.accountId == id.account_id {
                // The self contact (note-to-self) wears this account's own
                // profile: name and avatar from the cache we just adopted.
                if var c = vault.contacts[addr] {
                    let name = relay.account?.profile?["name"] ?? ""
                    if !name.isEmpty { c.displayName = name }
                    c.avatar = relay.account?.avatar
                    c.avatarData = relay.account?.avatarData
                    c.verifiedAt = c.verifiedAt ?? Int(Date().timeIntervalSince1970)
                    vault.contacts[addr] = c
                }
                continue
            }
            if let b = try? await RelayTransport.control(id, relay.info, relay.url, Op.lookup, ["address": addr]) {
                if let record = b["profile"] as? String {
                    await ingestSenderProfile(record, root: contact.rootSpki, address: addr)
                }
            }
        }
    }
}
