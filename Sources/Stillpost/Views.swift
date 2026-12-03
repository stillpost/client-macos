// The SwiftUI surface. Deliberately native AppKit-flavored SwiftUI —
// no webview, no custom chrome — with the product's own copy. The
// conversation list and the chat are plain lists; polish comes after
// the wire works.

import SwiftUI
import SPCore

struct RootView: View {
    let model: AppModel
    var body: some View {
        if model.relay?.account != nil {
            MainView(model: model)
        } else {
            OnboardingView(model: model)
        }
    }
}

struct OnboardingView: View {
    let model: AppModel
    @State private var host = ""
    @State private var handle = ""
    @State private var fingerprint = ""
    @State private var foundHost = ""
    @State private var useHandle = false
    @State private var busy = false
    @State private var error = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Stillpost").font(.largeTitle.weight(.semibold))
            Text("Letters only the recipient can open.")
                .foregroundStyle(.secondary)

            if fingerprint.isEmpty {
                Form {
                    TextField("Relay address", text: $host, prompt: Text("relay.example.org"))
                        .textFieldStyle(.roundedBorder)
                    Button(busy ? "Looking up…" : "Look up relay") {
                        Task {
                            busy = true; error = ""
                            do {
                                let found = try await RelayTransport.fetchDescriptor(RelayTransport.normalizeUrl(host))
                                fingerprint = found.info.root_fingerprint
                                foundHost = found.host
                            } catch let err { self.error = errorText(err) }
                            busy = false
                        }
                    }
                    .disabled(busy || host.isEmpty)
                    .buttonStyle(.borderedProminent)
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Is this the right relay?").font(.headline)
                    Text(foundHost).fontDesign(.monospaced)
                    Text("Fingerprint").font(.caption).foregroundStyle(.secondary)
                    Text(fingerprint.grouped()).fontDesign(.monospaced).textSelection(.enabled)
                    Text("Compare this with whoever runs the relay. Once you trust it, Stillpost refuses this address if it ever presents a different identity.")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("Trust this relay") {
                            Task {
                                busy = true; error = ""
                                do {
                                    try await model.addRelay(host: foundHost)
                                    try await model.createAccount(handle: useHandle ? handle : nil)
                                } catch let err { self.error = errorText(err); busy = false }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy)
                        Button("Back") { fingerprint = ""; foundHost = "" }.disabled(busy)
                    }
                    Toggle("Choose a handle", isOn: $useHandle)
                    if useHandle {
                        TextField("Handle", text: $handle, prompt: Text("sam"))
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 240)
                    }
                }
            }
            if !error.isEmpty {
                Text(error).foregroundStyle(.red).font(.callout)
            }
            Spacer()
        }
        .padding(32)
        .frame(width: 520)
    }

    private func errorText(_ e: Error) -> String {
        if case let .status(name, _) = (e as? RelayError) ?? .transport(""), name == "USERNAME_UNAVAILABLE" {
            return "Someone on this relay already has that handle. Pick another."
        }
        return e.localizedDescription
    }
}

struct MainView: View {
    @Bindable var model: AppModel

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { model.selectedConversation }, set: { model.selectedConversation = $0 })) {
                ForEach(sortedConversations) { conv in
                    NavigationLink(value: conv.id) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.vault.contacts[conv.contactId]?.username ?? conv.contactId).font(.body.weight(.medium))
                            Text(conv.messages.last?.text ?? " ")
                                .font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .tag(conv.id)
                }
            }
            .navigationTitle(model.addressOf(model.relay!))
            .safeAreaInset(edge: .bottom) { NewChatBar(model: model) }
        } detail: {
            if let sel = model.selectedConversation, let conv = model.vault.conversations[sel] {
                ChatView(model: model, conv: conv)
            } else {
                Text("Pick a conversation, or start one by address.")
                    .foregroundStyle(.secondary)
            }
        }
        .task { await liveLoop() }
    }

    private var sortedConversations: [Conversation] {
        model.vault.conversations.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Backlog fetch on launch; the live stream arrives with the
    /// networking milestone's WebSocket work.
    private func liveLoop() async {
        _ = try? await model.fetchOnce()
    }
}

struct NewChatBar: View {
    let model: AppModel
    @State private var address = ""
    @State private var error = ""

    var body: some View {
        HStack {
            TextField("sam@relay.example.org", text: $address)
                .textFieldStyle(.roundedBorder)
            Button("Chat") {
                Task {
                    error = ""
                    do { try await model.openConversation(address.lowercased()) }
                    catch let err { self.error = err.localizedDescription }
                }
            }
            .disabled(!address.contains("@"))
        }
        .padding(8)
        .overlay(alignment: .top) {
            if !error.isEmpty { Text(error).font(.caption).foregroundStyle(.red) }
        }
    }
}

struct ChatView: View {
    let model: AppModel
    let conv: Conversation
    @State private var draft = ""

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(conv.messages) { m in
                        HStack {
                            if m.from == "me" { Spacer(minLength: 60) }
                            VStack(alignment: m.from == "me" ? .trailing : .leading, spacing: 2) {
                                Text(m.text)
                                    .padding(8)
                                    .background(m.from == "me" ? Color.accentColor.opacity(0.2) : Color(nsColor: .controlBackgroundColor))
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                                Text(status(m))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            if m.from != "me" { Spacer(minLength: 60) }
                        }
                    }
                }
                .padding(12)
            }
            HStack {
                TextField("Write a letter", text: $draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(send)
                Button("Send", action: send).disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                    .buttonStyle(.borderedProminent)
            }
            .padding(10)
        }
        .navigationTitle(model.vault.contacts[conv.contactId]?.username ?? conv.contactId)
    }

    private func send() {
        let text = draft
        draft = ""
        Task { await model.send(to: conv.id, text) }
    }

    private func status(_ m: Message) -> String {
        switch m.state {
        case "sending": return "Sending…"
        case "failed": return "Not sent — retry comes with the network milestone"
        default: return ""
        }
    }
}

extension String {
    /// Fingerprint layout: groups of four, six per row.
    func grouped() -> String {
        var out: [String] = []
        var i = startIndex
        while i < endIndex {
            let j = index(i, offsetBy: 4, limitedBy: endIndex) ?? endIndex
            out.append(String(self[i..<j]))
            i = j
        }
        var lines: [String] = []
        for k in stride(from: 0, to: out.count, by: 6) {
            lines.append(out[k..<min(k + 6, out.count)].joined(separator: " "))
        }
        return lines.joined(separator: "\n")
    }
}
