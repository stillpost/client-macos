// The WhatsApp-Desktop-shaped shell: a narrow nav rail, a chat list,
// and the conversation pane. Colors follow the system appearance, with
// the palette WhatsApp Desktop uses in each.

import SwiftUI

// The Catppuccin family, matching the web client: Mocha, Macchiato,
// Frappé, Latte — plus Auto, which follows the system appearance. The
// choice persists in defaults; the shell's shape may echo a familiar
// messenger, the colors are ours.
enum ThemeChoice: String, CaseIterable, Identifiable {
    case auto, mocha, macchiato, frappe, latte
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "System — native look, Catppuccin accents"
        case .mocha: return "Catppuccin Mocha"
        case .macchiato: return "Catppuccin Macchiato"
        case .frappe: return "Catppuccin Frappé"
        case .latte: return "Catppuccin Latte"
        }
    }
}

struct Theme {
    let rail: Color
    let list: Color
    let chatBg: Color
    let header: Color
    let incoming: Color
    let own: Color
    let ownText: Color
    let text: Color
    let secondary: Color
    let accent: Color
    let field: Color

    /// Which ink palette the postmarks should use: light inks on a dark
    /// surface, dark inks on a light one.
    var isDark: Bool {
        NSColor(text).usingColorSpace(.sRGB).map { $0.brightnessComponent < 0.5 } ?? true
    }

    static func resolve(_ choice: ThemeChoice, _ scheme: ColorScheme) -> Theme {
        switch choice {
        case .auto: return auto
        case .mocha: return mocha
        case .macchiato: return macchiato
        case .frappe: return frappe
        case .latte: return latte
        }
    }

    /// The default: macOS's own materials and label colors, with
    /// Catppuccin accents where color carries meaning — the send button,
    /// selection, and the sender's own bubbles. This is how a Mac app
    /// earns its keep: the system provides the chrome.
    static let auto = Theme(
        rail: Color(nsColor: .windowBackgroundColor),
        list: Color(nsColor: .textBackgroundColor),
        chatBg: Color(nsColor: .windowBackgroundColor),
        header: Color(nsColor: .textBackgroundColor),
        incoming: Color(nsColor: .controlBackgroundColor),
        own: Color(nsColor: NSColor(name: nil) { a in
            a.bestMatch(from: [.darkAqua, .vibrantDark]) != nil ? NSColor(srgbRed: 0.275, green: 0.263, blue: 0.373, alpha: 1)
                : NSColor(srgbRed: 0.878, green: 0.843, blue: 0.976, alpha: 1)
        }),
        ownText: Color(nsColor: .labelColor),
        text: Color(nsColor: .labelColor),
        secondary: Color(nsColor: .secondaryLabelColor),
        accent: Color(nsColor: NSColor(name: nil) { a in
            a.bestMatch(from: [.darkAqua, .vibrantDark]) != nil ? NSColor(srgbRed: 0.796, green: 0.651, blue: 0.969, alpha: 1)
                : NSColor(srgbRed: 0.533, green: 0.224, blue: 0.937, alpha: 1)
        }),
        field: Color(nsColor: .controlBackgroundColor))

    static let mocha = Theme(
        rail: Color(hex: 0x181825), list: Color(hex: 0x1e1e2e), chatBg: Color(hex: 0x11111b),
        header: Color(hex: 0x181825), incoming: Color(hex: 0x313244), own: Color(hex: 0x46435f),
        ownText: Color(hex: 0xcdd6f4), text: Color(hex: 0xcdd6f4), secondary: Color(hex: 0xa6adc8),
        accent: Color(hex: 0xcba6f7), field: Color(hex: 0x313244))

    static let macchiato = Theme(
        rail: Color(hex: 0x1e2030), list: Color(hex: 0x24273a), chatBg: Color(hex: 0x181926),
        header: Color(hex: 0x1e2030), incoming: Color(hex: 0x363a4f), own: Color(hex: 0x4a4665),
        ownText: Color(hex: 0xcad3f5), text: Color(hex: 0xcad3f5), secondary: Color(hex: 0xa5adcb),
        accent: Color(hex: 0xc6a0f6), field: Color(hex: 0x363a4f))

    static let frappe = Theme(
        rail: Color(hex: 0x292c3c), list: Color(hex: 0x303446), chatBg: Color(hex: 0x232634),
        header: Color(hex: 0x292c3c), incoming: Color(hex: 0x414559), own: Color(hex: 0x51497a),
        ownText: Color(hex: 0xc6d0f5), text: Color(hex: 0xc6d0f5), secondary: Color(hex: 0xa5adce),
        accent: Color(hex: 0xca9ee6), field: Color(hex: 0x414559))

    static let latte = Theme(
        rail: Color(hex: 0xe6e9ef), list: Color(hex: 0xeff1f5), chatBg: Color(hex: 0xdce0e8),
        header: Color(hex: 0xe6e9ef), incoming: .white, own: Color(hex: 0xe0d7f9),
        ownText: Color(hex: 0x4c4f69), text: Color(hex: 0x4c4f69), secondary: Color(hex: 0x6c6f85),
        accent: Color(hex: 0x8839ef), field: .white)
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xff) / 255,
                  green: Double((hex >> 8) & 0xff) / 255,
                  blue: Double(hex & 0xff) / 255,
                  opacity: 1)
    }
}

struct RootView: View {
    @Environment(\.colorScheme) private var scheme
    @AppStorage("sp-theme") private var themeChoice = ThemeChoice.auto.rawValue
    let model: AppModel
    var body: some View {
        let t = Theme.resolve(ThemeChoice(rawValue: themeChoice) ?? .auto, scheme)
        Group {
            if let refusal = model.stateRefusal {
                StateRefusalView(message: refusal, theme: t)
            } else if model.relay?.account != nil {
                MainView(model: model, theme: t)
            } else if model.vault.identity != nil && model.vault.relays.isEmpty {
                RepairView(model: model, theme: t)
            } else {
                OnboardingView(model: model, theme: t)
            }
        }
        // The call screen overlays everything (§16).
        .overlay { CallOverlay(calls: model.calls, theme: t) }
        .background(t.chatBg)
    }
}

/// A vault that still holds the account identity but lost its relay entry
/// (a Keychain/signature mishap). Reconnect re-registers the existing
/// identity; the relay takes a returning device back when the root matches.
struct RepairView: View {
    let model: AppModel
    let theme: Theme
    @State private var busy = false
    @State private var error = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                BrandMark(size: 44)
                Text("Stillpost").font(.largeTitle.weight(.bold)).foregroundColor(theme.text)
            }
            Text("Your account is on this Mac, but its relay entry is missing.")
                .font(.headline).foregroundColor(theme.text)
            Text("Reconnect to stillpost.dev to bring the account back. Your identity and letters stay on this Mac.")
                .foregroundColor(theme.secondary)
            if !error.isEmpty {
                Text(error).foregroundColor(.red).font(.callout)
            }
            HStack(spacing: 10) {
                Button(busy ? "Reconnecting…" : "Reconnect") {
                    Task {
                        busy = true; error = ""
                        do {
                            try await model.addRelay(host: "stillpost.dev")
                            try await model.repairAccount()
                        } catch let e { error = e.localizedDescription }
                        busy = false
                    }
                }
                .disabled(busy)
                .buttonStyle(.borderedProminent)

                Button("Set up again") {
                    // The user wants to sync from another device that holds
                    // the account. Drop only the local identity, then the
                    // normal onboarding (pairing) shows.
                    model.vault.identity = nil
                    model.vault.relays = []
                    model.vault.save()
                }
                .disabled(busy)
            }
            Text("Set up again removes the old local keys on this Mac. Your letters on the relay are not deleted.")
                .font(.caption).foregroundColor(theme.secondary)
        }
        .padding(28)
        .frame(maxWidth: 560, alignment: .leading)
    }
}

/// SPT/1.1 §3.3: full-screen notice shown instead of the app when the local
/// vault was written by a newer build. Nothing else renders; the stored data
/// stays untouched.
struct StateRefusalView: View {
    let message: String
    let theme: Theme
    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSImage(named: "stillpost-mark") ?? NSImage())
                .resizable().frame(width: 64, height: 64).opacity(0.9)
            Text("Update required")
                .font(.title3.weight(.semibold))
            Text(message)
                .font(.callout)
                .foregroundColor(theme.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.chatBg)
    }
}

// MARK: - Nav rail

struct NavRail: View {
    @Environment(\.colorScheme) private var scheme
    let model: AppModel
    let theme: Theme
    @Binding var tab: Int

    var body: some View {
        VStack(spacing: 4) {
            if let data = model.relay?.account?.avatarData, let img = NSImage(data: data) {
                Image(nsImage: img)
                    .resizable().scaledToFill()
                    .frame(width: 34, height: 34)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(theme.secondary.opacity(0.3), lineWidth: 1))
                    .padding(.bottom, 14)
            } else {
                Circle()
                    .fill(theme.accent.opacity(0.25))
                    .frame(width: 34, height: 34)
                    .overlay(Text(initials).font(.system(size: 13, weight: .semibold)).foregroundColor(theme.accent))
                    .padding(.bottom, 14)
            }
            railButton(0, "Chats", icon: "message.fill")
            Spacer()
            railButton(2, "Settings", icon: "gearshape.fill")
        }
        .padding(.top, 14)
        .padding(.bottom, 12)
        .frame(width: 64)
        .background(theme.rail)
    }

    private var initials: String {
        guard let u = model.relay?.account?.username else { return "?" }
        return String(u.prefix(2)).uppercased()
    }

    private func railButton(_ id: Int, _ name: String, icon: String) -> some View {
        Button {
            tab = id
        } label: {
            Image(systemName: icon)
                .font(.system(size: 17))
                .foregroundColor(tab == id ? theme.secondary : theme.secondary.opacity(0.6))
                .frame(width: 40, height: 40)
                .background(tab == id ? theme.secondary.opacity(0.14) : .clear)
                .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(name))
        .accessibilityIdentifier(name)
    }
}

// MARK: - Chat list

struct ChatListPane: View {
    let model: AppModel
    let theme: Theme
    @Binding var selected: String?
    /// Collapse the list to focus on the conversation (also via
    /// double-click on the divider).
    @Binding var collapsed: Bool
    @State private var query = ""
    @State private var newAddress = ""
    @State private var showNewGroup = false
    @FocusState private var startFocused: Bool
    @State private var error = ""

    private var matching: [Conversation] {
        model.vault.conversations.values
            .filter { query.isEmpty || (model.vault.contacts[$0.contactId]?.displayName ?? model.vault.contacts[$0.contactId]?.username)?.localizedCaseInsensitiveContains(query) == true || $0.id.localizedCaseInsensitiveContains(query) }
            .sorted { a, b in
                if (a.pinned ?? 0) != (b.pinned ?? 0) { return (a.pinned ?? 0) > (b.pinned ?? 0) }
                return a.updatedAt > b.updatedAt
            }
    }

    /// The main list: pinned first, archived parked below.
    private var sorted: [Conversation] { matching.filter { $0.archivedAt == nil } }
    private var archived: [Conversation] { matching.filter { $0.archivedAt != nil } }

    /// Letters matching the search, newest first, like the web's letter
    /// search: click opens the conversation.
    private var letterHits: [(Conversation, Message)] {
        guard !query.isEmpty else { return [] }
        var out: [(Conversation, Message)] = []
        for conv in model.vault.conversations.values {
            for m in conv.messages.reversed() where m.text.localizedCaseInsensitiveContains(query) {
                out.append((conv, m))
                if out.count >= 30 { break }
            }
            if out.count >= 30 { break }
        }
        return out
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Chats").font(.title3.weight(.bold)).foregroundColor(theme.text)
                Spacer()
                Button {
                    collapsed = true
                } label: {
                    Image(systemName: "sidebar.leading")
                        .font(.system(size: 13))
                        .foregroundColor(theme.secondary)
                }
                .buttonStyle(.plain)
                .help("Collapse the list to focus on the conversation")
                .accessibilityLabel("Collapse chat list")
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 8)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundColor(theme.secondary)
                TextField("Search or start a new chat", text: $query)
                    .textFieldStyle(.plain)
                    .foregroundColor(theme.text)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(theme.field)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 10)
            .padding(.bottom, 6)

            List(selection: $selected) {
                if !query.isEmpty {
                    Section("Letters") {
                        ForEach(letterHits, id: \.0.id) { conv, m in
                            Button {
                                selected = conv.id
                                query = ""
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(model.vault.contacts[conv.contactId]?.displayName ?? conv.contactId)
                                        .font(.callout).foregroundColor(theme.text)
                                    Text(m.text).font(.caption).foregroundColor(theme.secondary).lineLimit(1)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                        if letterHits.isEmpty {
                            Text("No letters match.").font(.caption).foregroundColor(theme.secondary)
                        }
                    }
                }
                ForEach(sorted) { conv in
                    ChatRow(model: model, conv: conv, theme: theme, selected: selected == conv.id)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(selected == conv.id ? theme.secondary.opacity(0.12) : .clear)
                        .tag(conv.id)
                        .contextMenu { conversationMenu(conv) }
                }
                if !archived.isEmpty {
                    Section("Archived") {
                        ForEach(archived) { conv in
                            ChatRow(model: model, conv: conv, theme: theme, selected: selected == conv.id)
                                .listRowInsets(EdgeInsets())
                                .listRowBackground(selected == conv.id ? theme.secondary.opacity(0.12) : .clear)
                                .tag(conv.id)
                                .contextMenu { conversationMenu(conv) }
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)

            HStack {
                TextField("sam@relay.example.org", text: $newAddress)
                    .textFieldStyle(.plain)
                    .foregroundColor(theme.text)
                    .focused($startFocused)
                    .onSubmit(start)
                    .onChange(of: model.pendingAddress) { _, addr in
                        guard let addr else { return }
                        // An address link: open its conversation if one
                        // exists, otherwise prefill and focus the field.
                        if model.vault.conversations[addr] != nil {
                            model.selectedConversation = addr
                            model.pendingAddress = nil
                        } else if newAddress.isEmpty {
                            newAddress = addr
                            startFocused = true
                            model.pendingAddress = nil
                        }
                    }
                Button(action: start) {
                    Image(systemName: "plus.circle.fill")
                        .foregroundColor(theme.accent)
                        .accessibilityLabel(Text("Start a new chat"))
                }
                .disabled(!newAddress.contains("@"))
                .accessibilityIdentifier("start-chat")
                Button {
                    showNewGroup = true
                } label: {
                    Image(systemName: "person.2.fill")
                        .foregroundColor(theme.accent)
                        .accessibilityLabel(Text("New group"))
                }
                .help("New group")
                .accessibilityIdentifier("new-group")
            }
            .sheet(isPresented: $showNewGroup) {
                CreateGroupSheet(model: model, theme: theme)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .overlay(alignment: .top) {
                if !error.isEmpty { Text(error).font(.caption2).foregroundColor(.red).padding(.top, -18) }
            }
        }
        .background(theme.list)
    }

    @ViewBuilder
    private func conversationMenu(_ conv: Conversation) -> some View {
        Button("Open") { selected = conv.id }
        Button(conv.pinned == nil ? "Pin to top" : "Unpin") {
            model.pinConversation(conv.id)
        }
        Button(conv.archivedAt == nil ? "Archive" : "Unarchive") {
            model.archiveConversation(conv.id)
            if conv.archivedAt == nil && selected == conv.id { selected = nil }
        }
        Divider()
        Button("Copy address") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(conv.id, forType: .string)
        }
        Divider()
        Button("Delete conversation", role: .destructive) {
            model.deleteConversation(conv.id)
        }
    }

    private func start() {
        let a = newAddress.trimmingCharacters(in: .whitespaces).lowercased()
        guard a.contains("@") else { return }
        Task {
            error = ""
            do { try await model.openConversation(a); newAddress = "" }
            catch { self.error = error.localizedDescription }
        }
    }
}

struct ChatRow: View {
    let model: AppModel
    let conv: Conversation
    let theme: Theme
    let selected: Bool

    private var groupName: String? {
        guard let gid = conv.groupId else { return nil }
        return model.vault.groups[gid]?.state.name ?? "Group"
    }

    private var lastLine: String {
        if let gid = conv.groupId, let g = model.vault.groups[gid] {
            if let last = conv.messages.last(where: { $0.event != true }) {
                let who = last.from == "me" ? "You" : (g.member(last.sender ?? "")?.username ?? "Someone")
                return "\(who): \(last.text)"
            }
            return "\(g.state.members.count) members"
        }
        return conv.messages.last?.text ?? "Tap to write"
    }

    var body: some View {
        HStack(spacing: 12) {
            if let gid = conv.groupId, let g = model.vault.groups[gid] {
                // A group wears its own mark: a rounded square with the
                // group's initial, unlike a person's round avatar.
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(theme.accent.opacity(0.22))
                    Text(String(g.state.name.prefix(1)).uppercased())
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(theme.accent)
                }
                .frame(width: 40, height: 40)
            } else {
                AvatarBadge(name: model.vault.contacts[conv.contactId]?.displayName ?? model.vault.contacts[conv.contactId]?.username ?? conv.contactId, theme: theme,
                            imageData: model.vault.contacts[conv.contactId]?.avatarData,
                            stampId: model.vault.contacts[conv.contactId]?.accountId)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(groupName ?? (model.vault.contacts[conv.contactId]?.displayName ?? model.vault.contacts[conv.contactId]?.username ?? conv.contactId))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(theme.text)
                    .lineLimit(1)
                Text(lastLine)
                    .font(.system(size: 13))
                    .foregroundColor(theme.secondary)
                    .lineLimit(1)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 3) {
                Text(Self.time(conv.updatedAt))
                    .font(.system(size: 11))
                    .foregroundColor(theme.secondary)
                if (conv.unread ?? 0) > 0 {
                    Text("\(conv.unread ?? 0)")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(theme.accent))
                        .accessibilityLabel("\(conv.unread ?? 0) unread letters")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    static func time(_ at: Int) -> String {
        guard at > 0 else { return "" }
        let d = Date(timeIntervalSince1970: TimeInterval(at))
        let df = DateFormatter()
        df.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm" : "dd/MM/yy"
        return df.string(from: d)
    }
}

struct AvatarBadge: View {
    let name: String
    let theme: Theme
    /// Verified avatar bytes, when the profile supplied them (§31.4).
    var imageData: Data? = nil
    /// The identity whose postmark stamps this avatar's corner, like the
    /// web's Avatar stamp badge. A visual fingerprint: a substituted
    /// account looks visibly different.
    var stampId: String? = nil
    var body: some View {
        base
            .overlay(alignment: .bottomTrailing) {
                if let stampId {
                    PostmarkView(id: stampId, size: 18, dark: theme.isDark)
                        .offset(x: 5, y: 5)
                }
            }
    }
    @ViewBuilder
    private var base: some View {
        if let data = imageData, let img = NSImage(data: data) {
            Image(nsImage: img)
                .resizable().scaledToFill()
                .frame(width: 42, height: 42)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(theme.secondary.opacity(0.3), lineWidth: 1))
        } else {
            Circle()
                .fill(theme.secondary.opacity(0.25))
                .frame(width: 42, height: 42)
                .overlay(Text(String(name.prefix(1)).uppercased())
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(theme.text))
        }
    }
}

// MARK: - Brand mark

/// The Stillpost postmark, copied from protocol/assets/logo at build
/// time. Falls back to a drawn seal when the asset is missing.
struct BrandMark: View {
    var size: CGFloat = 88

    private var mark: NSImage? {
        if let img = NSImage(named: "stillpost-mark") { return img }
        guard let p = Bundle.main.path(forResource: "stillpost-mark", ofType: "png") else { return nil }
        return NSImage(contentsOfFile: p)
    }

    var body: some View {
        if let img = mark {
            Image(nsImage: img)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
                .accessibilityLabel("Stillpost")
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                    .fill(Color(red: 0.97, green: 0.97, blue: 0.96))
                Circle().strokeBorder(Color(red: 0.14, green: 0.15, blue: 0.27), lineWidth: size * 0.086)
                    .frame(width: size * 0.5, height: size * 0.5)
                Circle().fill(Color(red: 0.18, green: 0.55, blue: 0.48))
                    .frame(width: size * 0.16, height: size * 0.16)
            }
            .frame(width: size, height: size)
            .accessibilityLabel("Stillpost")
        }
    }
}
