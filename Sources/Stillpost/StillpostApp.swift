// Stillpost for macOS — milestone 1: the app builds, links the protocol
// core over its C ABI, and proves the boundary by generating an account
// root and displaying its fingerprint. Onboarding, messaging, and calls
// follow; the web client remains the reference until parity.

import SwiftUI
import SPCore

struct StillpostApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .frame(minWidth: 420, minHeight: 320)
        }
        .windowStyle(.automatic)
    }
}

struct ContentView: View {
    @State private var accountId: String?
    @State private var fingerprint: String?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "envelope.badge.shield.half.filled")
                    .font(.title2)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Stillpost").font(.title2.weight(.semibold))
                    Text("core \(Core.version) · ABI \(Core.abiVersion)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }

            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .font(.callout)
            } else if let accountId {
                VStack(alignment: .leading, spacing: 8) {
                    Text("This device holds a fresh account root.")
                        .font(.callout)
                    LabeledContent("Account ID") {
                        Text(accountId)
                            .fontDesign(.monospaced)
                            .font(.caption)
                            .textSelection(.enabled)
                    }
                    if let fingerprint {
                        LabeledContent("Root fingerprint") {
                            Text(fingerprint)
                                .fontDesign(.monospaced)
                                .font(.caption)
                                .textSelection(.enabled)
                        }
                    }
                    Text("Onboarding to a relay arrives next; the web client is the reference implementation until then.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                ProgressView("Generating this device's keys…")
            }
            Spacer()
        }
        .padding(24)
        .task { bootstrap() }
    }

    /// Milestone 1 proof: the core generates a full identity over the
    /// FFI, and the fingerprint shown is the one the specification says
    /// contacts compare. The seeds stay in memory here only; persistence
    /// to the Keychain is the next milestone's first commit.
    private func bootstrap() {
        do {
            let id = try Core.callObject("new_identity")
            accountId = id["account_id"] as? String
            if let root = id["root_spki"] as? String {
                let fp = try Core.callObject("fingerprint", ["spki": root])
                fingerprint = fp["fingerprint"] as? String
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}
