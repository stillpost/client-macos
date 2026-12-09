// SPT/1.1 §13 DNS relay discovery. Two TXT records bind an identity host
// to a relay endpoint and back again; the lookup rides DNS-over-HTTPS (a
// public JSON resolver is untrusted routing exactly like the OS
// resolver), the parsing is the core's, and every claimed fact is
// re-verified against the root-signed descriptor. Any failure degrades
// to plain 1.0 behaviour: the typed host is both identity and endpoint.

import Foundation
import SPCore

struct Discovered {
    var url: String
    var host: String
    var root: String?
    var label: String?
}

enum Discovery {
    static let resolvers = [
        "https://cloudflare-dns.com/dns-query",
        "https://dns.google/resolve",
    ]

    /// TXT answers for `_spt1.<name>`, one string per record (chunks
    /// joined), or [] on any failure.
    static func txtRecords(_ name: String) async -> [String] {
        for base in resolvers {
            guard var parts = URLComponents(string: base) else { continue }
            parts.queryItems = [URLQueryItem(name: "name", value: name), URLQueryItem(name: "type", value: "TXT")]
            var req = URLRequest(url: parts.url!)
            req.setValue("application/dns-json", forHTTPHeaderField: "accept")
            req.timeoutInterval = 8
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                guard (resp as? HTTPURLResponse)?.statusCode == 200 else { continue }
                guard let j = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      j["Status"] as? Int == 0,
                      let answers = j["Answer"] as? [[String: Any]] else { continue }
                var out: [String] = []
                for a in answers where (a["type"] as? Int) == 16 {
                    // A TXT answer is one or more quoted 255-octet strings.
                    let raw = a["data"] as? String ?? ""
                    let chunks = raw.components(separatedBy: "\" \"")
                        .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
                    out.append(chunks.joined())
                }
                if !out.isEmpty { return out }
            } catch {
                /* the next resolver tries */
            }
        }
        return []
    }

    /// The §13.2 lookup walk. Never throws for absent, malformed, or
    /// unreachable DNS: that is the 1.0 fallback. DISCOVERY_MISMATCH
    /// errors propagate — disagreement between the two records is a
    /// misconfiguration at best.
    static func discover(_ input: String) async throws -> Discovered {
        let base = RelayTransport.normalizeUrl(input)
        guard let u = URL(string: base), let host = u.host, !host.isEmpty else {
            return Discovered(url: base, host: input.trimmingCharacters(in: .whitespaces), root: nil, label: nil)
        }
        let fallback = Discovered(url: base, host: host, root: nil, label: nil)
        let records = await txtRecords("_spt1.\(host)")
        if records.isEmpty { return fallback }
        guard let rec = try parse(records) else { return fallback }

        if let endpoint = rec.endpoint {
            // Forward: the typed host is the identity domain; the reverse
            // record must name it back.
            guard let eu = URL(string: endpoint), let eHost = eu.host else { return fallback }
            let back = try await reverseCheck(endpointHost: eHost, identity: host, root: rec.root)
            if let back {
                return Discovered(url: endpoint, host: host, root: rec.root, label: back)
            }
            // A missing reverse record is tolerated; the forward record
            // alone still routes.
            return Discovered(url: endpoint, host: host, root: rec.root, label: nil)
        }
        if let serves = rec.serves {
            // Reverse: the typed host is an endpoint; the identity domain
            // is what it serves — never user@<endpoint>.
            let forward = try await forwardCheck(identity: serves, endpointHost: host, root: rec.root)
            if let fURL = forward {
                return Discovered(url: fURL, host: serves, root: rec.root, label: rec.label)
            }
            // The forward record is required here (§13.2 step 3): without
            // the identity domain's own record, anyone could claim to
            // serve it.
            throw RelayError.transport("\(host) says it serves \(serves), but \(serves) does not publish a matching record. Refusing to use it under that address.")
        }
        return fallback
    }

    /// The record parser, run in the core so both implementations share
    /// it and the conformance vectors.
    static func parse(_ records: [String]) throws -> (root: String, endpoint: String?, serves: String?, label: String?)? {
        let out = try Core.callObject("discovery_parse", ["records": records])
        if out is NSNull { return nil }
        guard let d = out as? [String: Any], let root = d["root"] as? String else { return nil }
        return (root, d["endpoint"] as? String, d["serves"] as? String, d["label"] as? String)
    }

    private static func reverseCheck(endpointHost: String, identity: String, root: String) async throws -> String? {
        let records = await txtRecords("_spt1.\(endpointHost)")
        if records.isEmpty { return nil }
        guard let rec = try parse(records) else { return nil }
        guard rec.serves == identity, rec.root == root else {
            throw RelayError.transport("\(endpointHost)'s discovery record does not match \(identity)'s. The relay's DNS is misconfigured or untrustworthy.")
        }
        return rec.label
    }

    private static func forwardCheck(identity: String, endpointHost: String, root: String) async throws -> String? {
        let records = await txtRecords("_spt1.\(identity)")
        if records.isEmpty { return nil }
        guard let rec = try parse(records) else { return nil }
        guard let endpoint = rec.endpoint, let u = URL(string: endpoint), u.host == endpointHost, rec.root == root else {
            throw RelayError.transport("\(identity)'s discovery record does not match \(endpointHost)'s. The relay's DNS is misconfigured or untrustworthy.")
        }
        return endpoint
    }
}
