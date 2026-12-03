// Onboarding, in the same visual language as the shell: WhatsApp-style
// surfaces with the trust step front and center.

import SwiftUI

struct OnboardingView: View {
    let model: AppModel
    let theme: Theme
    @State private var host = ""
    @State private var handle = ""
    @State private var fingerprint = ""
    @State private var foundHost = ""
    @State private var useHandle = false
    @State private var busy = false
    @State private var error = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                Circle().fill(theme.accent).frame(width: 40, height: 40)
                    .overlay(Image(systemName: "envelope.fill").foregroundColor(.white))
                Text("Stillpost").font(.largeTitle.weight(.bold)).foregroundColor(theme.text)
            }
            Text("Letters only the recipient can open.")
                .foregroundColor(theme.secondary)

            if fingerprint.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Add a relay").font(.headline).foregroundColor(theme.text)
                    TextField("Relay address", text: $host, prompt: Text("relay.example.org"))
                        .textFieldStyle(.plain)
                        .foregroundColor(theme.text)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(theme.field)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(theme.secondary.opacity(0.25), lineWidth: 1))
                    HStack {
                        Button {
                            Task {
                                busy = true; error = ""
                                do {
                                    let found = try await RelayTransport.fetchDescriptor(RelayTransport.normalizeUrl(host))
                                    fingerprint = found.info.root_fingerprint
                                    foundHost = found.host
                                } catch let err { self.error = errorText(err) }
                                busy = false
                            }
                        } label: {
                            Text(busy ? "Looking up…" : "Look up relay")
                                .foregroundColor(.white)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(theme.accent)
                        .disabled(busy || host.isEmpty)
                        Spacer()
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Is this the right relay?").font(.headline).foregroundColor(theme.text)
                    Text(foundHost).fontDesign(.monospaced).foregroundColor(theme.text)
                    Text("Fingerprint").font(.caption).foregroundColor(theme.secondary)
                    Text(fingerprint.grouped())
                        .fontDesign(.monospaced).font(.caption)
                        .foregroundColor(theme.text)
                        .textSelection(.enabled)
                    Text("Compare this with whoever runs the relay. Once you trust it, Stillpost refuses this address if it ever presents a different identity.")
                        .font(.caption).foregroundColor(theme.secondary)
                    Toggle("Choose a handle", isOn: $useHandle)
                    if useHandle {
                        TextField("Handle", text: $handle, prompt: Text("sam"))
                            .textFieldStyle(.plain)
                            .foregroundColor(theme.text)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(theme.field)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    HStack {
                        Button {
                            Task {
                                busy = true; error = ""
                                do {
                                    try await model.addRelay(host: foundHost)
                                    try await model.createAccount(handle: useHandle ? handle : nil)
                                } catch let err { self.error = errorText(err); busy = false }
                            }
                        } label: {
                            Text(busy ? "Creating…" : "Trust this relay")
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(theme.accent)
                        .foregroundColor(.white)
                        .disabled(busy)
                        Button("Back") { fingerprint = ""; foundHost = "" }.disabled(busy)
                    }
                }
            }
            if !error.isEmpty {
                Text(error).foregroundColor(.red).font(.callout)
            }
        }
        .padding(28)
        .frame(width: 460)
        .background(theme.list)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.18), radius: 18, y: 6)
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorText(_ e: Error) -> String {
        if case let .status(name, _) = (e as? RelayError) ?? .transport(""), name == "USERNAME_UNAVAILABLE" {
            return "Someone on this relay already has that handle. Pick another."
        }
        return e.localizedDescription
    }
}
