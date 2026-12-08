import SwiftUI

/// Client-side Markdown for letters, ported from the web's markdown.ts
/// subset. Letters stay plain text on the wire; this is presentation only.
///
/// Safety rules, mirrored from the web:
/// - raw HTML is never interpreted - angle brackets render as text;
/// - no images: an image reference would fetch a remote resource, so it
///   renders as a plain link instead;
/// - links only for http(s) and mailto, and only when clicked.
struct MarkdownText: View {
    let text: String
    let theme: Theme
    var size: CGFloat = 13

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .code(let lang, let lines):
                    VStack(alignment: .leading, spacing: 0) {
                        if !lang.isEmpty {
                            Text(lang).font(.system(size: 10, design: .monospaced))
                                .foregroundColor(theme.secondary)
                                .padding(.horizontal, 10).padding(.top, 6)
                        }
                        Text(lines.joined(separator: "\n"))
                            .font(.system(size: size - 1, design: .monospaced))
                            .foregroundColor(theme.text)
                            .textSelection(.enabled)
                            .padding(10)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(theme.header)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                case .quote(let lines):
                    HStack(alignment: .top, spacing: 8) {
                        RoundedRectangle(cornerRadius: 2).fill(theme.accent.opacity(0.6)).frame(width: 3)
                        Text(inline(lines.joined(separator: "\n")))
                            .foregroundColor(theme.secondary)
                    }
                case .list(let items):
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(item.marker).foregroundColor(theme.secondary)
                                Text(inline(item.text))
                            }
                        }
                    }
                case .heading(let level, let line):
                    Text(inline(line))
                        .font(.system(size: size + CGFloat(3 - min(level, 3)), weight: .semibold))
                        .foregroundColor(theme.text)
                case .paragraph(let line):
                    Text(inline(line))
                }
            }
        }
    }

    enum Block {
        case paragraph(String)
        case code(lang: String, lines: [String])
        case quote(lines: [String])
        case list(items: [(marker: String, text: String)])
        case heading(level: Int, line: String)
    }

    private var blocks: [Block] {
        var out: [Block] = []
        let lines = text.components(separatedBy: "\n")
        var i = 0
        while i < lines.count {
            let line = lines[i]
            if line.hasPrefix("```") {
                let lang = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var body: [String] = []
                i += 1
                while i < lines.count, !lines[i].hasPrefix("```") {
                    body.append(lines[i])
                    i += 1
                }
                i += 1 // closing fence
                out.append(.code(lang: lang, lines: body))
                continue
            }
            if line.hasPrefix("> ") || line == ">" {
                var body: [String] = []
                while i < lines.count, lines[i].hasPrefix(">") {
                    body.append(lines[i].hasPrefix("> ") ? String(lines[i].dropFirst(2)) : String(lines[i].dropFirst()))
                    i += 1
                }
                out.append(.quote(lines: body))
                continue
            }
            if let level = headingLevel(line) {
                out.append(.heading(level: level, line: String(line.dropFirst(level + 1))))
                i += 1
                continue
            }
            if isListItem(line) {
                var items: [(String, String)] = []
                while i < lines.count, isListItem(lines[i]) {
                    let l = lines[i]
                    let marker: String
                    if l.hasPrefix("- ") || l.hasPrefix("* ") {
                        marker = "•"
                    } else if let n = orderedNumber(l) {
                        marker = "\(n)."
                    } else {
                        marker = "•"
                    }
                    let text = orderedNumber(l) != nil ? String(l.dropFirst(3)) : String(l.dropFirst(2))
                    items.append((marker, text))
                    i += 1
                }
                out.append(.list(items: items))
                continue
            }
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                i += 1
                continue
            }
            out.append(.paragraph(line))
            i += 1
        }
        return out
    }

    private func headingLevel(_ line: String) -> Int? {
        guard line.hasPrefix("#") else { return nil }
        var n = 0
        for ch in line { if ch == "#" { n += 1 } else { break } }
        guard n <= 3, line.count > n, line[line.index(line.startIndex, offsetBy: n)] == " " else { return nil }
        return n
    }

    private func isListItem(_ line: String) -> Bool {
        line.hasPrefix("- ") || line.hasPrefix("* ") || orderedNumber(line) != nil
    }

    private func orderedNumber(_ line: String) -> Int? {
        guard let dot = line.firstIndex(of: "."), dot == line.index(line.startIndex, offsetBy: 1),
              let n = Int(line.prefix(1)), line.count > 2 else { return nil }
        return n
    }

    /// Inline styling: bold, italic, inline code, links. Built into an
    /// AttributedString so nothing is ever interpreted as HTML.
    private func inline(_ s: String) -> AttributedString {
        var out = AttributedString()
        var rest = Substring(s)
        while !rest.isEmpty {
            // inline code wins first: nothing inside is styled further
            if let r = rest.range(of: "`") {
                if let r2 = rest[r.upperBound...].range(of: "`") {
                    out += AttributedString(String(rest[..<r.lowerBound]))
                    var code = AttributedString(String(rest[r.upperBound..<r2.lowerBound]))
                    code.font = .system(size: size - 1, design: .monospaced)
                    code.foregroundColor = theme.accent
                    out += code
                    rest = rest[r2.upperBound...]
                    continue
                }
            }
            if let r = rest.range(of: "**"),
               let r2 = rest[r.upperBound...].range(of: "**"), r2.lowerBound > r.upperBound {
                out += AttributedString(String(rest[..<r.lowerBound]))
                var bold = AttributedString(String(rest[r.upperBound..<r2.lowerBound]))
                bold.font = .system(size: size, weight: .semibold)
                out += bold
                rest = rest[r2.upperBound...]
                continue
            }
            if let r = rest.range(of: "*"),
               let r2 = rest[r.upperBound...].range(of: "*"), r2.lowerBound > r.upperBound {
                out += AttributedString(String(rest[..<r.lowerBound]))
                var ital = AttributedString(String(rest[r.upperBound..<r2.lowerBound]))
                ital.font = .system(size: size).italic()
                out += ital
                rest = rest[r2.upperBound...]
                continue
            }
            if let r = rest.range(of: "[") {
                if let close = rest[r.upperBound...].range(of: "]("),
                   let close2 = rest[close.upperBound...].range(of: ")") {
                    let label = String(rest[r.upperBound..<close.lowerBound])
                    let url = String(rest[close.upperBound..<close2.lowerBound])
                    if let u = safeURL(url) {
                        out += AttributedString(String(rest[..<r.lowerBound]))
                        var link = AttributedString(label.isEmpty ? url : label)
                        link.link = u
                        link.foregroundColor = theme.accent
                        link.underlineStyle = .single
                        out += link
                        rest = rest[close2.upperBound...]
                        continue
                    }
                }
            }
            // plain run up to the next potential marker
            var end = rest.endIndex
            for marker in ["`", "*", "["] {
                if let r = rest.range(of: marker), r.lowerBound < end { end = r.lowerBound }
            }
            out += AttributedString(String(rest[..<end]))
            rest = rest[end...]
        }
        return out
    }

    /// http(s) and mailto only, like the web. Everything else renders as
    /// plain text.
    private func safeURL(_ s: String) -> URL? {
        let lower = s.lowercased()
        guard lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("mailto:") else { return nil }
        return URL(string: s)
    }
}
