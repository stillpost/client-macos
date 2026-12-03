// Headless end-to-end proof for the macOS client: register two accounts
// on one relay, deliver a letter from one to the other, verify the
// plaintext round-trips. Exits 0 only when every check passes.

import Foundation
import SPCore

enum Smoke {
    static func run(host: String) async -> Int32 {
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
        } catch {
            print("smoke failed: \(error.localizedDescription)")
            return 1
        }
        print(failures == 0 ? "SMOKE OK (\(checks) checks)" : "SMOKE FAILED (\(failures) of \(checks) checks failed)")
        return failures == 0 ? 0 : 1
    }
}
