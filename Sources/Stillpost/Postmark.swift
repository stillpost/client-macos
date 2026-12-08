import SwiftUI

/// A cancellation postmark drawn deterministically from an identity's
/// fingerprint — ported from the web's Postmark.svelte. The same account
/// always gets the same mark, and a substituted account looks visibly
/// different. Geometry and ink derivation match the web byte for byte:
/// bytes from hex pairs, two inks (ring + cancellation) from six, ticks
/// 10+(b6%14), waves 3+(b3%3), dots from nine bits of b5/b6.
struct PostmarkView: View {
    let id: String
    var size: CGFloat = 40
    var dark: Bool = true

    private static let lightInks: [Color] = [
        Color(.sRGB, red: 0x89/255.0, green: 0xb4/255.0, blue: 0xfa/255.0, opacity: 1),
        Color(.sRGB, red: 0x94/255.0, green: 0xe2/255.0, blue: 0xd5/255.0, opacity: 1),
        Color(.sRGB, red: 0xf3/255.0, green: 0x8b/255.0, blue: 0xa8/255.0, opacity: 1),
        Color(.sRGB, red: 0x74/255.0, green: 0xc7/255.0, blue: 0xec/255.0, opacity: 1),
        Color(.sRGB, red: 0xf9/255.0, green: 0xe2/255.0, blue: 0xaf/255.0, opacity: 1),
        Color(.sRGB, red: 0xcb/255.0, green: 0xa6/255.0, blue: 0xf7/255.0, opacity: 1),
    ]
    private static let darkInks: [Color] = [
        Color(.sRGB, red: 0x1e/255.0, green: 0x66/255.0, blue: 0xf5/255.0, opacity: 1),
        Color(.sRGB, red: 0x17/255.0, green: 0x92/255.0, blue: 0x99/255.0, opacity: 1),
        Color(.sRGB, red: 0xd2/255.0, green: 0x0f/255.0, blue: 0x39/255.0, opacity: 1),
        Color(.sRGB, red: 0x20/255.0, green: 0x9f/255.0, blue: 0xb5/255.0, opacity: 1),
        Color(.sRGB, red: 0xdf/255.0, green: 0x8e/255.0, blue: 0x1d/255.0, opacity: 1),
        Color(.sRGB, red: 0x88/255.0, green: 0x39/255.0, blue: 0xef/255.0, opacity: 1),
    ]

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
    private var ink: Color { inks[Int(bytes[0]) % inks.count] }
    private var waveInk: Color {
        let i = Int(bytes[0]) % inks.count
        return inks[(i + 1 + (Int(bytes[1]) % (inks.count - 1))) % inks.count]
    }
    private var ticks: Int { 10 + (Int(bytes[6]) % 14) }
    private var tickAngle: Double { (Double(bytes[2]) / 255) * 360 }
    private var waves: Int { 3 + (Int(bytes[3]) % 3) }
    private var freq: Double { Double(2 + (Int(bytes[4]) % 3)) }
    private var dots: [Bool] {
        // Fully explicit: this one-liner tripped the type-checker's time
        // limit under a clean build.
        var out: [Bool] = []
        out.reserveCapacity(9)
        for i: Int in 0..<9 {
            let byte: UInt8 = bytes[5 + (i >> 3)]
            let bit: UInt8 = (byte >> UInt8(i & 7)) & 1
            out.append(bit == 1 || i == 4)
        }
        return out
    }

    var body: some View {
        Canvas { context, canvasSize in
            drawStamp(&context, canvasSize: canvasSize)
        }
        .aspectRatio(1, contentMode: .fit)
        .frame(width: size, height: size)
        .clipShape(size >= 24 ? AnyShape(RoundedRectangle(cornerRadius: size * 0.22)) : AnyShape(Circle()))
        .accessibilityHidden(true)
    }

    /// The whole stamp, extracted from the Canvas closure: the compiler
    /// cannot type-check that body in one expression, and a clean build
    /// (CI) trips the limit even though incremental builds never re-check
    /// it.
    private func drawStamp(_ context: inout GraphicsContext, canvasSize: CGSize) {
        let s = canvasSize.width / 100
        let sheet = Color(nsColor: .windowBackgroundColor)
        // Rounded-square sheet, like the web's clip rect rx=22. At
        // stamp size (under 24pt) the sheet, ticks and waves turn to
        // mud, so small marks draw ring and dots only.
        if size >= 24 {
            let sheetRect = CGRect(x: 0, y: 0, width: 100 * s, height: 100 * s)
            context.fill(Path(roundedRect: sheetRect, cornerRadius: 22 * s), with: .color(sheet))
        }

        if size >= 24 {
            // Wavy cancellation lines: run through the ring and off right.
            let gap = 44 / Double(waves + 1)
            for w in 0..<waves {
                let y0 = 28 + gap * Double(w + 1)
                let amp = 1.6 + Double(Int(bytes[8 + w]) % 4) * 0.7
                let phase = (Double(bytes[12 + w]) / 255) * .pi * 2
                var path = Path()
                var first = true
                var x: Double = 30.0
                while x <= 100 {
                    let y = y0 + sin((x / 100) * .pi * 2 * freq + phase) * amp
                    let p = CGPoint(x: x * s, y: y * s)
                    if first { path.move(to: p); first = false } else { path.addLine(to: p) }
                    x += 2
                }
                context.stroke(path, with: .color(waveInk), style: StrokeStyle(lineWidth: 3 * s, lineCap: .round))
            }
        }

        let center = CGPoint(x: 40 * s, y: 50 * s)
        // Outer ring (sheet-filled so waves pass behind it), inner ring.
        let outer = CGRect(x: center.x - 27 * s, y: center.y - 27 * s, width: 54 * s, height: 54 * s)
        let inner = CGRect(x: center.x - 20 * s, y: center.y - 20 * s, width: 40 * s, height: 40 * s)
        context.stroke(Path(ellipseIn: outer), with: .color(ink), lineWidth: 3.5 * s)
        context.fill(Path(ellipseIn: outer), with: .color(sheet))
        context.stroke(Path(ellipseIn: outer), with: .color(ink), lineWidth: 3.5 * s)
        context.stroke(Path(ellipseIn: inner), with: .color(ink.opacity(0.6)), lineWidth: 1.5 * s)
        // Tick marks around the ring (legible sizes only).
        for i in 0..<(size >= 24 ? ticks : 0) {
            let a = ((tickAngle + (360 / Double(ticks)) * Double(i)) * .pi) / 180
            let p1 = CGPoint(x: center.x + cos(a) * 21.5 * s, y: center.y + sin(a) * 21.5 * s)
            let p2 = CGPoint(x: center.x + cos(a) * 25 * s, y: center.y + sin(a) * 25 * s)
            var line = Path()
            line.move(to: p1)
            line.addLine(to: p2)
            context.stroke(line, with: .color(ink), lineWidth: 1.6 * s)
        }
        // Ink dots inside the ring.
        for (i, on) in dots.enumerated() where on {
            let d = CGRect(x: (33 + CGFloat(i % 3) * 7 - 2.4) * s,
                           y: (43 + CGFloat(i / 3) * 7 - 2.4) * s,
                           width: 4.8 * s, height: 4.8 * s)
            context.fill(Path(ellipseIn: d), with: .color(ink))
        }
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

