// The conversation pane, WhatsApp-style: header with presence line,
// dated bubbles with tails, the encryption notice, and a rounded
// composer with the round green send button.

import SwiftUI

struct MainView: View {
    @Environment(\.colorScheme) private var scheme
    let model: AppModel
    let theme: Theme
    @State private var tab = 0

    var body: some View {
        HStack(spacing: 0) {
            NavRail(model: model, theme: theme, tab: $tab)
            ChatListPane(model: model, theme: theme, selected: Binding(
                get: { model.selectedConversation },
                set: { model.selectedConversation = $0 }))
            if tab == 2 {
                SettingsPane(model: model, theme: theme)
            } else if let sel = model.selectedConversation, let conv = model.vault.conversations[sel] {
                ChatView(model: model, conv: conv, theme: theme)
            } else {
                ZStack {
                    theme.chatBg
                    VStack(spacing: 8) {
                        Image(systemName: "lock.shield").font(.system(size: 44)).foregroundColor(theme.secondary.opacity(0.5))
                        Text("Stillpost for macOS").font(.title3.weight(.medium)).foregroundColor(theme.secondary)
                        Text("Pick a chat, or start one by address.").font(.callout).foregroundColor(theme.secondary.opacity(0.7))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { await liveLoop() }
    }

    private func liveLoop() async {
        _ = try? await model.fetchOnce()
        model.startStream()
    }
}

struct ChatView: View {
    let model: AppModel
    let conv: Conversation
    let theme: Theme
    @State private var draft = ""

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 3) {
                        EncryptionNotice(theme: theme)
                        ForEach(Array(groupedByDay), id: \.key) { day, messages in
                            DayChip(day: day, theme: theme)
                            ForEach(messages) { m in
                                Bubble(m: m, theme: theme).id(m.id)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
                .onChange(of: conv.messages.count) {
                    if let last = conv.messages.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
                .onAppear {
                    if let last = conv.messages.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
            composer
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            AvatarBadge(name: model.vault.contacts[conv.contactId]?.username ?? conv.contactId, theme: theme)
            VStack(alignment: .leading, spacing: 0) {
                Text(model.vault.contacts[conv.contactId]?.username ?? conv.contactId)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(theme.text)
                Text("end-to-end encrypted")
                    .font(.system(size: 11))
                    .foregroundColor(theme.secondary)
            }
            Spacer()
            Image(systemName: "lock.fill").font(.system(size: 12)).foregroundColor(theme.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(theme.header)
    }

    private var groupedByDay: [(key: String, messages: [Message])] {
        let df = DateFormatter()
        df.dateStyle = .medium
        var out: [(key: String, messages: [Message])] = []
        for m in conv.messages {
            let key = df.string(from: Date(timeIntervalSince1970: TimeInterval(m.at)))
            if out.last?.key == key { out[out.count - 1].messages.append(m) } else { out.append((key: key, messages: [m])) }
        }
        return out
    }

    private var composer: some View {
        HStack(spacing: 10) {
            TextField("Type a message", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .foregroundColor(theme.text)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(theme.field)
                .clipShape(RoundedRectangle(cornerRadius: 18))
                .onSubmit(send)
            Button(action: send) {
                Image(systemName: "paperplane.fill")
                    .font(.system(size: 14))
                    .foregroundColor(.white)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(theme.accent))
            }
            .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
            .buttonStyle(.plain)
            .accessibilityLabel("Send")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(theme.chatBg)
    }

    private func send() {
        let text = draft
        draft = ""
        Task { await model.send(to: conv.id, text) }
    }
}

struct EncryptionNotice: View {
    let theme: Theme
    var body: some View {
        Text("🔒 Letters are end-to-end encrypted. Only you and this contact can read them.")
            .font(.system(size: 11))
            .foregroundColor(theme.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(theme.secondary.opacity(0.1))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .padding(.bottom, 8)
    }
}

struct DayChip: View {
    let day: String
    let theme: Theme
    var body: some View {
        Text(day)
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(theme.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(theme.secondary.opacity(0.12))
            .clipShape(Capsule())
            .padding(.vertical, 6)
    }
}

struct Bubble: View {
    let m: Message
    let theme: Theme
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack {
            if m.from == "me" { Spacer(minLength: 70) }
            VStack(alignment: m.from == "me" ? .trailing : .leading, spacing: 2) {
                Text(m.text)
                    .font(.system(size: 13.5))
                    .foregroundColor(m.from == "me" ? theme.ownText : theme.text)
                    .textSelection(.enabled)
                HStack(spacing: 3) {
                    Text(Self.clock(m.at))
                        .font(.system(size: 9.5))
                        .foregroundColor(m.from == "me" ? theme.ownText.opacity(0.6) : theme.secondary)
                    if m.from == "me" {
                        Image(systemName: m.state == "sent" ? "checkmark" : "clock")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundColor(m.state == "sent" ? theme.secondary : theme.ownText.opacity(0.6))
                    }
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(bubbleFill)
            .clipShape(BubbleShape(mine: m.from == "me"))
            if m.from != "me" { Spacer(minLength: 70) }
        }
    }

    private var bubbleFill: Color {
        m.from == "me" ? theme.own : theme.incoming
    }

    static func clock(_ at: Int) -> String {
        let df = DateFormatter()
        df.dateFormat = "HH:mm"
        return df.string(from: Date(timeIntervalSince1970: TimeInterval(at)))
    }
}

/// The WhatsApp bubble silhouette: three rounded corners and a small
/// tail corner on the sender's side.
struct BubbleShape: Shape {
    let mine: Bool
    func path(in r: CGRect) -> Path {
        let radius: CGFloat = 10
        let tail: CGFloat = 3
        var p = Path()
        let tr = mine ? tail : radius
        let tl = mine ? radius : tail
        p.move(to: CGPoint(x: r.minX + tl, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - tr, y: r.minY))
        p.addArc(tangent1End: CGPoint(x: r.maxX, y: r.minY), tangent2End: CGPoint(x: r.maxX, y: r.minY + tr), radius: tr)
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - radius))
        p.addArc(tangent1End: CGPoint(x: r.maxX, y: r.maxY), tangent2End: CGPoint(x: r.maxX - radius, y: r.maxY), radius: radius)
        p.addLine(to: CGPoint(x: r.minX + radius, y: r.maxY))
        p.addArc(tangent1End: CGPoint(x: r.minX, y: r.maxY), tangent2End: CGPoint(x: r.minX, y: r.maxY - radius), radius: radius)
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + tl))
        p.addArc(tangent1End: CGPoint(x: r.minX, y: r.minY), tangent2End: CGPoint(x: r.minX + tl, y: r.minY), radius: tl)
        p.closeSubpath()
        return p
    }
}

/// A minimal settings pane for the gear tab: relay facts and the
/// address to share, until the full settings surface lands.
struct SettingsPane: View {
    let model: AppModel
    let theme: Theme
    @AppStorage("sp-theme") private var themeChoice = ThemeChoice.auto.rawValue

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Settings").font(.title3.weight(.bold)).foregroundColor(theme.text)
            if let relay = model.relay, relay.account != nil {
                LabeledContent("Relay", value: relay.host).font(.callout).foregroundColor(theme.text)
                LabeledContent("You are", value: model.addressOf(relay)).font(.callout).foregroundColor(theme.text)
                Text("Share your address so people can write to you. Letters are end-to-end encrypted; the relay stores only opaque ciphertext.")
                    .font(.caption).foregroundColor(theme.secondary)
            }
            Divider().background(theme.secondary.opacity(0.3))
            VStack(alignment: .leading, spacing: 6) {
                Text("Theme").font(.headline).foregroundColor(theme.text)
                Picker("Theme", selection: $themeChoice) {
                    ForEach(ThemeChoice.allCases) { c in
                        Text(c.label).tag(c.rawValue)
                    }
                }
                .pickerStyle(.menu)
                .frame(width: 280)
                Text("Catppuccin Mocha, Macchiato and Frappé for the dark hours, Latte for the light. Auto follows the system.")
                    .font(.caption).foregroundColor(theme.secondary)
            }
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(theme.chatBg)
    }
}
