import SwiftUI

// Descriptor capability codes (SPECIFICATION-1.1 §2.1, Appendix A.6).
// Display is in registry terms only (§2.4): known codes render their
// registry name, unrecognised codes render as `capability <n>` — never an
// invented feature name.

enum ProtocolRegistry {
    static let wireID = "SPT/1"

    /// Capability codes assigned by SPECIFICATION-1.1 §2.1.
    static let names: [Int: String] = [
        1: "NOTE_TO_SELF_SYNC",
        2: "DEVICE_REVOCATION",
        3: "PRIMARY_RELAY",
    ]

    /// Capability codes this client implements. Grows as slices land.
    static let clientCapabilities: [Int] = [1, 2]

    static func name(_ code: Int) -> String {
        names[code] ?? "capability \(code)"
    }

    /// Relay badges: the wire identifier plus each advertised capability.
    static func relayBadges(_ caps: [Int]?) -> [String] {
        [wireID] + (caps ?? []).map(name)
    }

    /// What this client will use on a relay advertising `caps` (§2.4): the
    /// intersection of the client's implemented capabilities and the set
    /// the descriptor advertises. Empty means SPT/1 alone.
    static func clientUses(_ caps: [Int]?) -> String {
        let advertised = Set(caps ?? [])
        let used = clientCapabilities.filter { advertised.contains($0) }
        if used.isEmpty { return wireID }
        return ([wireID] + used.map(name)).joined(separator: " · ")
    }
}

/// The badge row: formal registry terms, monospaced pills.
struct ProtocolBadges: View {
    let capabilities: [Int]?
    var showClient = false
    let theme: Theme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            FlowBadges(badges: ProtocolRegistry.relayBadges(capabilities), theme: theme)
            if showClient {
                Text("This client will use: \(ProtocolRegistry.clientUses(capabilities))")
                    .font(.caption)
                    .foregroundColor(theme.secondary)
            }
        }
    }
}

private struct FlowBadges: View {
    let badges: [String]
    let theme: Theme

    var body: some View {
        // Badges are short formal tokens; a wrapping HStack clone keeps the
        // row single-height in practice while staying safe on narrow panes.
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(badges, id: \.self) { b in
                    Text(b)
                        .font(.caption.monospaced())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Capsule().stroke(theme.secondary.opacity(0.3), lineWidth: 1))
                        .foregroundColor(theme.secondary)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
