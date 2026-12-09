// The settings surface, category for category with the web client:
// Profile, Devices, Notifications, Preferences, Blocked, Backup,
// Relay, About, Danger zone. A category list on the left, the pane on
// the right — the same two-pane shape the web client uses.

import SwiftUI
import UserNotifications
import CoreImage
import CoreImage.CIFilterBuiltins
import SPCore

/// A QR code rendered natively with CoreImage - no third-party code.
struct QRCodeView: View {
    let text: String
    var size: CGFloat = 180
    var body: some View {
        // One image from the shared client core: the QR at level H with
        // the Stillpost mark riding the quiet centre, modules knocked
        // out under the mark's card. Nothing is overlaid in SwiftUI.
        // A white card with padding carries it - breathing room and the
        // scannable contrast the web's .qr surface gives.
        Group {
            if let data = Core.qrPng(payload: text, size: 480),
               let img = NSImage(data: data) {
                Image(nsImage: img)
                    .interpolation(.high)
                    .resizable()
                    .scaledToFit()
            } else {
                // No core renderer: the plain code, still scannable.
                Image(nsImage: QRCodeView.legacyImage(for: text) ?? NSImage())
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
            }
        }
        .frame(width: size, height: size)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.white))
        .accessibilityLabel("QR code")
    }

    /// The bare CoreImage code, kept only as the fallback path.
    static func legacyImage(for text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scale = 480 / output.extent.width
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }
}

struct SettingsSurface: View {
    let model: AppModel
    let theme: Theme
    @State private var category = "profile"
    /// Menu items can land on a category; follow once on appear.
    private var effective: String { model.settingsCategory }

    private let categories: [(String, String, String)] = [
        ("profile", "Profile", "person.crop.circle"),
        ("devices", "Devices", "laptopcomputer.and.iphone"),
        ("notifications", "Notifications", "bell"),
        ("preferences", "Preferences", "switch.2"),
        ("stickers", "Stickers & emoji", "face.dashed"),
        ("blocked", "Blocked", "hand.raised"),
        ("backup", "Backup", "externaldrive"),
        ("relay", "Relay", "server.rack"),
        ("about", "About", "info.circle"),
        ("danger", "Danger zone", "exclamationmark.triangle"),
    ]

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Settings").font(.headline).foregroundColor(theme.text)
                    .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 8)
                ForEach(categories, id: \.0) { c in
                    Button {
                        category = c.0
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: c.2).font(.system(size: 13))
                                .frame(width: 18)
                                .foregroundColor(c.0 == "danger" ? .red : theme.secondary)
                            Text(c.1)
                                .font(.system(size: 13))
                                .foregroundColor(c.0 == "danger" ? .red : theme.text)
                            Spacer()
                        }
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(category == c.0 ? theme.secondary.opacity(0.15) : .clear)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 8)
                }
                Spacer()
            }
            .frame(width: 190)
            .background(theme.rail)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch category {
                    case "profile": ProfilePane(model: model, theme: theme)
                    case "devices": DevicesPane(model: model, theme: theme)
                    case "notifications": NotificationsPane(theme: theme)
                    case "preferences": PreferencesPane(model: model, theme: theme)
                    case "stickers": StickersPane(model: model, theme: theme)
                    case "blocked": BlockedPane(model: model, theme: theme)
                    case "backup": BackupPane(model: model, theme: theme)
                    case "relay": RelayPane(model: model, theme: theme)
                    case "about": AboutPane(model: model, theme: theme)
                    case "danger": DangerPane(model: model, theme: theme)
                    default: EmptyView()
                    }
                }
                .padding(20)
                .frame(maxWidth: 560, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .background(theme.list)
        .onChange(of: effective) { _, v in category = v }
        .onAppear { if model.railTab == 2 { category = model.settingsCategory } }
    }
}

private func sectionTitle(_ t: String, _ theme: Theme) -> some View {
    Text(t).font(.title3.weight(.semibold)).foregroundColor(theme.text)
}

private func note(_ t: String, _ theme: Theme) -> some View {
    Text(t).font(.callout).foregroundColor(theme.secondary)
}

// MARK: - Profile

struct ProfilePane: View {
    let model: AppModel
    let theme: Theme
    @State private var name = ""
    @State private var pronouns = ""
    @State private var location = ""
    @State private var description = ""
    @State private var url = ""
    @State private var loaded = false
    @State private var busy = false
    @State private var saved = false
    @State private var error = ""
    /// A newly picked avatar (not yet published); nil leaves the
    /// published one untouched.
    @State private var pickedAvatar: NSImage?
    @State private var removeAvatar = false
    /// Which relay's profile this pane edits (§31: per-relay profiles).
    @State private var relayId: String?

    /// The relay whose profile this pane edits; defaults to the first.
    private var selectedRelay: Relay? {
        model.vault.relays.first { $0.id == relayId } ?? model.relay
    }

    /// The per-relay cached profile: whichever device published last
    /// wins, and the sweep keeps it current (§31).
    private var cached: [String: String] { selectedRelay?.account?.profile ?? [:] }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("Profile", theme)
            if model.vault.relays.count > 1 {
                HStack(spacing: 8) {
                    Text("Relay").font(.caption).foregroundColor(theme.secondary)
                    Picker("", selection: Binding(
                        get: { selectedRelay?.id ?? "" },
                        set: { rid in
                            relayId = rid
                            apply(model.vault.relays.first { $0.id == rid }?.account?.profile ?? [:])
                        })) {
                        ForEach(model.vault.relays, id: \.id) { r in
                            Text(r.host).tag(r.id)
                        }
                    }
                    .frame(width: 220)
                    .labelsHidden()
                }
            }
            note("Published to this relay, signed by your account root. Your other devices adopt it from the relay; people can still rename you for themselves.", theme)
            HStack(spacing: 14) {
                avatarPreview
                VStack(alignment: .leading, spacing: 4) {
                    Text("Profile picture").font(.headline).foregroundColor(theme.text)
                    HStack(spacing: 8) {
                        Button("Choose photo…") { pickAvatar() }
                            .buttonStyle(.bordered)
                        if pickedAvatar != nil || removeAvatar {
                            Button("Undo") { pickedAvatar = nil; removeAvatar = false }
                                .buttonStyle(.bordered)
                        } else if selectedRelay?.account?.avatar != nil {
                            Button("Remove") { removeAvatar = true }
                                .buttonStyle(.bordered)
                        }
                    }
                    if pickedAvatar != nil { Text("Included with your next publish.").font(.caption).foregroundColor(theme.secondary) }
                    else if removeAvatar { Text("Removed with your next publish.").font(.caption).foregroundColor(theme.secondary) }
                    else { Text("Synced from your other devices via the relay.").font(.caption).foregroundColor(theme.secondary) }
                }
            }
            field("Name", $name, "How you'd like to appear")
            field("Pronouns", $pronouns, "they/them")
            field("Location", $location, "City, or anything you like")
            field("Website", $url, "https://example.org")
            VStack(alignment: .leading, spacing: 4) {
                Text("About").font(.caption).foregroundColor(theme.secondary)
                TextEditor(text: $description)
                    .font(.system(size: 13))
                    .frame(height: 64)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(theme.field)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            Divider().background(theme.secondary.opacity(0.3))
            VStack(alignment: .leading, spacing: 8) {
                Text("Share your address").font(.headline).foregroundColor(theme.text)
                HStack(alignment: .top, spacing: 16) {
                    if let relay = model.relay {
                        ShareCodeView(text: "stillpost://\(model.addressOf(relay))")
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(model.relay.map { model.addressOf($0) } ?? "")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(theme.text)
                            .textSelection(.enabled)
                        Button("Copy address") {
                            if let r = model.relay { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(model.addressOf(r), forType: .string) }
                        }
                        .buttonStyle(.bordered)
                        Text("Scanning with any Stillpost client opens the address; the plain address works everywhere.")
                            .font(.caption).foregroundColor(theme.secondary)
                    }
                }
            }
            HStack {
                Button(busy ? "Signing and publishing…" : saved ? "Published" : "Publish profile") {
                    Task {
                        busy = true; error = ""; saved = false
                        do {
                            try await model.publishProfile([
                                "name": name, "pronouns": pronouns, "location": location,
                                "description": description, "url": url,
                            ], avatar: pickedAvatar.map { Self.png($0) }, keepAvatar: pickedAvatar == nil && !removeAvatar,
                               on: selectedRelay)
                            pickedAvatar = nil; removeAvatar = false
                            saved = true
                        } catch let err { self.error = err.localizedDescription }
                        busy = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(theme.accent)
                .disabled(busy)
                if !error.isEmpty { Text(error).font(.caption).foregroundColor(.red) }
            }
        }
        .task {
            guard !loaded else { return }
            loaded = true
            // Seed the fields from the per-relay cache, then refresh the
            // cache from the relay once so a joined device converges.
            apply(cached)
            await model.sweepProfiles()
            apply(cached)
        }
    }

    private func apply(_ p: [String: String]) {
        guard name.isEmpty && pronouns.isEmpty && location.isEmpty && url.isEmpty && description.isEmpty else { return }
        name = p["name"] ?? ""; pronouns = p["pronouns"] ?? ""
        location = p["location"] ?? ""; description = p["description"] ?? ""; url = p["url"] ?? ""
    }

    /// The avatar preview: a picked image wins, then the published one
    /// (verified bytes from the relay), then initials.
    @ViewBuilder
    private var avatarPreview: some View {
        if let img = pickedAvatar ?? selectedRelay?.account?.avatarData.flatMap(NSImage.init(data:)) {
            Image(nsImage: img)
                .resizable().scaledToFill()
                .frame(width: 64, height: 64)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(theme.secondary.opacity(0.3), lineWidth: 1))
        } else {
            ZStack {
                Circle().fill(theme.accent.opacity(0.18))
                Text(String((name.isEmpty ? (selectedRelay?.account?.username ?? "?") : name).prefix(1)).uppercased())
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundColor(theme.accent)
            }
            .frame(width: 64, height: 64)
            .overlay(Circle().strokeBorder(theme.secondary.opacity(0.3), lineWidth: 1))
        }
    }

    private func pickAvatar() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image]
        panel.message = "Choose a profile picture"
        guard panel.runModal() == .OK, let url = panel.url,
              let img = NSImage(contentsOf: url) else { return }
        pickedAvatar = img
        removeAvatar = false
    }

    /// Squares and scales the picked image to 256×256 PNG - the relay
    /// caps avatar bytes, and square is what every client crops to.
    static func png(_ image: NSImage) -> Data {
        let size = NSSize(width: 256, height: 256)
        let rect = NSRect(origin: .zero, size: size)
        let square = image.size.width > image.size.height
            ? NSSize(width: image.size.height, height: image.size.height)
            : NSSize(width: image.size.width, height: image.size.width)
        let origin = NSPoint(x: (image.size.width - square.width) / 2, y: (image.size.height - square.height) / 2)
        let cropped = NSImage(size: square)
        cropped.lockFocus()
        image.draw(in: NSRect(origin: .zero, size: square), from: NSRect(origin: origin, size: square), operation: .copy, fraction: 1.0)
        cropped.unlockFocus()
        let scaled = NSImage(size: size)
        scaled.lockFocus()
        cropped.draw(in: rect, from: NSRect(origin: .zero, size: square), operation: .copy, fraction: 1.0)
        scaled.unlockFocus()
        guard let tiff = scaled.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return Data() }
        return png
    }

    private func field(_ label: String, _ binding: Binding<String>, _ placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundColor(theme.secondary)
            TextField(placeholder, text: binding)
                .textFieldStyle(.plain)
                .foregroundColor(theme.text)
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(theme.field)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }
}

// MARK: - Devices

struct DevicesPane: View {
    let model: AppModel
    let theme: Theme
    @State private var devices: [AppModel.DeviceInfo] = []
    @State private var session: AppModel.PairingSession?
    @State private var pending: AppModel.PairingRequestInfo?
    @State private var busy = false
    @State private var error = ""
    @State private var adoptCode = ""
    @State private var confirmRevoke: String?
    @State private var revoking = false
    @State private var resultNote = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("Devices", theme)
            note("Every device holding this account holds the account root — same keys, same authority (§5). A device you don't recognize must be removed from the relay.", theme)
            if devices.isEmpty {
                ProgressView().controlSize(.small)
            } else {
                ForEach(devices) { d in
                    HStack {
                        Image(systemName: d.isThisDevice(model.identity?.device_id) ? "laptopcomputer" : "laptopcomputer.and.iphone")
                            .foregroundColor(theme.secondary)
                        Text(d.isThisDevice(model.identity?.device_id) ? "This device — \(String(d.id.prefix(8)))…" : String(d.id.prefix(16)) + "…")
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundColor(theme.text)
                        Spacer()
                        Text(d.status == 0 ? (d.hasPrekeys ? "ready" : "no fresh keys") : (d.status == 1 ? "revoked" : "expired"))
                            .font(.caption)
                            .foregroundColor(d.status == 0 && d.hasPrekeys ? theme.secondary : .orange)
                        if d.lastResort {
                            Text("last-resort in use").font(.caption2).foregroundColor(.orange)
                        }
                        // Revocation (SPT/1.1 §5): any live device may
                        // revoke another; never itself.
                        if !d.isThisDevice(model.identity?.device_id), d.status == 0 {
                            if confirmRevoke == d.id {
                                Button("Revoke for real") {
                                    Task {
                                        revoking = true
                                        do {
                                            let dropped = try await model.revokeDevice(d.id)
                                            resultNote = dropped > 0
                                                ? "Device revoked. \(dropped) queued message\(dropped == 1 ? " was" : "s were") discarded — sealed to the revoked device's keys."
                                                : "Device revoked. No queued messages had to be discarded."
                                            devices = (try? await model.ownDevices()) ?? devices
                                        } catch let err { error = err.localizedDescription }
                                        revoking = false
                                        confirmRevoke = nil
                                    }
                                }
                                .buttonStyle(.borderedProminent).tint(.red).controlSize(.small)
                                .disabled(revoking)
                                Button("Cancel") { confirmRevoke = nil }
                                    .buttonStyle(.plain).controlSize(.small)
                            } else {
                                Button("Revoke…") { confirmRevoke = d.id; resultNote = "" }
                                    .buttonStyle(.bordered).controlSize(.small)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                HStack {
                    Button("Refresh manifest") {
                        Task {
                            revoking = true
                            do {
                                _ = try await model.manifestUpdate()
                                resultNote = "Manifest refreshed at a new epoch."
                            } catch let err { error = err.localizedDescription }
                            revoking = false
                        }
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(revoking)
                    Text("Refreshes every device's validity at a new epoch; this device also refreshes automatically before the manifest runs low (§6.2).")
                        .font(.caption).foregroundColor(theme.secondary)
                }
                if !resultNote.isEmpty { Text(resultNote).font(.caption).foregroundColor(theme.secondary) }
                if !error.isEmpty { Text(error).font(.caption).foregroundColor(.red) }
            }
            Divider().background(theme.secondary.opacity(0.3))
            VStack(alignment: .leading, spacing: 8) {
                Text("Add a device").font(.headline).foregroundColor(theme.text)
                if session == nil {
                    Button("Add a device…") {
                        Task {
                            busy = true; error = ""
                            do { session = try await model.pairingBegin() }
                            catch let err { self.error = err.localizedDescription }
                            busy = false
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(theme.accent)
                    .disabled(busy)
                } else if let s = session {
                    Text("On the other device, open Stillpost and enter this code — or scan the QR with its camera:").font(.callout).foregroundColor(theme.text)
                    HStack(alignment: .top, spacing: 16) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(s.code)
                                .font(.system(size: 15, weight: .semibold, design: .monospaced))
                                .foregroundColor(theme.accent)
                                .textSelection(.enabled)
                                .padding(10)
                                .background(theme.field)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                            Text("The code stays live for ten minutes.")
                                .font(.caption).foregroundColor(theme.secondary)
                        }
                        ShareCodeView(text: "stillpost://pair?host=\(model.relay?.host ?? "")&code=\(s.code)")
                    }
                    if let req = pending {
                        HStack {
                            Text("Request from \(String(req.deviceLabel.prefix(8)))…").font(.callout).foregroundColor(theme.text)
                            Button("Approve") {
                                Task {
                                    do { try await model.pairingApprove(s, req); session = nil; pending = nil }
                                    catch let err { self.error = err.localizedDescription }
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(theme.accent)
                        }
                    } else {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Waiting for the other device…").font(.callout).foregroundColor(theme.secondary)
                        }
                    }
                }
                if !error.isEmpty { Text(error).font(.caption).foregroundColor(.red) }
            }
        }
        .task { await refresh() }
    }

    private func refresh() async {
        devices = (try? await model.ownDevices()) ?? []
        // Poll the beacon while a pairing session is open: a request
        // can arrive any time in the next ten minutes.
        guard let s = session else { return }
        for _ in 0..<240 {
            if pending != nil || session == nil { return }
            if let req = try? await model.pairingPoll(s) { pending = req; return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }
}



struct NotificationsPane: View {
    let theme: Theme
    @AppStorage("sp-notify") private var enabled = true
    @State private var authorized = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("Notifications", theme)
            Toggle("Notify when letters arrive while the window is closed", isOn: $enabled)
                .foregroundColor(theme.text)
            HStack {
                Button(authorized ? "Notifications are on" : "Allow notifications") {
                    Task {
                        authorized = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) == true
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(theme.accent)
                .disabled(authorized)
            }
            note("Delivered by the app itself while it runs — no push service, no Apple relay, nothing that can read a word. The relay's wake-up pings arrive when the app is closed only if it stays running in the Dock.", theme)
        }
        .task {
            let s = await UNUserNotificationCenter.current().notificationSettings()
            authorized = s.authorizationStatus == .authorized
        }
    }
}

// MARK: - Preferences

struct PreferencesPane: View {
    let model: AppModel
    let theme: Theme
    @AppStorage("sp-theme") private var themeChoice = ThemeChoice.auto.rawValue
    /// Compression preference: off by default (opt-in), stored per
    /// device like the web's sp-compress.
    @AppStorage("sp-compress") private var compressOn = false
    @AppStorage("sp-compress-fmt") private var compressFormat = "auto"

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("Preferences", theme)
            VStack(alignment: .leading, spacing: 6) {
                Text("Theme").font(.caption).foregroundColor(theme.secondary)
                Picker("Theme", selection: $themeChoice) {
                    ForEach(ThemeChoice.allCases) { c in Text(c.label).tag(c.rawValue) }
                }
                .pickerStyle(.menu)
                .frame(width: 320, alignment: .leading)
            }
            note("Catppuccin Mocha, Macchiato and Frappé for the dark hours, Latte for the light. System keeps the Mac's own look with Catppuccin accents.", theme)
            Divider().background(theme.secondary.opacity(0.3))
            Toggle("Compress files before sending", isOn: $compressOn)
                .font(.callout)
                .foregroundColor(theme.text)
            if compressOn {
                HStack(spacing: 8) {
                    Text("Format").font(.caption).foregroundColor(theme.secondary)
                    Picker("", selection: $compressFormat) {
                        Text("Auto — smallest of the candidates").tag("auto")
                        Text("gzip — fastest, widely compatible").tag("gzip")
                        Text("deflate — zlib stream").tag("deflate")
                        Text("deflate-raw — no wrapper, often smallest").tag("deflate-raw")
                    }
                    .labelsHidden()
                    .frame(width: 320)
                }
            }
            note("Photos are downscaled and re-encoded on this device, typically 3-10× smaller. Other documents are compressed in the chosen format when that gains anything — text and source shrink hard; media and already-compressed files pass through untouched. You can still choose per file when sending.", theme)
        }
    }
}

// MARK: - Blocked

struct BlockedPane: View {
    let model: AppModel
    let theme: Theme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("Blocked", theme)
            note("Blocked accounts' letters are acknowledged and dropped before decryption — the sender sees one tick forever, and nothing here can be proven to anyone.", theme)
            let blocked = model.blockedAddresses
            if blocked.isEmpty {
                Text("No one is blocked.").font(.callout).foregroundColor(theme.secondary)
            } else {
                ForEach(blocked, id: \.self) { a in
                    HStack {
                        Text(a).font(.system(size: 13, design: .monospaced)).foregroundColor(theme.text)
                        Spacer()
                        Button("Unblock") { model.toggleBlock(a) }
                            .buttonStyle(.bordered)
                    }
                }
            }
        }
    }
}

// MARK: - Backup

struct BackupPane: View {
    let model: AppModel
    let theme: Theme
    @State private var passphrase = ""
    @State private var confirm = ""
    @State private var status = ""
    @State private var importPass = ""
    @State private var importing = false
    @State private var restoreMode = "merge"
    @State private var restoreGroups = 0
    @State private var phrase: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("Backup", theme)
            note("Export your account data — contacts, groups, and conversation list — as an encrypted SPT-012 container. The file holds your data, not your identity: your identity is the recovery phrase below. Keep the file somewhere safe and the passphrase somewhere safer.", theme)
            VStack(alignment: .leading, spacing: 6) {
                SecureField("Passphrase", text: $passphrase).textFieldStyle(.roundedBorder)
                SecureField("Repeat passphrase", text: $confirm).textFieldStyle(.roundedBorder)
                Button("Export encrypted backup…") {
                    let panel = NSSavePanel()
                    panel.allowedContentTypes = [.data]
                    panel.nameFieldStringValue = "stillpost-backup.spbc"
                    if panel.runModal() == .OK, let url = panel.url {
                        do {
                            guard passphrase == confirm else { throw RelayError.unreachable("The passphrases don't match.") }
                            try Backup.export(vault: model.vault, passphrase: passphrase).write(to: url)
                            status = "Backup written to \(url.lastPathComponent)."
                        } catch let err { status = err.localizedDescription }
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(theme.accent)
                .disabled(passphrase.isEmpty)
            }
            Divider().background(theme.secondary.opacity(0.3))
            VStack(alignment: .leading, spacing: 6) {
                Text("Restore into this Mac").font(.headline).foregroundColor(theme.text)
                SecureField("Backup passphrase", text: $importPass).textFieldStyle(.roundedBorder)
                Button("Choose backup file…") { importing = true }
                    .buttonStyle(.bordered)
                if importing {
                    Picker("When this Mac already has data:", selection: $restoreMode) {
                        Text("Merge — keep what is here, add what is missing").tag("merge")
                        Text("Replace — start from the backup's contents").tag("replace")
                    }
                    .pickerStyle(.radioGroup)
                    Button("Pick file") {
                        let panel = NSOpenPanel()
                        panel.allowedContentTypes = [.data]
                        if panel.runModal() == .OK, let url = panel.url {
                            do {
                                let (payload, _) = try Backup.open(try Data(contentsOf: url), passphrase: importPass)
                                let mode = restoreMode
                                let v = Backup.apply(payload, mode: mode, to: model.vault)
                                restoreGroups = Backup.groupCount(payload)
                                model.restore(v)
                                let n = v.contacts.count
                                status = mode == "replace" ? "Replaced. \(n) contacts, \(restoreGroups) group(s) re-enter as their members re-add you."
                                    : "Merged. \(n) contacts now on this device; \(restoreGroups) group(s) re-enter as their members re-add you."
                                importing = false
                            } catch let err { status = err.localizedDescription }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(theme.accent)
                }
            }
            Divider().background(theme.secondary.opacity(0.3))
            VStack(alignment: .leading, spacing: 6) {
                Text("Recovery phrase").font(.headline).foregroundColor(theme.text)
                if phrase.isEmpty {
                    Button("Show my recovery phrase") {
                        do { phrase = try Backup.phrase(vault: model.vault) } catch let err { status = err.localizedDescription }
                    }
                    .buttonStyle(.bordered)
                    note("24 words, derived from your account's root key. This phrase IS your account — anyone who reads it can become you, and without it no one can recover the account. Shown once per reveal; never stored. Write it down.", theme)
                } else {
                    Text(phrase)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .foregroundColor(theme.text)
                    Button("Hide") { phrase = "" }.buttonStyle(.bordered)
                }
            }
            if !status.isEmpty { Text(status).font(.caption).foregroundColor(theme.secondary) }
        }
    }
}

// MARK: - Relay

struct RelayPane: View {
    let model: AppModel
    let theme: Theme
    @State private var newHost = ""
    @State private var busy = false
    @State private var error = ""
    @State private var forgetting: String?
    @State private var confirmForget = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("Relays", theme)
            note("Each relay holds its own copy of your account and letters until you collect them, and can't read a word of them. A relay's identity is pinned: if it ever presents a different key, Stillpost refuses the address.", theme)
            ForEach(model.vault.relays, id: \.id) { relay in
                relayRow(relay)
            }
            Divider().background(theme.secondary.opacity(0.3))
            Text("Add a relay").font(.headline).foregroundColor(theme.text)
            HStack(spacing: 8) {
                TextField("stillpost.dev", text: $newHost)
                    .textFieldStyle(.plain)
                    .foregroundColor(theme.text)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(theme.field)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                Button(busy ? "Adding…" : "Add") {
                    Task { await add() }
                }
                .buttonStyle(.borderedProminent)
                .tint(theme.accent)
                .disabled(busy || newHost.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if !error.isEmpty { Text(error).font(.caption).foregroundColor(.red) }
            dangerZone
        }
    }

    @ViewBuilder
    private func relayRow(_ relay: Relay) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(relay.host).font(.callout).fontWeight(.medium).foregroundColor(theme.text)
                if model.vault.relays.first?.id == relay.id {
                    Text("primary")
                        .font(.caption2).fontWeight(.medium)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(theme.accent.opacity(0.15))
                        .foregroundColor(theme.accent)
                        .clipShape(Capsule())
                }
                Spacer()
            }
            kv("You are", model.addressOf(relay), theme)
            kv("Relay identity", relay.info.server_id, theme)
            kv("Descriptor fingerprint", relay.info.root_fingerprint, theme)
            Text("Protocol").font(.caption).foregroundColor(theme.secondary)
            ProtocolBadges(capabilities: relay.info.capabilities, theme: theme)
            // SPT/1.1 §12.2: transfer-storage usage, probed via QUOTA_GET.
            if let q = relay.quota {
                kv("Attachment storage", q.quota > 0
                    ? "\(Self.bytes(q.used)) of \(Self.bytes(q.quota))"
                    : "\(Self.bytes(q.used)) (no limit)", theme)
            }
            if let broken = relay.brokenPin {
                Text(broken).font(.caption).foregroundColor(.red)
            }
        }
        .padding(12)
        .background(theme.field)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    /// Byte formatting for the §12.2 quota row.
    static func bytes(_ n: Int) -> String {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        f.countStyle = .binary
        return f.string(fromByteCount: Int64(n))
    }

    /// Danger zone: forgetting a relay is device-side only - the account
    /// on the relay stays until it is deleted from the danger zone of the
    /// account itself. Two-step confirm, like every destructive action.
    @ViewBuilder
    private var dangerZone: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Danger zone").font(.headline).foregroundColor(.red)
            if model.vault.relays.count <= 1 {
                note("Your only relay can't be forgotten - add another one first.", theme)
            } else if let target = forgetting, confirmForget {
                Text("Forget \(target)? This device stops using it. The account and letters on the relay stay until you delete the account.")
                    .font(.callout).foregroundColor(theme.text)
                HStack {
                    Button("Forget it") {
                        model.forgetRelay(host: target)
                        forgetting = nil; confirmForget = false
                    }
                    .buttonStyle(.borderedProminent).tint(.red)
                    Button("Cancel") { forgetting = nil; confirmForget = false }
                        .buttonStyle(.bordered)
                }
            } else {
                Picker("Forget", selection: $forgetting) {
                    Text("Choose a relay…").tag(String?.none)
                    ForEach(model.vault.relays.dropFirst().map(\.host), id: \.self) { h in
                        Text(h).tag(String?.some(h))
                    }
                }
                .frame(width: 280)
                Button("Forget this relay…") { confirmForget = false }
                    .buttonStyle(.bordered).tint(.red)
                    .disabled(forgetting == nil)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.red.opacity(0.06)))
    }

    private func add() async {
        busy = true; error = ""
        do {
            try await model.addRelay(host: newHost)
            newHost = ""
        } catch let err { self.error = err.localizedDescription }
        busy = false
    }

    private func kv(_ k: String, _ v: String, _ theme: Theme) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(k).font(.caption).foregroundColor(theme.secondary)
            Text(v).font(.system(size: 12, design: .monospaced)).foregroundColor(theme.text).textSelection(.enabled)
        }
    }
}

// MARK: - About

struct AboutPane: View {
    let model: AppModel
    let theme: Theme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("About", theme)
            let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
            kv("App", "Stillpost for macOS \(appVersion)", theme)
            kv("Protocol", "SPT/1.1", theme)
            kv("Protocol core", "stillpost-core \(Core.version) · ABI \(Core.abiVersion)", theme)
            kv("License", "Apache License 2.0", theme)
            Link("Source and license", destination: URL(string: "https://github.com/stillpost/client-macos/blob/main/LICENSE")!)
                .font(.callout)
            note("No webview, no third-party network calls, no analytics. Keys live on this device; the relay sees only opaque ciphertext.", theme)
        }
    }

    private func kv(_ k: String, _ v: String, _ theme: Theme) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(k).font(.caption).foregroundColor(theme.secondary)
            Text(v).font(.callout).foregroundColor(theme.text).textSelection(.enabled)
        }
    }
}

// MARK: - Danger zone

struct DangerPane: View {
    let model: AppModel
    let theme: Theme
    @State private var confirm = false
    @State private var busy = false
    @State private var error = ""
    @State private var confirmErase = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("Danger zone", theme)
            if !confirm {
                Button("Delete account on this relay…") { confirm = true }
                    .buttonStyle(.bordered)
                    .tint(.red)
            } else {
                HStack {
                    Button(busy ? "Deleting…" : "Delete the account for real") {
                        Task {
                            busy = true; error = ""
                            do { try await model.deleteAccount() }
                            catch let err { self.error = err.localizedDescription }
                            busy = false
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(busy)
                    Button("Cancel") { confirm = false }.disabled(busy)
                }
                note("This erases the account on the relay: the address, its directory entry, every queued letter, and the attachment storage. The address becomes free for anyone to register. Letters already delivered to your other devices stay there. This cannot be undone.", theme)
                if !error.isEmpty { Text(error).font(.caption).foregroundColor(.red) }
            }
            Divider().background(theme.secondary.opacity(0.3))
            VStack(alignment: .leading, spacing: 8) {
                Text("Erase this device").font(.headline).foregroundColor(theme.text)
                note("Deletes every key, relay, contact and letter stored on this Mac. The account on the relay is untouched — other devices keep working. Without a backup, this device's copy can't be recovered.", theme)
                if !confirmErase {
                    Button("Erase everything on this device…") { confirmErase = true }
                        .buttonStyle(.bordered)
                        .tint(.red)
                } else {
                    HStack {
                        Button("Erase everything on this device") {
                            confirmErase = false
                            model.eraseThisDevice()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        Button("Cancel") { confirmErase = false }
                    }
                }
            }
        }
    }
}

// MARK: - Stickers & emoji

struct StickersPane: View {
    let model: AppModel
    let theme: Theme
    @State private var packName = ""
    @State private var role = "sticker"
    @State private var picked: [URL] = []
    @State private var busy = false
    @State private var error = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("Stickers & emoji", theme)
            note("A pack is a named set of small images. Stickers ride ordinary encrypted letters; sharing a pack sends the whole set in one letter.", theme)
            if model.vault.packs.isEmpty {
                Text("No packs yet.").font(.callout).foregroundColor(theme.secondary)
            } else {
                ForEach(model.vault.packs, id: \.id) { pack in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(pack.name).font(.callout).foregroundColor(theme.text)
                            Text("\(pack.items.count) \(pack.items.count == 1 ? "item" : "items") · \(pack.own ? "yours" : "imported")")
                                .font(.caption).foregroundColor(theme.secondary)
                        }
                        Spacer()
                        Button("Delete") { Packs.delete(model, packId: pack.id) }
                            .buttonStyle(.bordered)
                    }
                    .padding(10)
                    .background(theme.field)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
            Divider().background(theme.secondary.opacity(0.3))
            Text("Create a pack").font(.headline).foregroundColor(theme.text)
            HStack(spacing: 8) {
                TextField("Pack name", text: $packName)
                    .textFieldStyle(.plain)
                    .foregroundColor(theme.text)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(theme.field)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                Picker("", selection: $role) {
                    Text("Stickers").tag("sticker")
                    Text("Emoji").tag("emoji")
                }
                .frame(width: 120)
                .labelsHidden()
                Button(picked.isEmpty ? "Choose images" : "\(picked.count) image\(picked.count == 1 ? "" : "s")") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = true
                    panel.allowsMultipleSelection = true
                    panel.allowedContentTypes = [.image]
                    if panel.runModal() == .OK { picked = panel.urls }
                }
                .buttonStyle(.bordered)
                Button(busy ? "Creating…" : "Create pack") {
                    Task { await create() }
                }
                .buttonStyle(.borderedProminent).tint(theme.accent)
                .disabled(busy || packName.trimmingCharacters(in: .whitespaces).isEmpty || picked.isEmpty)
            }
            if !error.isEmpty { Text(error).font(.caption).foregroundColor(.red) }
            note("Stickers may be up to 512 KB each, emoji 64 KB. Images stay encrypted; the relay never sees one.", theme)
        }
    }

    private func create() async {
        busy = true; error = ""
        var images: [(String, Data, String)] = []
        for url in picked {
            if let data = try? Data(contentsOf: url) {
                images.append((url.lastPathComponent, data, Attachment.mimeType(for: url)))
            }
        }
        do {
            _ = try await Packs.create(model, name: packName, images: images, role: role)
            packName = ""; picked = []
        } catch let err { self.error = err.localizedDescription }
        busy = false
    }
}
