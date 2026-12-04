// Stillpost for macOS. `--smoke` runs a headless end-to-end round trip
// against a relay (register two accounts, send, receive) and prints the
// verdict — the test harness drives this. Otherwise the SwiftUI app runs.

import AppKit
import SwiftUI
import SPCore

@main
struct AppMain {
    static func main() async {
        if CommandLine.arguments.contains("--smoke") {
            let host = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "127.0.0.1:8443"
            let code = await Smoke.run(host: host)
            exit(code)
        }
        if CommandLine.arguments.contains("--probe"), CommandLine.arguments.count > 3 {
            // Diagnostic: register a throwaway on the relay, look up the
            // given address, dump every device's key material shape, then
            // delete the throwaway. Never touches a real vault.
            let code = await Smoke.probe(host: CommandLine.arguments[2], address: CommandLine.arguments[3])
            exit(code)
        }
        NSApplication.shared.setActivationPolicy(.regular)
        StillpostApp.main()
    }
}
