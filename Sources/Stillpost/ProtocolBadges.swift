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

    /// Capability codes this client implements. Grows as slices land;
    /// 3 (PRIMARY_RELAY) rode in with the §9 publish/parse work.
    static let clientCapabilities: [Int] = [1, 2, 3]

    static func name(_ code: Int) -> String {
        names[code] ?? "capability \(code)"
    }

    /// The badge chips for a relay: the wire identifier plus one chip per
    /// advertised capability, each carrying whether this client implements
    /// it (§2.4 shown as icon and colour, never wording).
    static func badgeChips(_ caps: [Int]?) -> [BadgeChip] {
        var chips = [BadgeChip(id: 0, name: wireID, wire: true, used: true)]
        for (i, c) in (caps ?? []).enumerated() {
            chips.append(BadgeChip(id: i + 1, name: name(c), wire: false, used: clientCapabilities.contains(c)))
        }
        return chips
    }
}

/// One pill in the badge row.
struct BadgeChip: Identifiable {
    let id: Int
    let name: String
    /// The wire identifier itself (no icon).
    let wire: Bool
    /// §2.3: the client implements this capability, so it will use it.
    let used: Bool
}

/// The badge row: formal registry terms, monospaced pills; a green check
/// marks what this client implements, a greyed cross what it does not.
struct ProtocolBadges: View {
    let capabilities: [Int]?
    let theme: Theme

    var body: some View {
        // Badges are short formal tokens; a wrapping HStack clone keeps the
        // row single-height in practice while staying safe on narrow panes.
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(ProtocolRegistry.badgeChips(capabilities)) { chip in
                    HStack(spacing: 4) {
                        // §2.4: the icon marks what this client will use.
                        // The wire identifier is always in use, so it
                        // carries the check too.
                        Image(systemName: chip.used ? "checkmark" : "xmark")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundColor(chip.used ? .green : theme.secondary)
                        Text(chip.name)
                            .font(.caption.monospaced())
                            .foregroundColor(chip.used || chip.wire ? theme.text : theme.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(
                        Capsule().stroke(
                            chip.used ? Color.green.opacity(0.45) : theme.secondary.opacity(0.3),
                            lineWidth: 1,
                        )
                    )
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
