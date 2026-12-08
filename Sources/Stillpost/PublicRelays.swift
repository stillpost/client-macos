import Foundation

/// The public relay directory, mirroring the web client's `relays.json`
/// (client-web/public/relays.json). Hardcoded on macOS: onboarding must not
/// depend on a network fetch, and the list is deliberately tiny. Update
/// both files together — when the relay moves hosts (SPT/1.1 DNS
/// discovery), this is one of the two places.
enum PublicRelays {
    struct Entry {
        let name: String
        let host: String
        let note: String
    }

    static let list: [Entry] = [
        Entry(name: "Stillpost", host: "stillpost.dev", note: "Run by the Stillpost project"),
    ]
}
