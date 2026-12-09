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
    @State private var foundCapabilities: [Int]?

    @State private var foundLabel = ""

    private func doLookup() async {
        busy = true; error = ""
        do {
            // SPT/1.1 §13: DNS discovery may redirect an identity host to
            // an endpoint, or name the address domain behind an endpoint
            // URL. Every claimed fact is re-verified below.
            let d = try await Discovery.discover(host)
            let found = try await RelayTransport.fetchDescriptor(d.url)
            if let root = d.root, found.info.server_id != root {
                throw RelayError.transport("The relay at \(d.host) is not the one the address names. Don't continue unless the relay operator confirms a key change.")
            }
            // The base_url check applies only when a record drove the
            // decision: the plain 1.0 fallback keeps the descriptor's own
            // host (dev relays connect by 127.0.0.1 with a localhost
            // base_url and that is fine).
            if d.root != nil, found.host != d.host {
                throw RelayError.transport("The relay's identity document claims a different address domain than its discovery record.")
            }
            fingerprint = found.info.root_fingerprint
            foundHost = d.host
            foundCapabilities = found.info.capabilities
            foundLabel = d.label ?? ""
        } catch let err { self.error = errorText(err) }
        busy = false
    }
    @State private var useHandle = false
    @State private var busy = false
    @State private var stepText = ""
    @State private var error = ""
    @State private var linking = false
    @State private var pairCode = ""
    @State private var showing = false
    @State private var shown: AppModel.PairingSession?
    @State private var waitingStep = ""
    @State private var confirmAccount: String?

    var body: some View {
        // The onboarding column is taller than a small window (trust step,
        // recovery phrase, pairing, QR). Without a scroll view SwiftUI
        // squeezed the column, cut the bottom off and truncated captions
        // with "…", so the whole card scrolls instead.
        ScrollView {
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
                            Task { await doLookup() }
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
                    Divider().background(theme.secondary.opacity(0.3))
                    Text("Or start on a public relay").font(.caption).foregroundColor(theme.secondary)
                    ForEach(PublicRelays.list, id: \.host) { r in
                        Button {
                            host = r.host
                            Task { await doLookup() }
                        } label: {
                            HStack(spacing: 8) {
                                Text(r.name).font(.callout.weight(.medium)).foregroundColor(theme.text)
                                Text(r.host).fontDesign(.monospaced).font(.caption).foregroundColor(theme.secondary)
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption2).foregroundColor(theme.secondary)
                            }
                            .padding(.horizontal, 12).padding(.vertical, 9)
                            .background(theme.field)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(theme.secondary.opacity(0.25), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .disabled(busy)
                    }
                    Text("These are run by others. Whichever you pick, its fingerprint is shown before you trust it.")
                        .font(.caption).foregroundColor(theme.secondary)
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Is this the right relay?").font(.headline).foregroundColor(theme.text)
                    Text(foundHost).fontDesign(.monospaced).foregroundColor(theme.text)
                    if !foundLabel.isEmpty {
                        // §13: the relay's self-chosen display label from its
                        // reverse discovery record — shown only now that the
                        // descriptor matched the root the record named.
                        Text(foundLabel).font(.caption).foregroundColor(theme.secondary)
                    }
                    Text("Fingerprint").font(.caption).foregroundColor(theme.secondary)
                    Text(fingerprint.grouped())
                        .fontDesign(.monospaced).font(.caption)
                        .foregroundColor(theme.text)
                        .textSelection(.enabled)
                    ProtocolBadges(capabilities: foundCapabilities, theme: theme)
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
                                fingerprint = ""; foundHost = ""; foundCapabilities = nil; error = ""
                            }
                        }
                        Divider().background(theme.secondary.opacity(0.3))
                        // SPT/1.1 §8.7: fresh-install recovery. The phrase
                        // plus this relay brings the account back, contacts
                        // included when the relay offers the sync slot.
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Lost every device?").font(.headline).foregroundColor(theme.text)
                            Text("Enter the 24-word recovery phrase you saved when the account was created. Your keys are rebuilt from it on this Mac; nothing is sent until you continue.")
                                .font(.caption).foregroundColor(theme.secondary)
                            PhraseBoxes(words: $recoverWords, focusedWord: $focusedWord, theme: theme)
                            if !recoverNote.isEmpty {
                                Text(recoverNote).font(.caption).foregroundColor(theme.secondary)
                            }
                            HStack {
                                Button {
                                    Task { await recover() }
                                } label: {
                                    HStack(spacing: 8) {
                                        if recovering { ProgressView().controlSize(.small).tint(.white) }
                                        Text(recovering ? "Recovering…" : "Recover")
                                    }
                                    .foregroundColor(.white)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(theme.accent)
                                .foregroundColor(.white)
                                .disabled(busy || recovering || recoverWords.contains(where: { $0.isEmpty }))
                            }
                        }
                        Divider().background(theme.secondary.opacity(0.3))
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Already have an account?").font(.headline).foregroundColor(theme.text)
                            Text("Open Stillpost on a device that holds it, go to Settings → Devices → Add a device, and type the code it shows. A Mac shows its own QR once it holds an account — phones do the scanning.")
                                .font(.caption).foregroundColor(theme.secondary)
                            if !showing && confirmAccount == nil {
                                HStack {
                                    TextField("Pairing code", text: $pairCode, prompt: Text("XXXX-XXXX-XXXX"))
                                        .textFieldStyle(.plain)
                                        .foregroundColor(theme.text)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 8)
                                        .background(theme.field)
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                    Button(linking ? "Linking…" : "Link") {
                                        Task { await linkTyped() }
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(theme.accent)
                                    .foregroundColor(.white)
                                    .disabled(busy || pairCode.isEmpty)
                                }
                                // A laptop shows its own code; the device
                                // holding the account scans or types it.
                                Button("Show a code instead…") {
                                    Task {
                                        error = ""
                                        do {
                                            shown = try model.pairingStartLocal()
                                            showing = true
                                            await pollShown()
                                        } catch let err { self.error = errorText(err) }
                                    }
                                }
                                .buttonStyle(.bordered)
                                .disabled(busy)
                            } else if let s = shown, confirmAccount == nil {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("Show this to your other device").font(.headline).foregroundColor(theme.text)
                                    Text("On the device holding the account, choose Add a device, then Scan the new device's code — or type this code there.")
                                        .font(.caption).foregroundColor(theme.secondary)
                                    HStack(alignment: .top, spacing: 16) {
                                        ShareCodeView(text: "stillpost://pair?host=\(foundHost)&code=\(s.code)")
                                        // The code is the point of this step:
                                        // it must not be cut to "…".
                                        Text(s.code)
                                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                            .foregroundColor(theme.accent)
                                            .textSelection(.enabled)
                                            .lineLimit(nil)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .layoutPriority(1)
                                            .padding(10)
                                            .background(theme.field)
                                            .clipShape(RoundedRectangle(cornerRadius: 8))
                                    }
                                    HStack(spacing: 6) {
                                        ProgressView().controlSize(.small)
                                        Text(waitingStep.isEmpty ? "Waiting for \(foundHost)…" : waitingStep)
                                            .font(.callout).foregroundColor(theme.secondary)
                                    }
                                    Button("Cancel") {
                                        showing = false
                                        shown = nil
                                    }
                                    .buttonStyle(.bordered)
                                }
                            } else if let account = confirmAccount {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("Join this account?").font(.headline).foregroundColor(theme.text)
                                    Text(account).font(.system(size: 13, design: .monospaced)).foregroundColor(theme.text)
                                    Text("The account keys arrive sealed to this device; the relay can't read them.")
                                        .font(.caption).foregroundColor(theme.secondary)
                                    HStack {
                                        Button(linking ? "Joining…" : "Join") {
                                            Task {
                                                linking = true; error = ""
                                                do {
                                                    guard let p = pendingProbe else { throw RelayError.unreachable("The pairing session expired. Start again.") }
                                                    try await model.linkComplete(p) { stepText = $0 }
                                                    stepText = ""
                                                } catch let err { self.error = errorText(err) }
                                                linking = false
                                            }
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .tint(theme.accent)
                                        .foregroundColor(.white)
                                        .disabled(linking)
                                        Button("Cancel") { confirmAccount = nil; shown = nil; showing = false }
                                            .disabled(linking)
                                    }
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
        .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: model.pendingPair) { _, intent in
            if intent != nil { Task { await acceptIntent() } }
        }
    }

    @State private var pendingProbe: AppModel.LinkProbe?
    @State private var recoverWords: [String] = Array(repeating: "", count: 24)
    @FocusState private var focusedWord: Int?
    @State private var recovering = false
    @State private var recoverNote = ""

    /// SPT/1.1 §8.7: trust the relay, then recover the account from the
    /// phrase. The relay is added only after the fingerprint step, so the
    /// trust ceremony is unchanged.
    private func recover() async {
        recovering = true
        error = ""
        recoverNote = ""
        do {
            try await model.addRelay(host: foundHost)
            let res = try await model.recoverAccount(phrase: recoverWords.joined(separator: " "))
            recoverNote = res.restored
                ? "Recovered @\(res.username) with your contacts and settings."
                : "Recovered @\(res.username). This account's sync slot held nothing, so contacts start empty — import a backup file from Settings."
        } catch let err {
            error = errorText(err)
            model.forgetUnclaimedRelay(host: foundHost)
        }
        recovering = false
    }

    private func linkTyped() async {
        busy = true; error = ""; linking = true
        do {
            let probe = try await model.linkProbe(hostInput: foundHost, code: pairCode)
            pendingProbe = probe
            let u = probe.account["username"] as? String ?? ""
            confirmAccount = "\(u)@\(probe.host)"
        } catch let err { self.error = errorText(err) }
        busy = false; linking = false
    }

    /// Polls the shown code's beacon until the holder answers, then
    /// lands on the confirm step (same shape as the web's flow).
    private func pollShown() async {
        guard let s = shown else { return }
        waitingStep = ""
        for _ in 0..<240 {
            if !showing { return }
            do {
                let probe = try await model.linkProbe(hostInput: foundHost, code: s.code)
                await MainActor.run {
                    pendingProbe = probe
                    let u = probe.account["username"] as? String ?? ""
                    confirmAccount = "\(u)@\(probe.host)"
                    showing = false
                }
                return
            } catch {
                await MainActor.run { waitingStep = "Waiting for \(foundHost)…" }
            }
            try? await Task.sleep(nanoseconds: 2_500_000_000)
        }
        await MainActor.run {
            if showing { error = "No device answered in ten minutes. Cancel and start again." ; showing = false }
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
            let d = try await Discovery.discover(host)
            let found = try await RelayTransport.fetchDescriptor(d.url)
            fingerprint = found.info.root_fingerprint
            foundHost = d.host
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

/// The recovery phrase, one word per box (§4.1): 24 monospace fields in a
/// 6×4 grid. Space or a submitted word advances to the next box; pasting
/// a whole phrase into any box distributes it across the boxes from
/// there. Parsing matches the core: case-insensitive, whitespace split.
struct PhraseBoxes: View {
    @Binding var words: [String]
    @FocusState.Binding var focusedWord: Int?
    let theme: Theme

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 6), spacing: 6) {
            ForEach(0..<24, id: \.self) { i in
                TextField(
                    "",
                    text: wordBinding(i),
                    prompt: Text("\(i + 1)").font(.system(size: 9, design: .monospaced)).foregroundColor(theme.secondary)
                )
                .textFieldStyle(.plain)
                .multilineTextAlignment(.center)
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(theme.text)
                .padding(.vertical, 7)
                .background(theme.field)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8).stroke(
                        words[i].isEmpty ? theme.secondary.opacity(0.25) : Color.green.opacity(0.5),
                        lineWidth: 1
                    )
                )
                .focused($focusedWord, equals: i)
                .onSubmit { focusedWord = min(i + 1, 23) }
                .autocorrectionDisabled()
            }
        }
    }

    private func wordBinding(_ i: Int) -> Binding<String> {
        Binding(
            get: { i < words.count ? words[i] : "" },
            set: { newValue in
                let parts = newValue.lowercased()
                    .components(separatedBy: CharacterSet.whitespacesAndNewlines)
                    .filter { !$0.isEmpty }
                let endsWithSpace = newValue.hasSuffix(" ") || newValue.hasSuffix("\t")
                guard parts.count > 1 || (parts.count == 1 && endsWithSpace) else {
                    if i < words.count { words[i] = newValue.lowercased() }
                    return
                }
                var idx = i
                for p in parts where idx < 24 {
                    words[idx] = p
                    idx += 1
                }
                focusedWord = min(idx, 23)
            }
        )
    }
}
