// The call screen (§16): one overlay over the whole window. It shows
// what the phase demands - the ring with its decision, the connecting
// state, the live call with mute and duration, and why a call ended.

import SwiftUI

struct CallOverlay: View {
    @ObservedObject var calls: CallModel
    let theme: Theme

    var body: some View {
        if calls.phase != .idle {
            ZStack {
                theme.chatBg.ignoresSafeArea()
                VStack(spacing: 18) {
                    Circle()
                        .fill(theme.accent.opacity(0.25))
                        .frame(width: 72, height: 72)
                        .overlay(Text(String(calls.contactName.prefix(1)).uppercased())
                            .font(.system(size: 26, weight: .semibold)).foregroundColor(theme.accent))
                    Text(calls.contactName)
                        .font(.title2.weight(.semibold))
                        .foregroundColor(theme.text)
                    switch calls.phase {
                    case .idle:
                        EmptyView()
                    case .calling:
                        Label("Calling…", systemImage: "phone.wave.left.fill")
                            .font(.callout).foregroundColor(theme.secondary)
                    case .ringing:
                        Text("Incoming call").font(.callout).foregroundColor(theme.secondary)
                    case .connecting:
                        Text("Connecting…").font(.callout).foregroundColor(theme.secondary)
                    case .connected:
                        Text(formatDuration(calls.seconds))
                            .font(.callout.weight(.medium))
                            .foregroundColor(theme.secondary)
                        if calls.peerMuted {
                            Label("They are muted", systemImage: "mic.slash.fill")
                                .font(.caption).foregroundColor(theme.secondary.opacity(0.7))
                        }
                    case let .ended(reason):
                        if !reason.isEmpty {
                            Text(reason).font(.callout).foregroundColor(theme.secondary)
                        }
                    }

                    Spacer().frame(height: 8)

                    switch calls.phase {
                    case .ringing:
                        HStack(spacing: 26) {
                            roundButton("phone.down.fill", "Decline", theme, color: .red) { calls.decline() }
                            roundButton("phone.fill", "Answer", theme, color: theme.accent) { calls.accept(video: false) }
                            if calls.video {
                                roundButton("video.fill", "Answer with video", theme, color: theme.accent) { calls.accept(video: true) }
                            }
                        }
                    case .calling, .connecting, .connected:
                        HStack(spacing: 26) {
                            roundButton(calls.muted ? "mic.slash.fill" : "mic.fill",
                                        calls.muted ? "Unmute" : "Mute", theme,
                                        active: calls.muted) { calls.toggleMute() }
                            roundButton("phone.down.fill", "End call", theme, color: .red) { calls.hangup() }
                        }
                    case .idle, .ended:
                        EmptyView()
                    }
                }
                .padding(30)
            }
            .transition(.opacity)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Call")
        }
    }

    private func formatDuration(_ s: Int) -> String {
        String(format: "%d:%02d", s / 60, s % 60)
    }

    private func roundButton(_ icon: String, _ label: String, _ theme: Theme, color: Color? = nil, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 19, weight: .medium))
                    .foregroundColor(color ?? (active ? theme.accent : theme.text))
                    .frame(width: 56, height: 56)
                    .background(Circle().fill((active ? theme.accent.opacity(0.18) : theme.header)))
                Text(label).font(.caption).foregroundColor(theme.secondary)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}
