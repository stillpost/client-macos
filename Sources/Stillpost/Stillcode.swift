// Stillcode: the scannable circular code in the Stillpost mark's shape. The
// codec (layout, error correction, camera decoding) is in the Rust core
// (protocol/src/stillcode.rs), the same one the web client uses; this file
// draws it and reads camera frames. Kinds: 1 address ("name@host"),
// 2 pairing link ("host|code"), 5 the same packed (20-byte code + host), 3 raw bytes (identity chips), 4 a 60-digit
// safety code packed into 25 bytes.

import SwiftUI
import SPCore

enum Stillcode {
    static let verifyPrefix = "stillpost:verify:"

    struct Layout {
        let gapHalf: Double, ringR: Double, ringW: Double, dotR: Double, onR: Double, offR: Double
        let tracks: [(r: Double, angles: [Double])]
    }

    static let layout: Layout? = {
        guard let o = try? Core.callObject("stillcode_layout"),
              let tr = o["tracks"] as? [[String: Any]] else { return nil }
        func d(_ k: String) -> Double { (o[k] as? NSNumber)?.doubleValue ?? 0 }
        let tracks = tr.map { t in
            (r: (t["r"] as? NSNumber)?.doubleValue ?? 0,
             angles: (t["angles"] as? [NSNumber] ?? []).map(\.doubleValue))
        }
        return Layout(gapHalf: d("gap_half_deg"), ringR: d("ring_r"), ringW: d("ring_w"),
                      dotR: d("dot_r"), onR: d("cell_on_r"), offR: d("cell_off_r"), tracks: tracks)
    }()

    private static var cache: [String: [String]] = [:]
    private static let lock = NSLock()

    /// One string of '0'/'1' per track, or nil when the data does not fit.
    static func cells(kind: Int, data: Data) -> [String]? {
        let key = "\(kind):\(data.map { String(format: "%02x", $0) }.joined())"
        lock.lock(); defer { lock.unlock() }
        if let hit = cache[key] { return hit }
        guard let o = try? Core.callObject("stillcode_encode", ["kind": kind, "data": data.map { String(format: "%02x", $0) }.joined()]),
              let tracks = o["tracks"] as? [String] else { return nil }
        cache[key] = tracks
        return tracks
    }

    /// The Stillcode twin of a QR text: an address link, a pairing link or a
    /// verify code. Nil when the text is none of those.
    static func payload(for text: String) -> (kind: Int, data: Data)? {
        if text.hasPrefix(verifyPrefix) {
            let digits = String(text.dropFirst(verifyPrefix.count))
            guard digits.count == 60, digits.allSatisfy(\.isNumber), let b = packDigits(digits) else { return nil }
            return (4, Data(b))
        }
        if let m = try? NSRegularExpression(pattern: "^stillpost://pair\\?host=([^&]*)&code=([^&\\s]+)$"),
           let hit = m.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let hr = Range(hit.range(at: 1), in: text), let cr = Range(hit.range(at: 2), in: text) {
            let host = String(text[hr]).removingPercentEncoding ?? String(text[hr])
            let code = String(text[cr]).removingPercentEncoding ?? String(text[cr])
            if let cb = codeBytes(code), host.utf8.count <= 16 { return (5, cb + Data(host.utf8)) }
            return (2, Data("\(host)|\(code)".utf8))
        }
        if text.hasPrefix("stillpost://") { return (1, Data(text.dropFirst("stillpost://".count).utf8)) }
        return nil
    }

    /// The text a decoded code stands for (what its QR twin would carry).
    static func text(kind: Int, data: Data) -> String? {
        switch kind {
        case 1: return "stillpost://" + String(decoding: data, as: UTF8.self)
        case 2:
            let parts = String(decoding: data, as: UTF8.self).split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return nil }
            let enc = { (s: String) in s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s }
            return "stillpost://pair?host=\(enc(parts[0]))&code=\(enc(parts[1]))"
        case 5:
            guard data.count >= 21 else { return nil }
            let host = String(decoding: data.dropFirst(20), as: UTF8.self)
            let enc = host.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? host
            return "stillpost://pair?host=\(enc)&code=\(codeText(data.prefix(20)))"
        case 4:
            guard data.count == 25 else { return nil }
            return verifyPrefix + unpackDigits([UInt8](data))
        default: return nil
        }
    }

    /// Reads a Stillcode out of a greyscale frame.
    static func decode(gray: [UInt8], width: Int, height: Int) -> String? {
        guard let o = try? Core.callObject("stillcode_decode", ["w": width, "h": height, "luma": Data(gray).base64EncodedString()]),
              let kind = (o["kind"] as? NSNumber)?.intValue, let hex = o["data"] as? String else { return nil }
        var bytes = [UInt8]()
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            guard let b = UInt8(hex[i..<j], radix: 16) else { return nil }
            bytes.append(b); i = j
        }
        return text(kind: kind, data: Data(bytes))
    }

    private static let b32 = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    /// A pairing code (32 Crockford base32 characters, dashes optional) as its 20 bytes.
    static func codeBytes(_ code: String) -> Data? {
        let c = code.uppercased().filter { $0 != "-" && !$0.isWhitespace }
            .map { $0 == "O" ? "0" : ($0 == "I" || $0 == "L" ? "1" : $0) }
        guard c.count == 32 else { return nil }
        var acc = 0, bits = 0
        var out = Data()
        for ch in c {
            guard let v = b32.firstIndex(of: ch) else { return nil }
            acc = ((acc << 5) | v) & 0xfff
            bits += 5
            if bits >= 8 { bits -= 8; out.append(UInt8((acc >> bits) & 0xff)) }
        }
        return out.count == 20 ? out : nil
    }

    /// 20 bytes back to the code as shown: eight groups of four.
    static func codeText(_ bytes: Data) -> String {
        var acc = 0, bits = 0
        var s = ""
        for x in bytes {
            acc = ((acc << 8) | Int(x)) & 0xfff
            bits += 8
            while bits >= 5 { bits -= 5; s.append(b32[(acc >> bits) & 31]) }
        }
        return stride(from: 0, to: s.count, by: 4).map { i -> String in
            let a = s.index(s.startIndex, offsetBy: i)
            return String(s[a..<s.index(a, offsetBy: min(4, s.count - i))])
        }.joined(separator: "-")
    }

    // 60 decimal digits <-> 25 big-endian bytes (no bignum needed).
    static func packDigits(_ digits: String) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: 25)
        for ch in digits {
            guard let v = ch.wholeNumberValue else { return nil }
            var carry = v
            for i in stride(from: 24, through: 0, by: -1) {
                let x = Int(out[i]) * 10 + carry
                out[i] = UInt8(x & 0xff); carry = x >> 8
            }
            if carry != 0 { return nil }
        }
        return out
    }

    static func unpackDigits(_ bytes: [UInt8]) -> String {
        var n = bytes
        var digits = [Character]()
        for _ in 0..<60 {
            var rem = 0
            for i in 0..<n.count {
                let x = rem * 256 + Int(n[i])
                n[i] = UInt8(x / 10); rem = x % 10
            }
            digits.append(Character(String(rem)))
        }
        return String(digits.reversed())
    }
}

/// Draws a Stillcode: ring, data cells, centre dot, and the three waves.
struct StillcodeView: View {
    let kind: Int
    let data: Data
    var ring: Color = .primary
    var accent: Color = Color(red: 0x2e/255, green: 0x8b/255, blue: 0x7a/255)
    var size: CGFloat = 200
    var longWaves = true

    var body: some View {
        let right = longWaves ? 1.38 : 1.03
        let box = 1.03 + right
        Canvas { ctx, sz in
            guard let lay = Stillcode.layout, let rows = Stillcode.cells(kind: kind, data: data) else { return }
            let s = sz.height / 2.06
            let c = CGPoint(x: 1.03 * s, y: sz.height / 2)
            func pt(_ r: Double, _ deg: Double) -> CGPoint {
                let a = deg * .pi / 180
                return CGPoint(x: c.x + r * cos(a) * s, y: c.y + r * sin(a) * s)
            }
            let small = size < 56
            for (t, row) in zip(lay.tracks, rows) {
                for (deg, bit) in zip(t.angles, row) {
                    let on = bit == "1"
                    if !on && small { continue }
                    let r = (on ? lay.onR * (small ? 1.5 : 1) : lay.offR) * s
                    let p = pt(t.r, deg)
                    ctx.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)),
                             with: .color(on ? ring : ring.opacity(0.45)))
                }
            }
            var arc = Path()
            var a = lay.gapHalf
            arc.move(to: pt(lay.ringR, a))
            while a < 360 - lay.gapHalf { a += 2; arc.addLine(to: pt(lay.ringR, min(a, 360 - lay.gapHalf))) }
            ctx.stroke(arc, with: .color(ring), style: StrokeStyle(lineWidth: lay.ringW * s, lineCap: .round, lineJoin: .round))
            let dr = lay.dotR * s
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - dr, y: c.y - dr, width: 2 * dr, height: 2 * dr)), with: .color(accent))
            let x2 = longWaves ? 1.32 : 1.0
            for (y, amp) in [(-0.2, 0.06), (0.0, 0.03), (0.2, 0.0)] {
                var p = Path()
                var x = 0.58
                p.move(to: CGPoint(x: c.x + x * s, y: c.y + (y + amp * sin((x - 0.58) * 14)) * s))
                while x < x2 { x += 0.02; p.addLine(to: CGPoint(x: c.x + x * s, y: c.y + (y + amp * sin((x - 0.58) * 14)) * s)) }
                ctx.stroke(p, with: .color(accent), style: StrokeStyle(lineWidth: 0.05 * s, lineCap: .round))
            }
        }
        .frame(width: size * box / 2.06, height: size)
    }
}

/// Everything that is shown to be scanned: a Stillcode by default, a QR on
/// request, and a QR only when the text will not fit a Stillcode.
struct ShareCodeView: View {
    let text: String
    var size: CGFloat = 200
    @AppStorage("sp-code-mode") private var mode = "seal"

    private var payload: (kind: Int, data: Data)? {
        guard let p = Stillcode.payload(for: text), Stillcode.cells(kind: p.kind, data: p.data) != nil else { return nil }
        return p
    }

    var body: some View {
        VStack(spacing: 8) {
            if let p = payload, mode != "qr" {
                StillcodeView(kind: p.kind, data: p.data, ring: Color(red: 0x23/255, green: 0x27/255, blue: 0x46/255), size: size)
                    .padding(12)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 16))
                    .accessibilityLabel("Stillcode")
            } else {
                QRCodeView(text: text, size: size)
            }
            if payload != nil {
                Button(mode == "qr" ? "Show Stillcode instead" : "Show QR instead") { mode = mode == "qr" ? "seal" : "qr" }
                    .buttonStyle(.link)
                    .font(.caption)
            } else {
                Text("Too long for a Stillcode, so this is a QR.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
