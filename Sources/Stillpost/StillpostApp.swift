// Stillpost for macOS. The SwiftUI scene wires the WhatsApp-shaped
// shell; the model and the core do the rest.

import SwiftUI
import SPCore

let appModel = AppModel()

struct StillpostApp: App {
    var body: some Scene {
        WindowGroup("Stillpost") {
            RootView(model: appModel)
                .frame(minWidth: 760, minHeight: 520)
        }
        .defaultSize(width: 1180, height: 780)
    }
}

extension String {
    /// Fingerprint layout: groups of four, six per row.
    func grouped() -> String {
        var out: [String] = []
        var i = startIndex
        while i < endIndex {
            let j = index(i, offsetBy: 4, limitedBy: endIndex) ?? endIndex
            out.append(String(self[i..<j]))
            i = j
        }
        var lines: [String] = []
        for k in stride(from: 0, to: out.count, by: 6) {
            lines.append(out[k..<min(k + 6, out.count)].joined(separator: " "))
        }
        return lines.joined(separator: "\n")
    }
}
