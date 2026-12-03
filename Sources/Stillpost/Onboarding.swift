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
    @State private var stepText = ""
    @State private var error = ""
    @State private var linking = false
    @State private var pairCode = ""
    @State private var scanning = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                BrandMark(size: 44)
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
                            HStack(spacing: 8) {
                                if busy { ProgressView().controlSize(.small) }
                                Text(busy ? "Looking up…" : "Look up relay")
                            }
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
                    if !linking {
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
                                    busy = true; error = ""; stepText = "Generating keys and registering…"
                                    do {
                                        try await model.addRelay(host: foundHost)
                                        try await model.createAccount(handle: useHandle ? handle : nil)
                                        stepText = ""
                                    } catch let err {
                                        self.error = errorText(err)
                                        model.forgetUnclaimedRelay(host: foundHost)
                                    }
                                    busy = false
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    if busy { ProgressView().controlSize(.small).tint(.white) }
                                    Text(busy ? "Creating…" : "Trust this relay")
                                }
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(theme.accent)
                            .foregroundColor(.white)
                            .disabled(busy)
                            // Back stays enabled while creating: it cancels.
                            Button("Back") {
                                if busy { busy = false; stepText = "" }
                                fingerprint = ""; foundHost = ""; error = ""
                            }
                        }
                        Divider().background(theme.secondary.opacity(0.3))
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Already have an account?").font(.headline).foregroundColor(theme.text)
                            Text("Open Stillpost on a device that holds it, go to Settings → Devices → Add a device, and enter the code here.")
                                .font(.caption).foregroundColor(theme.secondary)
                            HStack {
                                TextField("Pairing code", text: $pairCode, prompt: Text("XXXX-XXXX-XXXX"))
                                    .textFieldStyle(.plain)
                                    .foregroundColor(theme.text)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .background(theme.field)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                Button(linking ? "Linking…" : "Link") {
                                    Task {
                                        busy = true; error = ""; linking = true
                                        do {
                                            let probe = try await model.linkProbe(hostInput: foundHost, code: pairCode)
                                            try await model.linkComplete(probe) { stepText = $0 }
                                            stepText = ""
                                        } catch let err { self.error = errorText(err) }
                                        busy = false; linking = false
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(theme.accent)
                                .foregroundColor(.white)
                                .disabled(busy || pairCode.isEmpty)
                                Button {
                                    scanning = true
                                } label: {
                                    Image(systemName: "qrcode.viewfinder")
                                        .accessibilityLabel(Text("Scan a pairing code"))
                                }
                                .buttonStyle(.bordered)
                                .disabled(busy)
                                .accessibilityIdentifier("scan-code")
                            }
                        }
                        .sheet(isPresented: $scanning) {
                            ScanCodeSheet { payload in
                                if let parsed = parsePairPayload(payload) {
                                    host = parsed.host
                                    pairCode = parsed.code
                                    Task {
                                        busy = true; error = ""; linking = true
                                        do {
                                            let probe = try await model.linkProbe(hostInput: parsed.host, code: parsed.code)
                                            try await model.linkComplete(probe) { stepText = $0 }
                                            stepText = ""
                                        } catch let err { self.error = errorText(err) }
                                        busy = false; linking = false
                                    }
                                } else {
                                    error = "That QR isn't a Stillpost pairing code."
                                }
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(stepText.isEmpty ? "Linking…" : stepText)
                                .font(.callout).foregroundColor(theme.secondary)
                        }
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
        .onChange(of: model.pendingPair) { _, intent in
            if intent != nil { Task { await acceptIntent() } }
        }
    }

    /// A stillpost://pair link opened the app: run the lookup, then the
    /// link, without further taps.
    private func acceptIntent() async {
        guard let intent = model.pendingPair else { return }
        host = intent.host
        pairCode = intent.code
        busy = true; error = ""
        do {
            let found = try await RelayTransport.fetchDescriptor(RelayTransport.normalizeUrl(host))
            fingerprint = found.info.root_fingerprint
            foundHost = found.host
            busy = false
            linking = true
            let probe = try await model.linkProbe(hostInput: foundHost, code: pairCode)
            try await model.linkComplete(probe) { stepText = $0 }
            stepText = ""
        } catch let err { self.error = errorText(err) }
        busy = false; linking = false
        model.pendingPair = nil
    }

    private func errorText(_ e: Error) -> String {
        if case let .status(name, _) = (e as? RelayError) ?? .transport(""), name == "USERNAME_UNAVAILABLE" {
            return "Someone on this relay already has that handle. Pick another."
        }
        return e.localizedDescription
    }
}
