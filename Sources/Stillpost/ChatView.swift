// The conversation pane, WhatsApp-style: header with presence line,
// dated bubbles with tails, the encryption notice, and a rounded
// composer with the round green send button.

import SwiftUI

struct MainView: View {
    @Environment(\.colorScheme) private var scheme
    let model: AppModel
    let theme: Theme

    var body: some View {
        HStack(spacing: 0) {
            NavRail(model: model, theme: theme, tab: Binding(get: { model.railTab }, set: { model.railTab = $0 }))
            if model.railTab == 2 {
                // Settings takes the whole window - a focused place, like
                // the mobile client's settings screen.
                SettingsSurface(model: model, theme: theme)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ChatListPane(model: model, theme: theme, selected: Binding(
                    get: { model.selectedConversation },
                    set: { model.selectedConversation = $0 }))
                if model.railTab == 0, let sel = model.selectedConversation, let conv = model.vault.conversations[sel] {
                    ChatView(model: model, conv: conv, theme: theme)
                } else {
                    ZStack {
                        theme.chatBg
                        VStack(spacing: 12) {
                            BrandMark(size: 88)
                            Text("Stillpost for macOS").font(.title3.weight(.medium)).foregroundColor(theme.text)
                            Text("Pick a chat, or start one by address.").font(.callout).foregroundColor(theme.secondary.opacity(0.7))
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .task { await liveLoop() }
        .task { await profileSweepLoop() }
    }

    private func liveLoop() async {
        _ = try? await model.fetchOnce()
        model.startStream()
    }

    /// Profiles converge slowly (§31.7): one sweep shortly after launch
    /// - so a joined device picks up what a sibling published - then
    /// every two minutes, per relay.
    private func profileSweepLoop() async {
        try? await Task.sleep(nanoseconds: 4_000_000_000)
        while true {
            await model.sweepProfiles()
            try? await Task.sleep(nanoseconds: 120_000_000_000)
        }
    }
}

struct ChatView: View {
    let model: AppModel
    let conv: Conversation
    let theme: Theme
    @State private var draft = ""
    @State private var showVerify = false
    @State private var showStickers = false
    /// Only a window of the newest letters renders; older ones load on
    /// demand, like the web's PAGE window (§ history pagination).
    @State private var shownCount = 60
    private let page = 60

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 3) {
                        let shown = Array(conv.messages.suffix(shownCount))
                        let hidden = conv.messages.count - shown.count
                        if hidden > 0 {
                            Button {
                                shownCount += page
                            } label: {
                                Text(hidden > page ? "Load \(page) earlier letters · \(hidden) older still" : "Load \(hidden) earlier letter\(hidden == 1 ? "" : "s")")
                                    .font(.caption)
                                    .foregroundColor(theme.accent)
                            }
                            .buttonStyle(.plain)
                            .padding(.vertical, 6)
                        }
                        EncryptionNotice(theme: theme)
                        ForEach(Array(groupedByDay(shown)), id: \.key) { day, messages in
                            DayChip(day: day, theme: theme)
                            ForEach(messages) { m in
                                Bubble(model: model, m: m, theme: theme).id(m.id)
                                    .contextMenu {
                                        Button("Copy text") {
                                            NSPasteboard.general.clearContents()
                                            NSPasteboard.general.setString(m.text, forType: .string)
                                        }
                                        if m.state == "failed" {
                                            Button("Retry send") {
                                                Task { await model.retrySend(address: conv.id, messageId: m.id) }
                                            }
                                        }
                                        Divider()
                                        Button("Delete for me", role: .destructive) {
                                            model.deleteMessageLocally(convId: conv.id, messageId: m.id)
                                        }
                                    }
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
                    Task { await model.sendReadReceipt(convId: conv.id) }
                }
                .onChange(of: conv.messages.count) { _, _ in
                    Task { await model.sendReadReceipt(convId: conv.id) }
                }
            }
            composer
        }
        .sheet(isPresented: $showVerify) {
            VerifySheet(model: model, contactId: conv.contactId, theme: theme)
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            AvatarBadge(name: model.vault.contacts[conv.contactId]?.displayName ?? model.vault.contacts[conv.contactId]?.username ?? conv.contactId, theme: theme,
                        imageData: model.vault.contacts[conv.contactId]?.avatarData,
                        stampId: model.vault.contacts[conv.contactId]?.accountId)
            VStack(alignment: .leading, spacing: 0) {
                Text(model.vault.contacts[conv.contactId]?.displayName ?? model.vault.contacts[conv.contactId]?.username ?? conv.contactId)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(theme.text)
                HStack(spacing: 6) {
                    Text("end-to-end encrypted")
                        .font(.system(size: 11))
                        .foregroundColor(theme.secondary)
                    if model.vault.contacts[conv.contactId]?.verifiedAt != nil {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 10))
                            .foregroundColor(theme.accent)
                            .help("Safety codes compared in person")
                    }
                }
            }
            Spacer()
            Button {
                showVerify = true
            } label: {
                Image(systemName: model.vault.contacts[conv.contactId]?.verifiedAt != nil ? "checkmark.seal" : "checkmark.seal")
                    .font(.system(size: 13))
                    .foregroundColor(theme.secondary)
            }
            .buttonStyle(.plain)
            .help("Compare safety codes")
            Image(systemName: "lock.fill").font(.system(size: 12)).foregroundColor(theme.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(theme.header)
    }

    private func groupedByDay(_ source: [Message]) -> [(key: String, messages: [Message])] {
        let df = DateFormatter()
        df.dateStyle = .medium
        var out: [(key: String, messages: [Message])] = []
        for m in source {
            let key = df.string(from: Date(timeIntervalSince1970: TimeInterval(m.at)))
            if out.last?.key == key { out[out.count - 1].messages.append(m) } else { out.append((key: key, messages: [m])) }
        }
        return out
    }

    private var composer: some View {
        HStack(spacing: 10) {
            Button(action: {}) {
                Image(systemName: "face.dashed")
                    .font(.system(size: 14))
                    .foregroundColor(theme.secondary)
                    .frame(width: 30, height: 34)
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showStickers, arrowEdge: .top) {
                StickerPicker(model: model, convId: conv.id, theme: theme)
            }
            .help("Stickers and emoji")
            Button(action: attach) {
                Image(systemName: "paperclip")
                    .font(.system(size: 14))
                    .foregroundColor(theme.secondary)
                    .frame(width: 30, height: 34)
            }
            .buttonStyle(.plain)
            .help("Attach a file")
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
                    .accessibilityLabel(Text("Send message"))
            }
            .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
            .buttonStyle(.plain)
            .accessibilityIdentifier("send")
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

    /// Picks files and sends each as an attachment letter (§14): the
    /// caption travels with every file, like the web's onFiles.
    private func attach() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.message = "Choose files to send"
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let caption = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        draft = ""
        Task {
            for url in panel.urls {
                await sendAttachment(url: url, caption: caption)
            }
        }
    }

    private func sendAttachment(url: URL, caption: String) async {
        guard let data = try? Data(contentsOf: url) else { return }
        let name = url.lastPathComponent
        let type = Attachment.mimeType(for: url)
        do {
            let ref = try await Attachment.prepare(data, name: name, type: type)
            await model.send(to: conv.id, caption, attachment: ref)
        } catch {
            model.lastSendError = "Couldn't prepare \(name): \(error.localizedDescription)"
        }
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
    let model: AppModel
    let m: Message
    let theme: Theme
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack {
            if m.from == "me" { Spacer(minLength: 70) }
            VStack(alignment: m.from == "me" ? .trailing : .leading, spacing: 2) {
                if let att = m.attachment {
                    AttachmentBubble(model: model, m: m, att: att, theme: theme)
                } else if m.text.contains("`") || m.text.contains("*") || m.text.contains("[") || m.text.contains(">") {
                    MarkdownText(text: m.text, theme: theme, size: 13.5)
                        .foregroundColor(m.from == "me" ? theme.ownText : theme.text)
                        .textSelection(.enabled)
                } else {
                    Text(m.text)
                        .font(.system(size: 13.5))
                        .foregroundColor(m.from == "me" ? theme.ownText : theme.text)
                        .textSelection(.enabled)
                }
                HStack(spacing: 3) {
                    Text(Self.clock(m.at))
                        .font(.system(size: 9.5))
                        .foregroundColor(m.from == "me" ? theme.ownText.opacity(0.6) : theme.secondary)
                    if m.from == "me" {
                        if m.state == "sent" {
                            Image(systemName: m.readAt != nil ? "checkmark.circle.fill" : "checkmark")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundColor(m.readAt != nil ? theme.accent : theme.secondary)
                                .help(m.readAt != nil ? "Read" : "Sent")
                        } else {
                            Image(systemName: m.state == "failed" ? "exclamationmark.circle" : "clock")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundColor(m.state == "failed" ? .red : theme.ownText.opacity(0.6))
                                .help(m.state == "failed" ? (m.error ?? "Failed to send") : "Sending…")
                        }
                    }
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(bubbleFill)
            .clipShape(BubbleShape(mine: m.from == "me"))
            .overlay(alignment: m.from == "me" ? .bottomTrailing : .bottomLeading) {
                if m.state == "failed", let err = m.error, !err.isEmpty {
                    Text(err)
                        .font(.caption2)
                        .foregroundColor(.red)
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 6).fill(theme.header))
                        .frame(maxWidth: 320)
                        .fixedSize(horizontal: false, vertical: true)
                        .offset(y: 24)
                }
            }
            .padding(.bottom, m.state == "failed" && !(m.error ?? "").isEmpty ? 26 : 0)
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

/// Compare safety codes (§ verification), ported from the web's verify
/// dialog: both postmarks side by side, the 60-digit code in groups, the
/// verify QR, and a two-step mark-verified.
struct VerifySheet: View {
    let model: AppModel
    let contactId: String
    let theme: Theme
    /// The core and the postmarks both speak account ids, not addresses.
    private var accountId: String { model.vault.contacts[contactId]?.accountId ?? contactId }
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var confirm = false
    @State private var error = ""

    var body: some View {
        VStack(spacing: 16) {
            Text("Compare safety codes").font(.headline).foregroundColor(theme.text)
            HStack(spacing: 14) {
                VStack(spacing: 6) {
                    PostmarkView(id: model.identity?.account_id ?? "", size: 64, dark: theme.isDark)
                    Text("You").font(.caption).foregroundColor(theme.secondary)
                }
                DashedLink(theme: theme)
                    .frame(width: 56, height: 8)
                VStack(spacing: 6) {
                    PostmarkView(id: accountId, size: 64, dark: theme.isDark)
                    Text(model.vault.contacts[contactId]?.displayName ?? contactId)
                        .font(.caption).foregroundColor(theme.secondary)
                        .lineLimit(1)
                }
            }
            if code.isEmpty {
                ProgressView().controlSize(.small)
            } else {
                HStack(spacing: 10) {
                    ForEach(Array(stride(from: 0, to: code.count, by: 5)), id: \.self) { i in
                        Text(String(code.dropFirst(i).prefix(5)))
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundColor(theme.text)
                            .textSelection(.enabled)
                    }
                }
            }
            note
            HStack(spacing: 10) {
                if let c = model.vault.contacts[contactId], c.verifiedAt != nil {
                    Text("Verified").font(.callout).foregroundColor(theme.accent)
                    Button("Unverify") {
                        model.unverify(contactId: contactId)
                        dismiss()
                    }
                    .buttonStyle(.bordered)
                } else if !confirm {
                    Button("They match. Mark verified") { confirm = true }
                        .buttonStyle(.borderedProminent)
                        .tint(theme.accent)
                        .disabled(code.isEmpty)
                } else {
                    Button("Mark verified") {
                        model.markVerified(contactId: contactId)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent).tint(theme.accent)
                    Button("Cancel") { confirm = false }
                        .buttonStyle(.bordered)
                }
                Button("Close") { dismiss() }
                    .buttonStyle(.bordered)
            }
            if !error.isEmpty { Text(error).font(.caption).foregroundColor(.red) }
        }
        .padding(24)
        .frame(width: 460)
        .task {
            do { code = try await model.safetyCode(contactId: accountId) }
            catch let err { error = err.localizedDescription }
        }
    }

    private var note: some View {
        Text("Read these 60 digits to each other in person or on a call you trust. Your postmarks should match too. If every group is the same on both screens, nobody is between you.")
            .font(.caption).foregroundColor(theme.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct DashedLink: View {
    let theme: Theme
    var body: some View {
        Canvas { ctx, size in
            var p = Path()
            p.move(to: CGPoint(x: 0, y: size.height / 2))
            p.addLine(to: CGPoint(x: size.width, y: size.height / 2))
            ctx.stroke(p, with: .color(theme.secondary.opacity(0.5)),
                       style: StrokeStyle(lineWidth: 1.5, dash: [3, 3]))
        }
    }
}

/// A letter's attachment (§14): images show their verified preview and
/// open the full file on click; everything else is a download row.
struct AttachmentBubble: View {
    let model: AppModel
    let m: Message
    let att: Attachment.Ref
    let theme: Theme
    @State private var data: Data?
    @State private var busy = false
    @State private var error = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            content
            if !m.text.isEmpty {
                Text(m.text)
                    .font(.system(size: 13.5))
                    .foregroundColor(m.from == "me" ? theme.ownText : theme.text)
                    .textSelection(.enabled)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if att.status == "failed" {
            Label(att.error ?? "This file failed to transfer.", systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundColor(.red)
        } else if let image = preview {
            // Images show inline at once: the verified thumb from the
            // manifest, or the full bytes once downloaded. Click opens
            // the full-size file.
            Button {
                open()
            } label: {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 300, maxHeight: 260)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(theme.secondary.opacity(0.25), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .disabled(busy)
            .help(busy ? "Downloading…" : "Open full size")
        } else {
            Button {
                open()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: icon)
                        .font(.system(size: 20))
                        .foregroundColor(theme.accent)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(att.name).font(.callout).foregroundColor(theme.text).lineLimit(1)
                        Text(statusLine).font(.caption2).foregroundColor(theme.secondary)
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(theme.secondary.opacity(0.1)))
            }
            .buttonStyle(.plain)
            .disabled(busy)
        }
    }

    private var preview: NSImage? {
        if let data, NSImage(data: data) != nil { return NSImage(data: data) }
        // The verified thumbnail uses the manifest.
        if let hex = att.manifest["thumb"] as? String, let bytes = AppModel.bytes(hex),
           let img = NSImage(data: bytes) { return img }
        if let data, let img = NSImage(data: data) { return img }
        return nil
    }

    private var icon: String {
        switch att.kind {
        case "video": return "film"
        case "audio", "voice": return "waveform"
        default: return "doc"
        }
    }

    private var statusLine: String {
        if busy { return "Downloading…" }
        if att.status == "uploading" || att.status == "preparing" {
            return "Uploading \(Int(att.progress * 100))% · \(Attachment.formatSize(att.size))"
        }
        return "\(Attachment.formatSize(att.size)) · click to open"
    }

    /// Downloads (verifying every chunk and the whole digest, §14.6),
    /// then opens with the default app.
    private func open() {
        guard !busy else { return }
        busy = true; error = ""
        Task {
            do {
                let bytes = try await Attachment.download(model.identity!, model.vault.relays.filter { $0.account != nil }, att) { f in }
                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(att.name)
                try bytes.write(to: tmp)
                NSWorkspace.shared.open(tmp)
            } catch let err { self.error = err.localizedDescription }
            busy = false
        }
    }
}

/// The sticker/emoji picker: one section per pack, click sends the
/// sticker as an attachment letter (§30.3). A long-press-equivalent
/// (context menu) shares the whole pack with this contact.
struct StickerPicker: View {
    let model: AppModel
    let convId: String
    let theme: Theme
    @State private var thumbs: [String: NSImage] = [:] // "packId/name"

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.vault.packs.isEmpty {
                Text("No packs yet. Create one in Settings → Stickers & emoji.")
                    .font(.callout).foregroundColor(theme.secondary)
                    .frame(width: 260).padding(12)
            } else {
                ForEach(model.vault.packs, id: \.id) { pack in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(pack.name).font(.caption).foregroundColor(theme.secondary)
                            Spacer()
                            Menu("⋯") {
                                Button("Share this pack") {
                                    Task { await Packs.shareTo(model, convId: convId, packId: pack.id) }
                                }
                            }
                            .labelsHidden()
                        }
                        LazyVGrid(columns: Array(repeating: GridItem(.fixed(44)), count: 6), spacing: 6) {
                            ForEach(pack.items, id: \.name) { item in
                                Button {
                                    Task { await Packs.sendSticker(model, convId: convId, packId: pack.id, itemName: item.name) }
                                } label: {
                                    if let img = thumbs["\(pack.id)/\(item.name)"] {
                                        Image(nsImage: img).resizable().scaledToFit().frame(width: 40, height: 40)
                                    } else {
                                        RoundedRectangle(cornerRadius: 6).fill(theme.secondary.opacity(0.15))
                                            .frame(width: 40, height: 40)
                                    }
                                }
                                .buttonStyle(.plain)
                                .task { await load(pack: pack, item: item) }
                            }
                        }
                    }
                    .padding(8)
                }
            }
        }
        .padding(4)
    }

    private func load(pack: Packs.Pack, item: Packs.Item) async {
        let key = "\(pack.id)/\(item.name)"
        guard thumbs[key] == nil else { return }
        guard let bytes = try? await Packs.itemBytes(model, item), let img = NSImage(data: bytes) else { return }
        thumbs[key] = img
    }
}
