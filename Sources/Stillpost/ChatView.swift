// The conversation pane, WhatsApp-style: header with presence line,
// dated bubbles with tails, the encryption notice, and a rounded
// composer with the round green send button.

import SwiftUI

struct MainView: View {
    @Environment(\.colorScheme) private var scheme
    let model: AppModel
    let theme: Theme
    /// The chat list's width, remembered across launches. The divider
    /// between it and the conversation drags; double-click collapses.
    @AppStorage("chatlist-width") private var chatListWidth: Double = 300
    @AppStorage("chatlist-collapsed") private var chatListCollapsed = false
    private let listMin: Double = 220
    private let listMax: Double = 480

    var body: some View {
        HStack(spacing: 0) {
            if chatListCollapsed {
                // Collapsed: the nav rail goes with the chat list - one
                // clean edge, the conversation takes the window. A slim
                // strip holds the expand control at the top, level with
                // the header row, and the whole strip opens everything.
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { chatListCollapsed = false }
                } label: {
                    VStack(spacing: 0) {
                        Image(systemName: "sidebar.leading")
                            .font(.system(size: 13))
                            .foregroundColor(theme.secondary)
                            .frame(width: 26, height: 40)
                            .padding(.top, 8)
                        Spacer(minLength: 0)
                    }
                    .frame(width: 26)
                    .background(theme.rail)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { h in
                    if h { NSCursor.pointingHand.push() } else { NSCursor.pop() }
                }
                .help("Show the chat list")
                .accessibilityLabel("Show chat list")
            } else {
                NavRail(model: model, theme: theme, tab: Binding(get: { model.railTab }, set: { model.railTab = $0 }))
            }
            if model.railTab == 2 {
                // Settings takes the whole window - a focused place, like
                // the mobile client's settings screen.
                SettingsSurface(model: model, theme: theme)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                if !chatListCollapsed {
                    ChatListPane(model: model, theme: theme, selected: Binding(
                        get: { model.selectedConversation },
                        set: { model.selectedConversation = $0 }),
                        collapsed: $chatListCollapsed)
                        .frame(width: chatListWidth)
                    listDivider
                }
                if model.railTab == 0, let sel = model.selectedConversation, let conv = model.vault.conversations[sel] {
                    // .id forces a fresh view per conversation: SwiftUI
                    // would otherwise keep one identity across switches
                    // and onAppear - which clears the unread badge -
                    // would only ever fire for the first chat opened.
                    // A group conversation has its own screen (§32.1.4):
                    // no reply/edit machinery, member sheet instead.
                    if conv.groupId != nil {
                        GroupScreen(model: model, conv: conv, theme: theme)
                            .id(conv.id)
                    } else {
                        ChatView(model: model, conv: conv, theme: theme)
                            .id(conv.id)
                    }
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
        .task { await poolLoop() }
        .task { await profileSweepLoop() }
    }

    /// The draggable edge between the chat list and the conversation:
    /// drag resizes, double-click collapses (focus on the convo).
    private var listDivider: some View {
        Rectangle()
            .fill(theme.header)
            .frame(width: 1)
            .overlay {
                Rectangle()
                    .fill(.clear)
                    .frame(width: 8)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        if hovering { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(DragGesture(minimumDistance: 1)
                        .onChanged { v in
                            chatListWidth = min(listMax, max(listMin, chatListWidth + v.translation.width))
                        })
                    .onTapGesture(count: 2) {
                        withAnimation(.easeOut(duration: 0.15)) { chatListCollapsed = true }
                    }
            }
            .help("Drag to resize; double-click to collapse")
    }

    private func liveLoop() async {
        _ = try? await model.fetchOnce()
        model.startStream()
    }

    /// The prekey pool is inventory drained by every lookup of this
    /// address (§13) — by our own sends and sweeps as much as by anyone
    /// else's. The refill check must not depend on mail arriving: one
    /// fetch every five seconds keeps prekeys_left fresh, and the pool
    /// tops back up the moment it runs low.
    private func poolLoop() async {
        while !Task.isCancelled {
            _ = try? await model.fetchOnce()
            try? await Task.sleep(nanoseconds: 5_000_000_000)
        }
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
    /// The letter being replied to (quote uses the next send).
    @State private var reply: Message?
    /// The letter being edited; its text seeds the draft.
    @State private var editing: Message?
    /// The letter queued for the forward sheet.
    @State private var forwardId: String?
    /// Select mode: tap letters to gather them, then copy or delete.
    @State private var selecting = false
    @State private var selectedIds: Set<String> = []
    /// Ticks once a second so the typing notice expires on screen.
    @State private var typingTick = 0
    /// Only a window of the newest letters renders; older ones load on
    /// demand, like the web's PAGE window (§ history pagination).
    @State private var shownCount = 60
    private let page = 60
    /// An in-progress voice recording; non-nil swaps the composer for
    /// the record bar, exactly like the web's `rec`.
    @State private var recorder: VoiceRecorder?
    @State private var recError = ""

    /// The same five picks the web offers (§ reactions).
    static let picks = ["👍", "❤️", "😂", "😮", "😢"]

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
                                Bubble(model: model, conv: conv, m: m, theme: theme, highlighted: selectedIds.contains(m.id))
                                    .id(m.id)
                                    .onTapGesture {
                                        if selecting {
                                            if selectedIds.contains(m.id) { selectedIds.remove(m.id) } else { selectedIds.insert(m.id) }
                                        }
                                    }
                                    .contextMenu { bubbleMenu(m) }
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
                    model.clearUnread(address: conv.id)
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
        .sheet(isPresented: Binding(get: { forwardId != nil }, set: { if !$0 { forwardId = nil } })) {
            if let fid = forwardId {
                ForwardSheet(model: model, fromConvId: conv.id, messageId: fid, theme: theme)
            }
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                typingTick += 1
            }
        }
        .onDisappear {
            model.markReadUpTo(address: conv.id)
        }
    }

    private var header: some View {
        Group {
            if selecting {
                HStack(spacing: 10) {
                    Button {
                        selecting = false
                        selectedIds = []
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(theme.text)
                    }
                    .buttonStyle(.plain)
                    .help("Cancel selection")
                    Text("\(selectedIds.count) selected")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(theme.text)
                    Spacer()
                    Button("Copy") {
                        let texts = conv.messages.filter { selectedIds.contains($0.id) }.map { $0.text }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(texts.joined(separator: "\n"), forType: .string)
                    }
                    .disabled(selectedIds.isEmpty)
                    Button("Delete for me", role: .destructive) {
                        for id in selectedIds { model.deleteMessageLocally(convId: conv.id, messageId: id) }
                        selecting = false
                        selectedIds = []
                    }
                    .disabled(selectedIds.isEmpty)
                }
            } else {
                normalHeader
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(theme.header)
    }

    private var normalHeader: some View {
        HStack(spacing: 10) {
            AvatarBadge(name: model.vault.contacts[conv.contactId]?.displayName ?? model.vault.contacts[conv.contactId]?.username ?? conv.contactId, theme: theme,
                        imageData: model.vault.contacts[conv.contactId]?.avatarData,
                        stampId: model.vault.contacts[conv.contactId]?.accountId)
            VStack(alignment: .leading, spacing: 0) {
                Text(model.vault.contacts[conv.contactId]?.displayName ?? model.vault.contacts[conv.contactId]?.username ?? conv.contactId)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(theme.text)
                HStack(spacing: 6) {
                    if (model.vault.contacts[conv.contactId]?.typingUntil ?? 0) > Int(Date().timeIntervalSince1970), typingTick >= 0 {
                        Text("typing…")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(theme.accent)
                    } else {
                        Text("end-to-end encrypted")
                            .font(.system(size: 11))
                            .foregroundColor(theme.secondary)
                    }
                    if model.vault.contacts[conv.contactId]?.verifiedAt != nil {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 10))
                            .foregroundColor(theme.accent)
                            .help("Safety codes compared in person")
                    }
                }
                // §9 primary relay: the contact's designated relay, when
                // this conversation isn't already flowing through it.
                if let pr = model.vault.contacts[conv.contactId]?.primaryRelay, pr.serverId != conv.relayId {
                    let shared = model.vault.relays.contains { $0.id == pr.serverId && $0.account != nil }
                    let via = model.vault.relays.first(where: { $0.id == conv.relayId })?.host ?? "this relay"
                    Text("They prefer \(pr.host)\(shared ? " — you share that relay" : ""). You're writing via \(via).")
                        .font(.system(size: 11))
                        .foregroundColor(theme.secondary)
                }
            }
            Spacer()
            headerActions
            Image(systemName: "lock.fill").font(.system(size: 12)).foregroundColor(theme.secondary)
        }
    }

    /// The header's right cluster: call options, verify, and the lock.
    private var headerActions: some View {
        HStack(spacing: 10) {
            CallHeaderButtons(calls: model.calls, address: conv.id, theme: theme)
            Button {
                showVerify = true
            } label: {
                Image(systemName: "checkmark.seal")
                    .font(.system(size: 13))
                    .foregroundColor(theme.secondary)
            }
            .buttonStyle(.plain)
            .help("Compare safety codes")
        }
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
        VStack(spacing: 6) {
            // The quote/edition strip: what the next send answers or rewrites.
            if let m = editing ?? reply {
                HStack(spacing: 8) {
                    Image(systemName: editing != nil ? "pencil" : "arrowshape.turn.up.left.fill")
                        .font(.system(size: 11))
                        .foregroundColor(theme.accent)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(editing != nil ? "Editing" : "Replying to \(m.from == "me" ? "yourself" : (model.vault.contacts[conv.contactId]?.displayName ?? model.vault.contacts[conv.contactId]?.username ?? conv.contactId))")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundColor(theme.accent)
                        Text(m.retracted == true ? "Letter withdrawn" : (m.text.isEmpty ? "📎 Attachment" : m.text))
                            .font(.system(size: 11))
                            .foregroundColor(theme.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        if editing != nil { draft = "" }
                        editing = nil
                        reply = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(theme.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Cancel")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(theme.field)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            if !recError.isEmpty { recErrorLine(recError) }
            if let rec = recorder, rec.active {
                VoiceRecordBar(recorder: rec, model: model, convId: conv.id, theme: theme) {
                    recorder = nil
                }
            } else {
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
            Button(action: startVoice) {
                Image(systemName: "mic")
                    .font(.system(size: 14))
                    .foregroundColor(theme.secondary)
                    .frame(width: 30, height: 34)
            }
            .buttonStyle(.plain)
            .disabled(recorder?.active == true)
            .help("Record a voice note")
            TextField("Type a message", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .foregroundColor(theme.text)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(theme.field)
                .clipShape(RoundedRectangle(cornerRadius: 18))
                .onSubmit(send)
                .onChange(of: draft) { _, text in
                    guard !text.isEmpty else { return }
                    model.sendTyping(address: conv.id)
                }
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
        }
        .background(theme.chatBg)
    }

    /// One line of red: why the last recording attempt failed.
    private func recErrorLine(_ text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10))
            Text(text).font(.system(size: 11.5))
        }
        .foregroundColor(.red)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.bottom, 4)
    }

    private func send() {
        let text = draft
        draft = ""
        if let m = editing {
            editing = nil
            reply = nil
            Task { await model.sendEdit(address: conv.id, messageId: m.id, text: text) }
        } else {
            let quote = reply?.id
            reply = nil
            Task { await model.send(to: conv.id, text, replyTo: quote) }
        }
    }

    /// The letter context menu: reactions, reply, forward, then the
    /// author's edit/withdraw, then the local actions — the web's menu,
    /// reordered for the Mac (§ same verbs).
    @ViewBuilder
    private func bubbleMenu(_ m: Message) -> some View {
        let me = model.identity?.account_id ?? ""
        if m.retracted != true {
            ForEach(Self.picks, id: \.self) { emoji in
                Button {
                    Task { await model.toggleReaction(address: conv.id, messageId: m.id, emoji: emoji) }
                } label: {
                    Label(emoji, systemImage: (m.reactions?[emoji]?.contains(me)) == true ? "checkmark" : "circle")
                }
            }
            Divider()
            Button("Reply") { reply = m }
            Button("Forward…") { forwardId = m.id }
            if m.from == "me" && m.attachment == nil {
                Button("Edit") {
                    editing = m
                    draft = m.text
                }
            }
            if m.from == "me" {
                Button("Withdraw letter", role: .destructive) {
                    Task { await model.sendRetract(address: conv.id, messageId: m.id) }
                }
            }
            Divider()
        }
        Button("Copy text") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(m.text, forType: .string)
        }
        if m.state == "failed" {
            Button("Retry send") {
                Task { await model.retrySend(address: conv.id, messageId: m.id) }
            }
        }
        Button("Select letters") {
            selecting = true
            selectedIds = [m.id]
        }
        Divider()
        Button("Delete for me", role: .destructive) {
            model.deleteMessageLocally(convId: conv.id, messageId: m.id)
        }
    }

    /// Picks files and sends each as an attachment letter (§14): the
    /// caption travels with every file, like the web's onFiles.
    /// Starts a voice recording; on refusal the composer shows why.
    private func startVoice() {
        recError = ""
        let rec = VoiceRecorder()
        guard rec.start() else {
            recError = rec.error ?? "Stillpost can't use the microphone. Allow it in System Settings to record voice notes."
            return
        }
        recorder = rec
    }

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
    let conv: Conversation
    let m: Message
    let theme: Theme
    /// Select mode: this letter is among the gathered ones.
    let highlighted: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack {
            if m.from == "me" { Spacer(minLength: 70) }
            VStack(alignment: m.from == "me" ? .trailing : .leading, spacing: 3) {
                bubbleCore
                // A failed send names its reason right under the letter,
                // inside the column's width — an unconstrained overlay
                // collapsed into a one-word-wide column and buried the
                // pane (the glitch the screenshot caught).
                if m.state == "failed", let err = m.error, !err.isEmpty {
                    Text(err)
                        .font(.caption2)
                        .foregroundColor(.red)
                        .multilineTextAlignment(m.from == "me" ? .trailing : .leading)
                        .frame(maxWidth: 320, alignment: m.from == "me" ? .trailing : .leading)
                }
                // SPT/1.1 §7.3: the degraded channel, disclosed under the
                // sent letter like the web does.
                if m.from == "me", m.state == "sent", m.degraded == true {
                    Text("Sent through a recipient device's last-resort prekey — its one-time keys were all used up. Delivery is still end-to-end encrypted.")
                        .font(.caption2)
                        .foregroundColor(.orange)
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 320, alignment: .trailing)
                }
                if m.from != "me", m.degraded == true {
                    Text("Delivered through this device's last-resort prekey — its one-time keys were all used up, so this letter is readable by whoever held that key while it was valid. Delivery is still end-to-end encrypted.")
                        .font(.caption2)
                        .foregroundColor(.orange)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: 320, alignment: .leading)
                }
                // Reactions sit outside the bubble's fill, like the web's
                // chips under the letter.
                if let rx = m.reactions, !rx.isEmpty, m.retracted != true {
                    HStack(spacing: 4) {
                        ForEach(rx.sorted(by: { $0.key < $1.key }), id: \.key) { emoji, who in
                            Text(who.count > 1 ? "\(emoji) \(who.count)" : emoji)
                                .font(.system(size: 11))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(who.contains(model.identity?.account_id ?? "") ? theme.accent.opacity(0.28) : theme.incoming))
                                .overlay(Capsule().strokeBorder(who.contains(model.identity?.account_id ?? "") ? theme.accent.opacity(0.5) : .clear))
                        }
                    }
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(highlighted ? theme.accent : .clear, lineWidth: 2))
            if m.from != "me" { Spacer(minLength: 70) }
        }
    }

    /// The bubble itself: quote, content, meta.
    @ViewBuilder
    private var bubbleCore: some View {
        VStack(alignment: m.from == "me" ? .trailing : .leading, spacing: 2) {
            if let qid = m.replyTo, m.retracted != true {
                quoteBlock(qid)
            }
            if m.retracted == true {
                Text("Letter withdrawn")
                    .font(.system(size: 13).italic())
                    .foregroundColor(theme.secondary)
            } else if let att = m.attachment {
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
                if m.editedAt != nil && m.retracted != true {
                    Text("edited")
                        .font(.system(size: 9).italic())
                        .foregroundColor(m.from == "me" ? theme.ownText.opacity(0.6) : theme.secondary)
                }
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
    }

    /// The quoted letter a reply carries: author and a short excerpt.
    @ViewBuilder
    private func quoteBlock(_ qid: String) -> some View {
        if let q = conv.messages.first(where: { $0.id == qid }) {
            let name = q.from == "me" ? "You" : (model.vault.contacts[conv.contactId]?.displayName ?? model.vault.contacts[conv.contactId]?.username ?? conv.contactId)
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(theme.accent)
                Text(q.retracted == true ? "Letter withdrawn" : (q.text.isEmpty ? "📎 Attachment" : q.text))
                    .font(.system(size: 11))
                    .foregroundColor(theme.secondary)
                    .lineLimit(2)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(theme.secondary.opacity(0.15)))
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
                    PostmarkView(id: model.identity?.account_id ?? "", size: 64, dark: theme.isDark, isSelf: true)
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

/// The in-progress recording bar: discard, elapsed time, send. The
/// web's composer row, in SwiftUI.
struct VoiceRecordBar: View {
    @ObservedObject var recorder: VoiceRecorder
    let model: AppModel
    let convId: String
    let theme: Theme
    let onDone: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button {
                recorder.cancel()
                onDone()
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 14))
                    .foregroundColor(theme.secondary)
                    .frame(width: 30, height: 34)
            }
            .buttonStyle(.plain)
            .help("Discard recording")
            HStack(spacing: 6) {
                Circle().fill(.red).frame(width: 8, height: 8)
                Text("Recording")
                    .font(.system(size: 12.5))
                    .foregroundColor(theme.text)
                Text(String(format: "%d:%02d", recorder.elapsed / 60, recorder.elapsed % 60))
                    .font(.system(size: 12.5).monospacedDigit())
                    .foregroundColor(theme.secondary)
            }
            Spacer()
            Button {
                onDone()
                if let take = recorder.stop() {
                    Task { await model.sendVoice(convId, url: take.url, durationMs: take.durationMs) }
                }
            } label: {
                Text("Send voice note")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(theme.accent))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(theme.chatBg)
        .onDisappear { recorder.cancel() }
    }
}

/// A voice note (or any audio) in a bubble: play/pause, a position
/// slider, "Voice note · 0:07" — the web's audio row. Bytes come from
/// the attachment cache, an auto-fetch, or a download on first play.
struct VoiceRow: View {
    let model: AppModel
    let att: Attachment.Ref
    let theme: Theme
    @State private var player: VoicePlayer?
    @State private var data: Data?
    @State private var busy = false
    @State private var pct = 0

    var body: some View {
        HStack(spacing: 10) {
            Button {
                toggle()
            } label: {
                ZStack {
                    Circle().fill(theme.accent).frame(width: 34, height: 34)
                    if busy {
                        Text("\(pct)%").font(.system(size: 9, weight: .semibold)).foregroundColor(.white)
                    } else if playing {
                        Image(systemName: "pause.fill").font(.system(size: 13)).foregroundColor(.white)
                    } else {
                        Image(systemName: "play.fill").font(.system(size: 13)).foregroundColor(.white)
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(busy)
            VStack(alignment: .leading, spacing: 4) {
                Slider(value: Binding(
                    get: { player.map { $0.duration > 0 ? $0.position / $0.duration : 0 } ?? 0 },
                    set: { v in if let p = player { p.seek(v * p.duration) } }
                ), in: 0...1)
                .controlSize(.mini)
                .disabled(player == nil)
                Text("\(att.kind == "voice" ? "Voice note" : att.name) · \(fmt(current)) / \(fmt(total))")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundColor(theme.secondary)
                    .lineLimit(1)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 10).fill(theme.secondary.opacity(0.1)))
        .onAppear {
            if data == nil { data = AttachmentCache.load(att.fileId) }
        }
        .onDisappear {
            player?.stopForGood()
            player = nil
        }
    }

    private var playing: Bool { player?.playing == true }
    private var total: Double { player?.duration ?? Double(att.manifest["duration_ms"] as? Int ?? 0) / 1000 }
    private var current: Double {
        if let p = player, p.playing || p.position > 0 { return p.position }
        return 0
    }

    private func toggle() {
        if let p = player { p.toggle(); return }
        guard !busy else { return }
        busy = true; pct = 0
        Task {
            do {
                let bytes: Data
                if let cached = data { bytes = cached }
                else {
                    bytes = try await Attachment.download(model.identity!, model.vault.relays.filter { $0.account != nil }, att) { f in
                        Task { @MainActor in pct = Int(f * 100) }
                    }
                    AttachmentCache.store(att.fileId, bytes)
                }
                let p = VoicePlayer(data: bytes, durationMs: att.manifest["duration_ms"] as? Int ?? 0)
                if p.player == nil {
                    model.lastSendError = "This recording's format can't be played here."
                } else {
                    data = bytes
                    player = p
                    p.toggle()
                }
            } catch {
                model.lastSendError = "Couldn't fetch the voice note: \(error.localizedDescription)"
            }
            busy = false
        }
    }

    private func fmt(_ t: Double) -> String {
        let s = max(0, Int(t.rounded()))
        return String(format: "%d:%02d", s / 60, s % 60)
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
        } else if att.kind == "voice" || att.kind == "audio" {
            VoiceRow(model: model, att: att, theme: theme)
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

/// Picks a conversation to receive a forwarded copy of a letter (§
/// forward): the copy is sent fresh under the target conversation.
struct ForwardSheet: View {
    let model: AppModel
    let fromConvId: String
    let messageId: String
    let theme: Theme
    @Environment(\.dismiss) private var dismiss

    private var targets: [Conversation] {
        model.vault.conversations.values
            .filter { $0.id != fromConvId && $0.archivedAt == nil }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    var body: some View {
        VStack(spacing: 0) {
            Text("Forward to")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(theme.text)
                .padding(.top, 14)
                .padding(.bottom, 8)
            if targets.isEmpty {
                Text("No other conversations yet.")
                    .font(.system(size: 12))
                    .foregroundColor(theme.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(targets) { c in
                    Button {
                        Task { await model.forwardMessage(fromConvId: fromConvId, messageId: messageId, toConvId: c.id) }
                        dismiss()
                    } label: {
                        HStack(spacing: 10) {
                            AvatarBadge(name: model.vault.contacts[c.contactId]?.displayName ?? model.vault.contacts[c.contactId]?.username ?? c.contactId, theme: theme,
                                        imageData: model.vault.contacts[c.contactId]?.avatarData,
                                        stampId: model.vault.contacts[c.contactId]?.accountId)
                            Text(model.vault.contacts[c.contactId]?.displayName ?? model.vault.contacts[c.contactId]?.username ?? c.contactId)
                                .font(.system(size: 13))
                                .foregroundColor(theme.text)
                                .lineLimit(1)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Color.clear)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
            }
            .padding(12)
        }
        .background(theme.header)
        .frame(width: 360, height: 400)
    }
}


/// The header's call options (§16): voice and video, disabled while a
/// call is live.
struct CallHeaderButtons: View {
    @ObservedObject var calls: CallModel
    let address: String
    let theme: Theme

    var body: some View {
        HStack(spacing: 10) {
            Button {
                calls.startCall(address: address, video: false)
            } label: {
                Image(systemName: "phone.fill")
                    .font(.system(size: 13))
                    .foregroundColor(theme.secondary)
            }
            .buttonStyle(.plain)
            .disabled(!calls.isIdle)
            .help("Voice call")
            .accessibilityLabel("Voice call")
            Button {
                calls.startCall(address: address, video: true)
            } label: {
                Image(systemName: "video.fill")
                    .font(.system(size: 13))
                    .foregroundColor(theme.secondary)
            }
            .buttonStyle(.plain)
            .disabled(!calls.isIdle)
            .help("Video call")
            .accessibilityLabel("Video call")
        }
    }
}
