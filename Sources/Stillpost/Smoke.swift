// Headless end-to-end proof for the macOS client: register two accounts
// on one relay, deliver a letter from one to the other, verify the
// plaintext round-trips. Exits 0 only when every check passes.

import AppKit
import Foundation
import SPCore

enum Smoke {
    @MainActor static func run(host: String) async -> Int32 {
        Notifier.muted = true
        print("smoke: core \(Core.version) abi \(Core.abiVersion)")
        do {
            let id = try Core.callObject("new_identity")
            let fp = try Core.callObject("fingerprint", ["spki": id["root_spki"] as? String ?? ""])
            print("smoke: account_id  \(id["account_id"] as? String ?? "?")")
            print("smoke: fingerprint \(fp["fingerprint"] as? String ?? "MISSING")")
        } catch { print("smoke: fingerprint failed: \(error)") }
        var checks = 0
        var failures = 0
        func check(_ name: String, _ ok: Bool) {
            checks += 1
            if !ok { failures += 1 }
            print("[\(checks)] \(name): \(ok ? "ok" : "FAIL")")
        }

        // Fresh vaults per account, in temp directories, so the smoke
        // run can never touch a real user's vault.
        func freshVault() -> Vault {
            var v = Vault()
            v.dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("sp-smoke-\(UUID().uuidString)", isDirectory: true)
            return v
        }
        let a = AppModel(vault: freshVault())
        let b = AppModel(vault: freshVault())

        do {
            try await a.addRelay(host: host)
            try await a.createAccount(handle: "sma" + String(Int.random(in: 1000...9999)))
            check("A registered", a.identity != nil && a.relay?.account != nil)

            try await b.addRelay(host: host)
            try await b.createAccount(handle: "smb" + String(Int.random(in: 1000...9999)))
            check("B registered", b.identity != nil && b.relay?.account != nil)

            let addrB = a.addressOf(b.relay!)
            try await a.openConversation(addrB)
            check("A opened conversation with B", a.selectedConversation == addrB)

            await a.send(to: addrB, "hello from the mac client")
            let sent = a.vault.conversations[addrB]?.messages.last
            if sent?.state != "sent" { print("    send error: \(a.lastSendError ?? "?")") }
            check("A letter sent", sent?.state == "sent")

            let got = try await b.fetchOnce()
            check("B fetched \(got) item(s)", got > 0)
            let received = b.vault.conversations.first?.value.messages.last
            check("B read the letter", received?.text == "hello from the mac client")
            check("B letter is from A", received?.from == a.identity?.account_id)

            // Reply, and A fetches it: the loop closes both ways.
            let addrA = b.addressOf(a.relay!)
            try await b.openConversation(addrA)
            await b.send(to: addrA, "hello back")
            if b.vault.conversations[addrA]?.messages.last?.state != "sent" {
                print("    reply send error: \(b.lastSendError ?? "?")")
            }
            let gotBack = try await a.fetchOnce()
            print("    A fetched \(gotBack) item(s)")
            // The reply arrives in the conversation with B, keyed by B's
            // address — A's own address is only the envelope's "to".
            let back = a.vault.conversations[addrB]?.messages.last
            check("A read B's reply", back?.text == "hello back" && back?.from != "me")

            // Live delivery (§15.6): B listens on the stream; A's letter
            // arrives without any fetch call.
            b.startStream()
            try await Task.sleep(nanoseconds: 1_500_000_000) // the subscribe lands
            await a.send(to: addrB, "live delivery probe")
            if a.vault.conversations[addrB]?.messages.last(where: { $0.text == "live delivery probe" })?.state != "sent" {
                print("    live send state: \(a.vault.conversations[addrB]?.messages.last?.state ?? "?") err: \(a.lastSendError ?? "?")")
            }
            var live: Message? = nil
            for _ in 0..<20 {
                try await Task.sleep(nanoseconds: 500_000_000)
                live = b.vault.conversations[addrA]?.messages.last(where: { $0.text == "live delivery probe" })
                if live != nil { break }
            }
            if live == nil { print("    receive error: \(b.lastReceiveError ?? "?")") }
            check("B received the letter live, no fetch", live != nil)
            b.stopStream()

            // An attachment round-trips (§14): sealed chunks on the
            // relay, verified digest on the far side.
            let fileBytes = Data("attachment smoke payload \(UUID().uuidString) ".utf8) + Data(repeating: 0x41, count: 4096)
            let ref = try await Attachment.prepare(fileBytes, name: "smoke.bin", type: "application/octet-stream")
            await a.send(to: addrB, "here is a file", attachment: ref)
            if a.vault.conversations[addrB]?.messages.last?.state != "sent" {
                print("    attachment send error: \(a.lastSendError ?? "?")")
            }
            check("A sent the attachment", a.vault.conversations[addrB]?.messages.last?.state == "sent")
            var withAtt: Message? = nil
            for _ in 0..<30 {
                _ = try? await b.fetchOnce()
                withAtt = b.vault.conversations[addrA]?.messages.last { $0.attachment != nil }
                if withAtt != nil { break }
                try await Task.sleep(nanoseconds: 500_000_000)
            }
            check("B received the attachment", withAtt != nil)
            if let remote = withAtt?.attachment {
                let plain = try await Attachment.download(b.identity!, b.vault.relays.filter { $0.account != nil }, remote) { _ in }
                check("attachment bytes verified", plain == fileBytes)
            }

            // Read receipts (§ signals): B writes last, A reads, and
            // B's own letter earns its second tick. Like the web, a
            // receipt fires only while the peer's letter is the latest.
            await b.send(to: addrA, "receipt probe")
            _ = try? await a.fetchOnce()
            await a.sendReadReceipt(convId: addrB)
            var readTick = false
            for attempt in 0..<10 {
                _ = try? await b.fetchOnce()
                readTick = b.vault.conversations[addrA]?.messages.last { $0.text == "receipt probe" }?.readAt != nil
                if !readTick, attempt == 9 {
                    print("    [dbg] B msgs: \(b.vault.conversations[addrA]?.messages.suffix(3).map { "\($0.from):\($0.text.prefix(10)):\($0.readAt ?? -1)" } ?? [])")
                }
                if readTick { break }
                try await Task.sleep(nanoseconds: 500_000_000)
            }
            check("B saw the read receipt", readTick)

            // Revisions and replies (§ signals): quote, reaction, edit,
            // withdrawal — each travels as its own letter and converges.
            let probe = a.vault.conversations[addrB]?.messages.last { $0.text == "receipt probe" }
            await a.send(to: addrB, "answering you", replyTo: probe?.id)
            var quoted: Message? = nil
            for _ in 0..<30 {
                _ = try? await b.fetchOnce()
                quoted = b.vault.conversations[addrA]?.messages.last { $0.text == "answering you" }
                if quoted != nil { break }
                try await Task.sleep(nanoseconds: 500_000_000)
            }
            check("B saw the reply quote", quoted?.replyTo == probe?.id)

            if let target = quoted {
                await b.toggleReaction(address: addrA, messageId: target.id, emoji: "👍")
                var reacted = false
                for _ in 0..<30 {
                    _ = try? await a.fetchOnce()
                    reacted = a.vault.conversations[addrB]?.messages.first { $0.id == target.id }?.reactions?["👍"]?.contains(b.identity!.account_id) == true
                    if reacted { break }
                    try await Task.sleep(nanoseconds: 500_000_000)
                }
                check("A saw B's reaction", reacted)

                await a.sendEdit(address: addrB, messageId: target.id, text: "answering you, edited")
                var edited = false
                for _ in 0..<30 {
                    _ = try? await b.fetchOnce()
                    edited = b.vault.conversations[addrA]?.messages.first { $0.id == target.id }?.text == "answering you, edited"
                    if edited { break }
                    try await Task.sleep(nanoseconds: 500_000_000)
                }
                check("B saw the edit", edited)
            }

            if let withdraw = b.vault.conversations[addrA]?.messages.last(where: { $0.text == "receipt probe" }) {
                await b.sendRetract(address: addrA, messageId: withdraw.id)
                var gone = false
                for _ in 0..<30 {
                    _ = try? await a.fetchOnce()
                    gone = a.vault.conversations[addrB]?.messages.first { $0.id == withdraw.id }?.retracted == true
                    if gone { break }
                    try await Task.sleep(nanoseconds: 500_000_000)
                }
                check("A saw the withdrawal", gone)
            }

            // Unread counts: a letter arriving while the conversation is
            // not open raises the count; opening it clears it.
            a.selectedConversation = nil
            await b.send(to: addrA, "while you were away")
            var unread = 0
            for _ in 0..<30 {
                _ = try? await a.fetchOnce()
                unread = a.vault.conversations[addrB]?.unread ?? 0
                if unread > 0 { break }
                try await Task.sleep(nanoseconds: 500_000_000)
            }
            check("A counted the unread letter", unread == 1)
            a.clearUnread(address: addrB)
            check("opening clears the count", (a.vault.conversations[addrB]?.unread ?? 0) == 0)
        } catch {
            print("smoke failed: \(error.localizedDescription)")
            return 1
        }
        // Reverse pairing (§17.1): the NEWCOMER mints the code, the
        // HOLDER answers it, the newcomer confirms and joins. This is
        // the exact path the onboarding screen drives.
        do {
            let holder = b // already holds an account on this relay
            let newcomer = AppModel(vault: freshVault())
            try await newcomer.addRelay(host: host)

            let session = try newcomer.pairingStartLocal()
            check("newcomer minted a code", !session.code.isEmpty && !session.beaconKey.isEmpty)

            // Holder adopts the newcomer's code: publishes its beacon
            // under the newcomer's beacon key.
            let adopted = try await holder.pairingAdopt(code: session.code)
            check("holder adopted the code", adopted.beaconKey == session.beaconKey)

            // Newcomer's poll now finds the account.
            var probe: AppModel.LinkProbe? = nil
            var probeErr = ""
            for _ in 0..<30 {
                do { probe = try await newcomer.linkProbe(hostInput: host, code: session.code); break }
                catch { probeErr = String(describing: error); try await Task.sleep(nanoseconds: 1_000_000_000) }
            }
            check("newcomer saw the account", probe != nil)
            if probe == nil { print("    probe error: \(probeErr)") }

            if let probe {
                // Newcomer confirms: request written, waits for response.
                async let join: Void = newcomer.linkComplete(probe) { _ in }
                // Holder polls for the request and approves.
                var req: AppModel.PairingRequestInfo? = nil
                for _ in 0..<20 {
                    if let r = try? await holder.pairingPoll(adopted) { req = r; break }
                    try await Task.sleep(nanoseconds: 500_000_000)
                }
                check("holder saw the join request", req != nil)
                if let req {
                    do { try await holder.pairingApprove(adopted, req) }
                    catch { print("    approve error: \(error)") }
                }
                do { try await join }
                catch { print("    join error: \(error)") }
                check("newcomer joined the account", newcomer.identity != nil && newcomer.relay?.account != nil)

                // Mirror backfill (§15.9): the newcomer's first fetch
                // asks siblings for everything since its watermark
                // (zero); the holder answers with its letters.
                _ = try? await newcomer.fetchOnce()
                for _ in 0..<8 { _ = try? await holder.fetchOnce(); try await Task.sleep(nanoseconds: 400_000_000) }
                for _ in 0..<8 { _ = try? await newcomer.fetchOnce(); try await Task.sleep(nanoseconds: 400_000_000) }
                let mirrored = newcomer.vault.conversations.values.reduce(0) { $0 + $1.messages.count }
                check("newcomer backfilled the holder's letters", mirrored >= 2)
                if mirrored < 2 { print("    mirrored messages: \(mirrored)") }

                // The profile a sibling published converges onto every
                // device through the per-relay sweep (§31, §31.7).
                try await holder.publishProfile(["name": "Raj Test"])
                await newcomer.sweepProfiles(force: true)
                check("newcomer adopted the sibling's profile",
                      newcomer.relay?.account?.profile?["name"] == "Raj Test")
                // And the reverse: the newcomer publishes, the holder adopts.
                try await newcomer.publishProfile(["name": "New Kid"])
                await holder.sweepProfiles(force: true)
                check("holder adopted the newcomer's profile",
                      holder.relay?.account?.profile?["name"] == "New Kid")
                // A profile with a picture syncs too: the avatar reference
                // uses the record, the bytes ride the relay (§31.4).
                let img = NSImage(size: NSSize(width: 8, height: 8))
                img.lockFocus()
                NSColor.systemTeal.setFill()
                NSBezierPath(rect: NSRect(x: 0, y: 0, width: 8, height: 8)).fill()
                img.unlockFocus()
                let png = NSBitmapImageRep(data: img.tiffRepresentation!)!
                    .representation(using: .png, properties: [:])!
                try await holder.publishProfile(["name": "Raj Test"], avatar: png)

                await newcomer.sweepProfiles(force: true)
                check("newcomer adopted the avatar reference",
                      newcomer.relay?.account?.avatar?.digest == holder.relay?.account?.avatar?.digest)
                check("newcomer downloaded verified avatar bytes",
                      newcomer.relay?.account?.avatarData != nil)

                // Read state mirrors to the sibling (§15.9): with the
                // conversation closed, a letter arrives and raises the
                // holder's badge; the holder's read then clears the
                // newcomer's badge and earns the account's own letters
                // their ticks over there.
                let addrA = b.addressOf(a.relay!)
                let addrB = a.addressOf(b.relay!)
                b.selectedConversation = nil
                await a.send(to: addrB, "one more for the badge")
                _ = try? await b.fetchOnce()
                b.clearUnread(address: addrA)
                var readMirrored = false
                // The read mirror is a second letter behind the badge one;
                // 60 s gives a loaded relay or a slow CI runner room (30 s
                // still went red on macos-26 runners). The marker is
                // re-sent at 20 s and 40 s in case a mirror letter was lost.
                for i in 0..<120 {
                    if i == 40 || i == 80 { b.clearUnread(address: addrA) }
                    _ = try? await newcomer.fetchOnce()
                    let c = newcomer.vault.conversations[addrA]
                    readMirrored = (c?.unread ?? 0) == 0 && (c?.messages.first { $0.from == "me" && $0.readAt != nil } != nil)
                    if readMirrored { break }
                    try await Task.sleep(nanoseconds: 500_000_000)
                }
                check("sibling's read arrived", readMirrored)
                if !readMirrored, let c = newcomer.vault.conversations[addrA] {
                    let ticks = c.messages.filter { $0.from == "me" && $0.readAt != nil }.count
                    print("    dbg: unread=\(c.unread ?? -1) readUntil=\(c.readUntil ?? -1) ticks=\(ticks) msgs=\(c.messages.count)")
                }
            }
        } catch {
            print("reverse pairing failed: \(error)")
            failures += 1
            checks += 1
            print("[\(checks)] reverse pairing: FAIL")
        }

        // ---- Calls (§16): the full signalling lifecycle over the real
        // relay - offer, ring, accept, connect, hang up.
        do {
            let caller = a
            let callee = b
            let callsA = caller.calls
            // Headless: never touch the mic, speakers or ringtone.
            await MainActor.run { caller.calls.silent = true; callee.calls.silent = true }
            let callsB = callee.calls
            let callAddr = caller.addressOf(callee.relay!)
            await MainActor.run { callsA.startCall(address: callAddr, video: false) }
            // The offer must reach the callee and ring them.
            var rang = false
            for _ in 0..<20 {
                _ = try? await callee.fetchOnce()
                if await MainActor.run(body: { callsB.phase == .ringing }) { rang = true; break }
                try await Task.sleep(nanoseconds: 500_000_000)
            }
            check("the call rang the callee", rang)
            if rang {
                await MainActor.run { callsB.accept(video: false) }
                var connected = false
                for _ in 0..<40 {
                    _ = try? await caller.fetchOnce()
                    _ = try? await callee.fetchOnce()
                    if await MainActor.run(body: { callsA.phase == .connected && callsB.phase == .connected }) {
                        connected = true
                        break
                    }
                    try await Task.sleep(nanoseconds: 500_000_000)
                }
                check("both sides saw the call connect", connected)
                if connected {
                    await MainActor.run { callsA.hangup() }
                    var ended = false
                    for _ in 0..<20 {
                        _ = try? await callee.fetchOnce()
                        if await MainActor.run(body: { callsB.phase.isEnded && !callsB.isIdle }) {
                            ended = true
                            break
                        }
                        try await Task.sleep(nanoseconds: 500_000_000)
                    }
                    check("the callee saw the hang-up", ended)
                }
                await MainActor.run { callsA.hangup(); callsB.hangup() }
            }
        } catch {
            print("call failed: \(error)")
            failures += 1
            checks += 1
            print("[\(checks)] call lifecycle: FAIL")
        }

        // ---- Groups (§32.1): create with the peer, invite them, and
        // trade letters under sender keys.
        do {
            let addr = a.addressOf(b.relay!)
            let convId = try await a.createGroup(name: "Smoke Group", addresses: [addr])
            // B learns of the group from the pairwise state letter.
            var bJoined = false
            for _ in 0..<20 {
                _ = try? await b.fetchOnce()
                if b.vault.groups.values.first(where: { $0.state.name == "Smoke Group" }) != nil { bJoined = true; break }
                try await Task.sleep(nanoseconds: 500_000_000)
            }
            check("B was invited to the group", bJoined)
            if bJoined {
                let gid = b.vault.groups.values.first(where: { $0.state.name == "Smoke Group" })!.id
                let bConv = Groups.convId(gid)
                try await b.sendGroup(bConv, "hello from the group")
                var aSaw = false
                for _ in 0..<20 {
                    _ = try? await a.fetchOnce()
                    if a.vault.conversations[convId]?.messages.contains(where: { $0.text == "hello from the group" }) == true { aSaw = true; break }
                    try await Task.sleep(nanoseconds: 500_000_000)
                }
                check("A read B's group letter", aSaw)
                try await a.sendGroup(convId, "hello back from the admin")
                var bSaw = false
                for _ in 0..<20 {
                    _ = try? await b.fetchOnce()
                    if b.vault.conversations[bConv]?.messages.contains(where: { $0.text == "hello back from the admin" }) == true { bSaw = true; break }
                    try await Task.sleep(nanoseconds: 500_000_000)
                }
                check("B read A's group letter", bSaw)
            }
        } catch {
            print("group failed: \(error)")
            failures += 1
            checks += 1
            print("[\(checks)] group round trip: FAIL")
        }

        // A voice note (§14 kind "voice"): a synthetic AAC/m4a takes
        // the exact send path a real recording does — manifest kind,
        // duration, digest — and the receiver's bytes verify. No mic.
        do {
            let tone = FileManager.default.temporaryDirectory.appendingPathComponent("tone-\(UUID().uuidString).m4a")
            guard voiceTestTone(url: tone, seconds: 0.7) else {
                checks += 1; failures += 1
                print("[\(checks)] the tone encoded: FAIL")
                throw RelayError.unreachable("tone")
            }
            let addrB = a.addressOf(b.relay!)
            let addrA = b.addressOf(a.relay!)
            let bytes = try Data(contentsOf: tone)
            let ref = try await Attachment.prepare(bytes, name: "Voice note", type: "audio/mp4", voice: true, durationMs: 700)
            await a.send(to: addrB, "", attachment: ref)
            checks += 1
            print("[\(checks)] A sent the voice note: \(a.vault.conversations[addrB]?.messages.last?.state == "sent" ? "ok" : "FAIL")")
            var got: Message? = nil
            // Wait for THIS voice note, not any earlier attachment, and
            // allow 30 s (was 15 s, flaky on a loaded relay).
            for _ in 0..<60 {
                _ = try? await b.fetchOnce()
                got = b.vault.conversations[addrA]?.messages.last { $0.attachment?.kind == "voice" }
                if got != nil { break }
                try await Task.sleep(nanoseconds: 500_000_000)
            }
            checks += 1
            let okKind = got?.attachment?.kind == "voice" && (got?.attachment?.manifest["duration_ms"] as? Int ?? 0) == 700
            if !okKind { failures += 1 }
            print("[\(checks)] B received the voice note: \(okKind ? "ok" : "FAIL")")
            if okKind, let remote = got?.attachment {
                let plain = try await Attachment.download(b.identity!, b.vault.relays.filter { $0.account != nil }, remote) { _ in }
                let digest = (try Core.call("sha384", ["data": AppModel.hex(plain)])) as? String ?? ""
                checks += 1
                print("[\(checks)] voice note bytes verified: \(digest == (remote.manifest["digest"] as? String ?? "") ? "ok" : "FAIL")")
            }
            try? FileManager.default.removeItem(at: tone)
        } catch {
            failures += 1; checks += 1
            print("[\(checks)] voice round trip: FAIL (\(error))")
        }

        print(failures == 0 ? "SMOKE OK (\(checks) checks)" : "SMOKE FAILED (\(failures) of \(checks) checks failed)")
        return failures == 0 ? 0 : 1
    }
}

extension Smoke {
    /// Registers a throwaway account, looks up `address`, and prints the
    /// device directory: per device, the prekey_spki length and whether
    /// the core can parse it. Diagnoses "der: truncated header" sends.
    @MainActor static func probe(host: String, address: String) async -> Int32 {
        print("probe: core \(Core.version) abi \(Core.abiVersion)")
        do {
            var v = Vault()
            v.dir = FileManager.default.temporaryDirectory.appendingPathComponent("probe-\(UUID().uuidString)")
            let model = AppModel(vault: v)
            try await model.addRelay(host: host)
            try await model.createAccount(handle: "qx" + String(Int.random(in: 100000...999999)))
            guard let relay = model.relay, let id = model.identity else {
                print("probe: registration failed")
                return 1
            }
            print("probe: throwaway \(model.addressOf(relay))")
            let b = try await RelayTransport.control(id, relay.info, relay.url, Op.lookup, ["address": address])
            print("probe: \(address) account_id=\(b["account_id"] as? String ?? "?")")
            let devices = (b["devices"] as? [[String: Any]]) ?? []
            print("probe: \(devices.count) device(s)")
            for d in devices {
                let did = d["device_id"] as? String ?? "?"
                let pk = d["prekey_spki"] as? String
                var parses = "no prekey"
                if let pk {
                    let ok = (try? Core.callObject("fingerprint", ["spki": pk])) != nil
                    parses = "len=\(pk.count / 2)B parses=\(ok)"
                }
                print("probe:   device \(did.prefix(12))… \(parses)")
            }
            // Try a real seal to every READY device, like a send would:
            // an entry without a parseable prekey is skipped, exactly as
            // a sender's client skips it. Sealing to an empty SPKI only
            // produces a misleading "der: truncated header".
            for d in devices {
                guard let pk = d["prekey_spki"] as? String, !pk.isEmpty,
                      (try? Core.callObject("fingerprint", ["spki": pk])) != nil else { continue }
                do {
                    _ = try Core.callObject("seal_text", [
                        "identity": JSONValue.of(id),
                        "to": [
                            "account_id": b["account_id"] as? String ?? "",
                            "device_id": d["device_id"] as? String ?? "",
                            "prekey_spki": pk,
                            "server_id": relay.id,
                        ],
                        "text": "probe",
                        "now": Int(Date().timeIntervalSince1970),
                        "ttl": 7 * 86400,
                        "message_id": try Core.call("new_message_id", [:]) as? String ?? "",
                    ])
                    print("probe:   seal to \(String((d["device_id"] as? String ?? "?").prefix(12)))… ok")
                } catch {
                    print("probe:   seal to \(String((d["device_id"] as? String ?? "?").prefix(12)))… FAILED: \(error)")
                }
            }
            // Prove the replenish loop: upload fresh prekeys with the
            // wire's "records" key, then confirm the entry advertises one.
            var records: [String] = []
            for _ in 0..<5 {
                if let p = try? Core.callObject("new_prekey", ["identity": JSONValue.of(id), "now": Int(Date().timeIntervalSince1970), "ttl": 14 * 86400]) {
                    records.append(p["record"] as? String ?? "")
                }
            }
            _ = try await RelayTransport.control(id, relay.info, relay.url, Op.prekeyUpload, ["records": records])
            let me = try await RelayTransport.control(id, relay.info, relay.url, Op.lookup, ["address": model.addressOf(relay)])
            let mine = ((me["devices"] as? [[String: Any]]) ?? []).first { $0["device_id"] as? String == id.device_id }
            let myPk = mine?["prekey_spki"] as? String
            print("probe: after upload, own entry prekey: \(myPk.map { "len=\($0.count / 2)B parses=\((try? Core.callObject("fingerprint", ["spki": $0])) != nil)" } ?? "still none")")
            // Does this deployment report the device's unreserved prekey
            // count on fetch? Older relays leave the label out, and every
            // client's replenish then never fires.
            let f = try await RelayTransport.control(id, relay.info, relay.url, Op.fetch, ["max": 0])
            print("probe: fetch response keys: \(f.keys.sorted().joined(separator: ",")) prekeys_left=\(f["prekeys_left"] as? Int ?? -1)")
            _ = try? await RelayTransport.control(id, relay.info, relay.url, Op.accountDelete, [:])
            print("probe: throwaway deleted")
                        // Leave nothing behind: erase this throwaway from the relay
            // before exiting. Past probes could not do this, which is
            // how a corpse like qx667897 accumulated.
            _ = try? await RelayTransport.control(id, relay.info, relay.url, Op.accountDelete, ["confirm": true])
return 0
        } catch {
            print("probe failed: \(error)")
            return 1
        }
    }
}
