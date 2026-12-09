import SwiftUI

// Descriptor badges (SPECIFICATION-1.1 §2.4): what the relay ADVERTISES
// versus what this client USES, both in registry terms only. The
// advertisement is version groups — SPT/1, then SPT/1.1 when the
// descriptor carries capability codes (the capability framework is a 1.1
// feature, so its codes group under SPT/1.1) — each holding its
// capability chips, revealed by clicking the group. Greyed out =
// advertised but not used by this client.

enum ProtocolRegistry {
    static let wireID = "SPT/1"

    /// Capability codes assigned by SPECIFICATION-1.1 §2.1 (Appendix A.6).
    static let names: [Int: String] = [
        1: "NOTE_TO_SELF_SYNC",
        2: "DEVICE_REVOCATION",
        3: "PRIMARY_RELAY",
    ]

    /// Capability codes this client implements (§2.3). Grows as slices
    /// land; 3 (PRIMARY_RELAY) rode in with the §9 publish/parse work.
    static let clientCapabilities: [Int] = [1, 2, 3]

    /// The minor versions whose additions ride capability codes. A future
    /// SPT/2 joins only when the wire defines how a relay declares it.
    static let minorVersions = ["SPT/1.1"]

    static func name(_ code: Int) -> String {
        names[code] ?? "capability \(code)"
    }

    /// One capability chip inside a version group.
    struct CapabilityChip: Identifiable {
        let id: Int // the code
        let name: String
        let used: Bool
    }

    /// One version-level badge.
    struct GroupChip: Identifiable {
        let id: Int // index for ForEach stability
        let name: String
        let used: Bool
        let capabilities: [CapabilityChip]
    }

    /// The badge model for a relay's descriptor: version groups in
    /// registry order, each with the advertised capabilities nested.
    static func badgeGroups(_ caps: [Int]?) -> [GroupChip] {
        var groups = [GroupChip(id: 0, name: wireID, used: true, capabilities: [])]
        let codes = caps ?? []
        guard !codes.isEmpty else { return groups }
        for (i, minor) in minorVersions.enumerated() {
            // Today only the 1.1 framework exists; when more minor
            // versions carry capabilities, filter codes by the version
            // that assigned them.
            groups.append(GroupChip(
                id: i + 1,
                name: minor,
                used: true,
                capabilities: codes.enumerated().map { j, code in
                    CapabilityChip(id: j, name: name(code), used: clientCapabilities.contains(code))
                }
            ))
        }
        return groups
    }
}

/// The badge row: version groups as formal tokens; a green check marks
/// what this client uses, a greyed cross what it does not; a group with
/// capabilities expands on click to show them.
struct ProtocolBadges: View {
    let capabilities: [Int]?
    let theme: Theme

    @State private var open: Set<Int> = []

    var body: some View {
        // Badges are short formal tokens; a wrapping HStack clone keeps
        // the row single-height in practice while staying safe on narrow panes.
        ScrollView(.horizontal, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(ProtocolRegistry.badgeGroups(capabilities)) { group in
                    HStack(spacing: 6) {
                        chip(name: group.name, used: group.used, expandable: !group.capabilities.isEmpty, expanded: open.contains(group.id)) {
                            if !group.capabilities.isEmpty {
                                withAnimation(.easeOut(duration: 0.12)) {
                                    if open.contains(group.id) { open.remove(group.id) } else { open.insert(group.id) }
                                }
                            }
                        }
                        if open.contains(group.id) {
                            ForEach(group.capabilities) { c in
                                chip(name: c.name, used: c.used, expandable: false, expanded: false, action: {})
                            }
                        }
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func chip(name: String, used: Bool, expandable: Bool, expanded: Bool, action: @escaping () -> Void) -> some View {
        HStack(spacing: 4) {
            Image(systemName: used ? "checkmark" : "xmark")
                .font(.system(size: 8, weight: .bold))
                .foregroundColor(used ? .green : theme.secondary)
            Text(name)
                .font(.caption.monospaced())
                .foregroundColor(used ? theme.text : theme.secondary)
            if expandable {
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .medium))
                    .foregroundColor(theme.secondary.opacity(0.7))
                    .rotationEffect(.degrees(expanded ? 180 : 0))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .background(
            Capsule().stroke(
                used ? Color.green.opacity(0.45) : theme.secondary.opacity(0.3),
                lineWidth: 1,
            )
        )
        .modifier(ChipAction(expandable: expandable, action: action))
    }
}

/// Buttons swallow vertical space awkwardly inside capsules; a plain
/// tap target keeps the chip's exact look.
private struct ChipAction: ViewModifier {
    let expandable: Bool
    let action: () -> Void
    func body(content: Content) -> some View {
        if expandable {
            content.onTapGesture(perform: action)
        } else {
            content
        }
    }
}
