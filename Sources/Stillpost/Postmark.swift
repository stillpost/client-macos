import SwiftUI

/// The identity postmark. A postmark is a person or a relay; the app mark is
/// the folded paper. One fixed shape: ring, tick edge, a 3x3 dot field and
/// three cancellation waves. An identity shows up in one of six ink pairs and
/// in its dot pattern, nowhere else. Your own account always gets pair 0, the
/// brand teal.
///
/// Geometry, tick count and dot order match the web's postmark.ts byte for
/// byte. Change both together.
struct PostmarkView: View {
    let id: String
    var size: CGFloat = 40
    var dark: Bool = true
    /// Your own account: always the brand teal pair.
    var isSelf: Bool = false

    private static let lightInks: [Color] = [
        Color(.sRGB, red: 0x1e/255.0, green: 0x66/255.0, blue: 0xf5/255.0, opacity: 1),
        Color(.sRGB, red: 0x17/255.0, green: 0x92/255.0, blue: 0x99/255.0, opacity: 1),
        Color(.sRGB, red: 0xd2/255.0, green: 0x0f/255.0, blue: 0x39/255.0, opacity: 1),
        Color(.sRGB, red: 0x20/255.0, green: 0x9f/255.0, blue: 0xb5/255.0, opacity: 1),
        Color(.sRGB, red: 0xdf/255.0, green: 0x8e/255.0, blue: 0x1d/255.0, opacity: 1),
        Color(.sRGB, red: 0x88/255.0, green: 0x39/255.0, blue: 0xef/255.0, opacity: 1),
    ]
    private static let darkInks: [Color] = [
        Color(.sRGB, red: 0x89/255.0, green: 0xb4/255.0, blue: 0xfa/255.0, opacity: 1),
        Color(.sRGB, red: 0x94/255.0, green: 0xe2/255.0, blue: 0xd5/255.0, opacity: 1),
        Color(.sRGB, red: 0xf3/255.0, green: 0x8b/255.0, blue: 0xa8/255.0, opacity: 1),
        Color(.sRGB, red: 0x74/255.0, green: 0xc7/255.0, blue: 0xec/255.0, opacity: 1),
        Color(.sRGB, red: 0xf9/255.0, green: 0xe2/255.0, blue: 0xaf/255.0, opacity: 1),
        Color(.sRGB, red: 0xcb/255.0, green: 0xa6/255.0, blue: 0xf7/255.0, opacity: 1),
    ]

    /// ring ink, wave ink. Pair 0 is the brand pair.
    private static let pairs: [(Int, Int)] = [(1, 3), (0, 2), (5, 0), (2, 5), (3, 1), (4, 2)]
    private static let dotOrder = [4, 0, 8, 2, 6, 1, 3, 5, 7]

    private var bytes: [UInt8] {
        let chars = Array(id.lowercased())
        var out: [UInt8] = []
        var i = 0
        while i + 1 < chars.count, out.count < 64 {
            if let hi = chars[i].hexValue, let lo = chars[i + 1].hexValue {
                out.append(hi << 4 | lo)
            }
            i += 2
        }
        while out.count < 32 { out.append(0) }
        return out
    }

    private var inks: [Color] { dark ? Self.darkInks : Self.lightInks }
    private var pair: (Int, Int) { Self.pairs[isSelf ? 0 : Int(bytes[0]) % Self.pairs.count] }
    private var ringInk: Color { inks[pair.0] }
    private var waveInk: Color { inks[pair.1] }
    /// Two tick counts, not fifteen. A fixed pitch keeps the family together.
    private var ticks: Int { Int(bytes[6]) % 2 == 0 ? 14 : 18 }
    private var tickAngle: Double { (Double(bytes[2]) / 255) * 360 }
    private var dotSlots: [Int] { Array(Self.dotOrder.prefix(2 + Int(bytes[5]) % 3)) }
    private var wavePhase: Double { (Double(bytes[4]) / 255) * .pi * 2 }

    /// The chip is a Stillcode of the identity's fingerprint prefix, drawn
    /// like the web's (Postmark.svelte): ring and cells in one ink, dot and
    /// waves in the other. Too small to scan; the Stillcode under Settings is
    /// the one to point a camera at.
    private var chipBytes: Data {
        let chars = Array(id.lowercased())
        var out = Data()
        var i = 0
        while i + 1 < chars.count, out.count < 36 {
            if let hi = chars[i].hexValue, let lo = chars[i + 1].hexValue { out.append(hi << 4 | lo) }
            i += 2
        }
        return out.isEmpty ? Data(id.utf8.prefix(36)) : out
    }

    var body: some View {
        StillcodeView(kind: 3, data: chipBytes, ring: ringInk, accent: waveInk, size: size, longWaves: false)
            .accessibilityHidden(true)
    }
}

private extension Character {
    var hexValue: UInt8? {
        guard let s = unicodeScalars.first?.value else { return nil }
        switch s {
        case 0x30...0x39: return UInt8(s - 0x30)
        case 0x61...0x66: return UInt8(s - 0x61 + 10)
        default: return nil
        }
    }
}
