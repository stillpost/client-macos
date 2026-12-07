import Foundation
import SPCore

/// Sticker and emoji packs, ported from the web's packs.svelte.ts. A pack
/// is a named set of small images; each item is a full attachment
/// manifest, so the ordinary attachment machinery moves the bytes. Packs
/// travel as peer content type 11: {0: name, 1: items}. Stickers
/// themselves ride ordinary attachment letters with `sticker: true`
/// inside the manifest — old clients render them as plain images (§30.3).
enum Packs {

    static let CT_PACK = 11
    static let PACK_TTL = 365 * 86400
    static let EMOJI_MAX = 64 * 1024
    static let STICKER_MAX = 512 * 1024

    struct Item: Codable {
        /// Shortcode for emoji use, display name for stickers.
        var name: String
        var role: String // sticker | emoji
        /// Full attachment manifest, JSON-encoded (the core's shape).
        var manifestJSON: String
        /// Where the ciphertext already sits; own packs upload on use.
        var locations: [Attachment.Location] = []

        var manifest: [String: Any] {
            (try? JSONSerialization.jsonObject(with: Data(manifestJSON.utf8))) as? [String: Any] ?? [:]
        }
        var ref: Attachment.Ref {
            var r = Attachment.Ref.from(manifest: manifest)
            r.locations = locations
            r.kind = "image"
            r.status = locations.isEmpty ? "preparing" : "ready"
            return r
        }
    }

    struct Pack: Codable {
        var id: String
        var name: String
        /// Own packs keep their plaintext chunks locally; imported don't.
        var own: Bool
        var items: [Item]
    }

    // MARK: Create / delete

    /// Creates a pack from image files. Emoji are small; stickers may be
    /// larger. Returns nil when nothing usable was given.
    @MainActor static func create(_ model: AppModel, name: String, images: [(name: String, data: Data, type: String)], role: String) async throws -> Pack? {
        let max = role == "emoji" ? EMOJI_MAX : STICKER_MAX
        var pack = Pack(id: "pack-\(UUID().uuidString)", name: name.trimmingCharacters(in: .whitespaces).isEmpty ? "Pack" : name.trimmingCharacters(in: .whitespaces), own: true, items: [])
        for img in images {
            guard img.type.hasPrefix("image/"), img.data.count <= max else { continue }
            let base = img.name.replacingOccurrences(of: "\\.[a-z0-9]+$", with: "", options: [.regularExpression, .caseInsensitive])
                .replacingOccurrences(of: "[^a-z0-9_-]+", with: "_", options: [.regularExpression, .caseInsensitive])
            let trimmed = String(base.prefix(24))
            var ref = try await Attachment.prepare(img.data, name: trimmed.isEmpty ? "item" : trimmed, type: img.type)
            var manifest = ref.manifest
            if role == "sticker" { manifest["sticker"] = true }
            ref = Attachment.Ref.from(manifest: manifest)
            pack.items.append(Item(name: trimmed.isEmpty ? "item" : trimmed, role: role, manifestJSON: ref.manifestJSON))
        }
        guard !pack.items.isEmpty else { return nil }
        model.vault.packs.append(pack)
        model.vault.save()
        return pack
    }

    @MainActor static func delete(_ model: AppModel, packId: String) {
        model.vault.packs.removeAll { $0.id == packId }
        model.vault.save()
    }

    // MARK: Wire (content type 11)

    /// Pack letter body: {0: name, 1: [{0: name, 1: role, 2: manifest
    /// JSON, 3: locations}]}. Locations tell the importer which relays
    /// hold the ciphertext, exactly as attachment letters do (§14.7).
    static func encodeBody(_ pack: Pack) throws -> String {
        let items: [[String: Any]] = pack.items.map { item in
            [
                "name": item.name,
                "role": item.role == "emoji" ? 1 : 0,
                "manifest": item.manifestJSON,
                "locations": item.locations.map { ["server_id": $0.server_id, "transfer_id": $0.transfer_id] },
            ]
        }
        return try Core.call("cbor_encode", ["value": ["name": pack.name, "items": items]]) as? String ?? ""
    }

    struct Decoded {
        var name: String
        var items: [(name: String, role: String, manifest: [String: Any], locations: [Attachment.Location])]
    }

    static func decodeBody(_ hex: String) -> Decoded? {
        guard let v = try? Core.callObject("cbor_decode", ["hex": hex]),
              let name = v["name"] as? String,
              let items = v["items"] as? [[String: Any]] else { return nil }
        var out: [(String, String, [String: Any], [Attachment.Location])] = []
        for it in items.prefix(128) {
            guard let n = it["name"] as? String,
                  let mj = it["manifest"] as? String,
                  let manifest = try? JSONSerialization.jsonObject(with: Data(mj.utf8)) as? [String: Any],
                  manifest["file_id"] != nil, manifest["chunk_count"] != nil else { continue }
            let role = (it["role"] as? Int) == 1 ? "emoji" : "sticker"
            let locs = ((it["locations"] as? [[String: Any]]) ?? []).compactMap { l -> Attachment.Location? in
                guard let sid = l["server_id"] as? String, let tid = l["transfer_id"] as? String else { return nil }
                return Attachment.Location(server_id: sid, transfer_id: tid)
            }
            out.append((String(n.prefix(32)), role, manifest, locs))
        }
        guard !out.isEmpty else { return nil }
        return Decoded(name: String(name.prefix(48)), items: out.map { ($0.0, $0.1, $0.2, $0.3) })
    }

    /// Uploads every item of a pack to one relay that isn't there yet.
    @MainActor static func upload(_ model: AppModel, _ relay: Relay, packId: String) async throws {
        guard let i = model.vault.packs.firstIndex(where: { $0.id == packId }),
              let id = model.identity else { return }
        for j in model.vault.packs[i].items.indices {
            let item = model.vault.packs[i].items[j]
            if item.locations.contains(where: { $0.server_id == relay.id }) { continue }
            let updated = try await Attachment.upload(id, relay, att: item.ref) { _ in }
            model.vault.packs[i].items[j].locations = updated.locations
        }
        model.vault.save()
    }

    /// Imports a received pack, merging items into an existing pack of
    /// the same name by digest. Returns the pack id.
    @discardableResult
    @MainActor static func importPack(_ model: AppModel, decoded: Decoded) -> String? {
        if let i = model.vault.packs.firstIndex(where: { $0.name == decoded.name }) {
            for it in decoded.items {
                let digest = it.manifest["digest"] as? String ?? ""
                if model.vault.packs[i].items.contains(where: { ($0.manifest["digest"] as? String) == digest }) { continue }
                model.vault.packs[i].items.append(Item(name: it.name, role: it.role, manifestJSON: String(data: (try? JSONSerialization.data(withJSONObject: it.manifest)) ?? Data(), encoding: .utf8) ?? "{}", locations: it.locations))
            }
            model.vault.save()
            return model.vault.packs[i].id
        }
        let pack = Pack(id: "pack-\(UUID().uuidString)", name: decoded.name, own: false,
                        items: decoded.items.map { it in
                            Item(name: it.name, role: it.role,
                                 manifestJSON: String(data: (try? JSONSerialization.data(withJSONObject: it.manifest)) ?? Data(), encoding: .utf8) ?? "{}",
                                 locations: it.locations)
                        })
        model.vault.packs.append(pack)
        model.vault.save()
        return pack.id
    }

    /// Plaintext of a pack item: local store for own packs, else fetched
    /// and verified from the relay.
    @MainActor static func itemBytes(_ model: AppModel, _ item: Item) async throws -> Data {
        if let chunkCount = item.manifest["chunk_count"] as? Int {
            var whole = Data()
            var complete = true
            for i in 0..<chunkCount {
                if let c = Attachment.getChunk(item.manifest["file_id"] as? String ?? "", i) {
                    whole.append(c)
                } else { complete = false; break }
            }
            if complete { return whole }
        }
        guard let id = model.identity else { throw RelayError.unreachable("No identity.") }
        return try await Attachment.download(id, model.vault.relays.filter { $0.account != nil }, item.ref) { _ in }
    }

    /// Sends a sticker from a pack: an ordinary attachment letter whose
    /// manifest carries `sticker: true`, so old clients show a plain
    /// image. Makes sure the ciphertext sits on the conversation's relay.
    @MainActor static func sendSticker(_ model: AppModel, convId: String, packId: String, itemName: String) async {
        guard let conv = model.vault.conversations[convId],
              let pack = model.vault.packs.first(where: { $0.id == packId }),
              let idx = pack.items.firstIndex(where: { $0.name == itemName }),
              let relay = model.relay, let id = model.identity else { return }
        var item = pack.items[idx]
        if !item.locations.contains(where: { $0.server_id == relay.id }) {
            do {
                let updated = try await Attachment.upload(id, relay, att: item.ref) { _ in }
                item.locations = updated.locations
                if let pi = model.vault.packs.firstIndex(where: { $0.id == packId }),
                   let ii = model.vault.packs[pi].items.firstIndex(where: { $0.name == itemName }) {
                    model.vault.packs[pi].items[ii].locations = updated.locations
                    model.vault.save()
                }
            } catch { /* the send below reports what actually failed */ }
        }
        await model.send(to: convId, "", attachment: item.ref)
    }

    /// Shares a pack with a 1:1 peer as one content-type-11 letter, and
    /// records the share in the conversation.
    @MainActor static func shareTo(_ model: AppModel, convId: String, packId: String) async {
        guard let conv = model.vault.conversations[convId],
              let pack = model.vault.packs.first(where: { $0.id == packId }),
              let relay = model.relay, let id = model.identity,
              let contact = model.vault.contacts[conv.contactId] else { return }
        do { try await upload(model, relay, packId: packId) } catch { /* sharing still tries */ }
        guard let body = try? encodeBody(pack) else { return }
        do {
            let b = try await model.lookup(conv.contactId)
            guard b["account_id"] as? String == contact.accountId else { return }
            let convId2 = try Core.call("conversation_id", ["a": id.account_id, "b": contact.accountId]) as? String ?? ""
            var targets: [[String: String]] = ((b["devices"] as? [[String: Any]]) ?? []).compactMap { d in
                guard let pk = d["prekey_spki"] as? String, !pk.isEmpty,
                      (try? Core.callObject("fingerprint", ["spki": pk])) != nil else { return nil }
                return ["account_id": contact.accountId, "device_id": d["device_id"] as? String ?? "", "prekey_spki": pk, "server_id": relay.id]
            }
            // Siblings get a copy too (includeSiblings on the web).
            for d in try await model.siblingDevices() where (try? Core.callObject("fingerprint", ["spki": d.prekey_spki])) != nil {
                targets.append(["account_id": id.account_id, "device_id": d.device_id, "prekey_spki": d.prekey_spki, "server_id": relay.id])
            }
            var envelopes: [String] = []
            for to in targets {
                let sealed = try Core.callObject("seal_extension", [
                    "identity": JSONValue.of(id),
                    "to": to,
                    "content_type": CT_PACK,
                    "conversation_id": convId2,
                    "body": body,
                    "now": Int(Date().timeIntervalSince1970),
                    "ttl": 7 * 86400,
                ])
                if let e = sealed["envelope"] as? String { envelopes.append(e) }
            }
            _ = try await RelayTransport.control(id, relay.info, relay.url, Op.send, ["envelopes": envelopes])
            var share = Message(id: "local-\(UUID().uuidString)", from: "me", text: "", at: Int(Date().timeIntervalSince1970), state: "sent")
            share.attachment = nil
            if var c = model.vault.conversations[convId] {
                c.messages.append(share)
                c.updatedAt = share.at
                model.vault.conversations[convId] = c
                model.vault.save()
            }
        } catch {
            model.lastSendError = "Pack share failed: \(error.localizedDescription)"
        }
    }
}
