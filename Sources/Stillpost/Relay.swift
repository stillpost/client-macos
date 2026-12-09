// Relay transport for the macOS client. The wire contract is the web
// client's, exactly: descriptors are fetched, control envelopes are built
// and verified by the core, HTTP status only signals transport failure
// (§9.8). Live delivery is one WebSocket per relay; every frame an
// envelope (§15.6).

import Foundation
import SPCore

struct RelayInfo: Codable {
    let server_id: String
    let root_fingerprint: String
    let service_signing_spki: String
    let service_encryption_spki: String
    let base_url: String
    let sequence: Int
    let expires_at: Int
    let descriptor: String
    let vapid_public_key: String?
    /// Major protocol version the relay speaks (descriptor label 0).
    /// Endpoints derive from it: /v1/control, /v2/control, ...
    let version: Int?
    /// Optional relay services (descriptor label 12): uint64 codes,
    /// 1..63 spec-fixed. Empty when the relay offers none.
    let capabilities: [Int]?

    /// The endpoint namespace for this relay's protocol version, defaulting
    /// to /v1 for relays pinned before descriptors carried a version.
    var apiVersion: Int { max(1, version ?? 1) }
}

struct Relay: Codable {
    let id: String
    /// Mutable: re-trusting the same relay (same pinned id) refreshes the
    /// endpoint and identity host instead of appending a duplicate record.
    var url: String
    var host: String
    var info: RelayInfo
    var account: Account?
    /// §2.2 descriptor refresh: last successful re-fetch (unix seconds).
    var descriptorCheckedAt: Int?
    /// Set when a re-fetched descriptor presented a different server id —
    /// a broken pin. The relay is refused until the user re-adds it.
    var brokenPin: String?
    var isBroken: Bool { brokenPin != nil }
    /// SPT/1.1 §12.1: the relay's stream resume token, opaque; carried on
    /// the next reconnect. Stale tokens are harmless (degrade-never-error).
    var resumeToken: String?
    /// SPT/1.1 §12.2: transfer-storage usage probed via QUOTA_GET;
    /// nil until a successful probe.
    var quota: QuotaUsage?
}

/// SPT/1.1 §12.2: the QUOTA_GET answer. quota == 0 means unlimited.
struct QuotaUsage: Codable {
    var used: Int
    var quota: Int
}

/// A published avatar reference: the bytes live on the relay, keyed by
/// their digest (§31.4).
struct AvatarRef: Codable {
    let media_type: String
    let digest: String
    let length: Int
}

/// The contact's designated relay, from the signed `relay.primary`
/// profile key (SPECIFICATION-1.1 §9). Advisory only.
struct PrimaryRelayRef: Codable, Equatable {
    let serverId: String
    let host: String
}

struct Account: Codable {
    let username: String
    var prekeys: [Prekey]
    /// SPT/1.1 §7.4: rotated-out last-resort prekeys, kept only until
    /// letters sealed to them could no longer arrive (MESSAGE_TTL).
    var retired: [Prekey]?
    let createdAt: Int
    /// This account's current manifest COSE (hex), kept for the SPT/1.1
    /// §6.2 refresh cadence; updated on every MANIFEST_UPDATE.
    var manifest: String?
    /// Watermark for device mirror backfill (§15.9): the last sync-req
    /// asked siblings for everything after this point.
    var mirrorSince: Int?
    /// SPT/1.1 §8: the last generation stored in this account's sync slot;
    /// the next write is this + 1.
    var syncGen: Int?
    /// The account's published profile on THIS relay, adopted from the
    /// directory (sequence-gated, §31): whichever device published last
    /// wins, and every device converges on the sweep. Per-relay, because
    /// the profile is published to and held by that relay.
    var profile: [String: String]?
    var profileSequence: Int?
    /// The published avatar's reference and its bytes, once downloaded
    /// (the digest is verified before the bytes are shown).
    var avatar: AvatarRef?
    var avatarData: Data?
}

struct Prekey: Codable, Equatable {
    let seed: String
    let ski: String
    let expires_at: Int
    /// SPT/1.1 §7.1: the flagged reusable last-resort prekey. One per
    /// device, rotated every 24 hours; never consumed on open.
    var last_resort: Bool?
    /// §7.4: set when a rotated-out flagged key moved aside; its private
    /// half is kept for the letters' retention window, then dropped.
    var dropped_at: Int?
}

struct Identity: Codable {
    let root_seed: String
    let sign_seed: String
    let enc_seed: String
    let device_id: String
    let account_id: String
    let root_spki: String
    let signing_spki: String
    let encryption_spki: String
}

enum RelayError: Error, LocalizedError {
    case unreachable(String)
    case transport(String)
    case status(String, String)
    /// A refused control op whose body carries structured detail
    /// (SPT/1.1 §8.7: the REGISTER tombstone refusal discloses the
    /// minimum acceptable manifest epoch).
    case statusDetail(String, [String: Any])

    var errorDescription: String? {
        switch self {
        case let .unreachable(m): return m
        case let .transport(m): return m
        case let .status(name, m): return m.isEmpty ? name : m
        case let .statusDetail(name, _): return name
        }
    }
}

enum RelayTransport {
    /// Plain GET returning the body, or empty Data on any failure or
    /// non-200 (used for the descriptor bootstrap's fallback probing).
    static func getBytes(_ urlString: String) async throws -> Data {
        guard let url = URL(string: urlString) else { return Data() }
        do {
            let (data, resp) = try await URLSession.shared.data(from: url)
            return (resp as? HTTPURLResponse)?.statusCode == 200 ? data : Data()
        } catch {
            return Data()
        }
    }

    /// Raw binary POST to the control endpoint (attachment transfers):
    /// opaque sealed envelopes, never readable by the relay.
    static func postRaw(_ url: String, _ info: RelayInfo?, _ data: Data) async throws -> Data {
        guard let endpoint = URL(string: url + "/v\(info?.apiVersion ?? 1)/control") else { throw RelayError.unreachable("Bad relay URL.") }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        req.timeoutInterval = 60
        let (respData, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            throw RelayError.transport("The relay rejected the transfer.")
        }
        return respData
    }

    /// Normalizes "relay.example.org" into a base URL, localhost plain.
    static func normalizeUrl(_ input: String) -> String {
        var s = input.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !s.hasPrefix("http://") && !s.hasPrefix("https://") {
            let local = s.lowercased().hasPrefix("localhost") || s.lowercased().hasPrefix("127.")
                || s.lowercased().hasPrefix("[::1]")
            s = (local ? "http://" : "https://") + s
        }
        return URL(string: s)!.absoluteString
    }

    static func fetchDescriptor(_ baseUrl: String) async throws -> (url: String, info: RelayInfo, host: String) {
        // Bootstrap: the unversioned path works on every relay regardless of
        // which major versions it serves; the descriptor's own version field
        // (label 0) then says which endpoint namespace to talk. Older relays
        // answer only on /v1/descriptor.
        var data = try await getBytes(baseUrl + "/descriptor")
        if data.isEmpty { data = try await getBytes(baseUrl + "/v1/descriptor") }
        guard !data.isEmpty else {
            throw RelayError.unreachable("\(baseUrl) did not answer with a relay descriptor.")
        }
        let descriptor = data.map { String(format: "%02x", $0) }.joined()
        let info = try Core.callObject("verify_descriptor", ["descriptor": descriptor, "now": Int(Date().timeIntervalSince1970)])
        let decoded = try JSONDecoder().decode(RelayInfo.self, from: JSONSerialization.data(withJSONObject: info))
        // The address host includes the port when present (JS URL.host
        // semantics, which the wire's address format follows): 127.0.0.1:8443,
        // not 127.0.0.1.
        let parsed = URL(string: decoded.base_url)!
        let host = parsed.port.map { "\(parsed.host ?? baseUrl):\($0)" } ?? parsed.host ?? baseUrl
        return (baseUrl, decoded, host)
    }

    /// One control operation: build the envelope in the core, POST it,
    /// have the core verify the response. Returns the body object.
    /// Control as an unregistered device: the fresh device-key dict a
    /// pairing flow holds (no account fields yet). The web passes the
    /// same object straight through; decoding it as a full Identity
    /// fails on missing root_seed/account_id.
    static func controlDevice(_ device: [String: Any], _ info: RelayInfo, _ base: String, _ op: Int,
                              _ body: [String: Any] = [:]) async throws -> [String: Any] {
                try await controlRaw(device, info, base, op, body)
    }

    static func control(_ identity: Identity, _ info: RelayInfo, _ base: String, _ op: Int,
                        _ body: [String: Any] = [:]) async throws -> [String: Any] {
        try await controlRaw(JSONValue.of(identity), info, base, op, body)
    }

    /// The shared envelope path: build, send, open - identical for a
    /// full identity and a bare device.
    private static func controlRaw(_ identityValue: Any, _ info: RelayInfo, _ base: String, _ op: Int,
                                   _ body: [String: Any]) async throws -> [String: Any] {
        let req = try Core.callObject("control_request", [
            "identity": identityValue,
            "relay": JSONValue.of(info),
            "op": op,
            "body": body,
            "now": Int(Date().timeIntervalSince1970),
        ])
        guard let blob = req["blob"] as? String, let requestId = req["request_id"] as? String,
              let bytes = Data(hex: blob) else {
            throw RelayError.transport("The core could not build a request envelope.")
        }
        guard let url = URL(string: base + "/v\(info.apiVersion)/control") else {
            throw RelayError.unreachable("Bad relay address.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.httpBody = bytes
        let (respData, resp): (Data, URLResponse)
        do {
            (respData, resp) = try await URLSession.shared.data(for: request)
        } catch {
            throw RelayError.unreachable("Couldn't reach \(base) (timed out or unreachable).")
        }
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw RelayError.transport("The relay rejected the request (HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)).")
        }
        let respHex = respData.map { String(format: "%02x", $0) }.joined()
        let out = try Core.callObject("control_response", [
            "identity": identityValue,
            "relay": JSONValue.of(info),
            "op": op,
            "request_id": requestId,
            "blob": respHex,
        ])
        guard let status = out["status"] as? Int else {
            throw RelayError.transport("The relay's answer could not be verified.")
        }
        if status != 0 {
            let name = out["status_name"] as? String ?? "STATUS_\(status)"
            if let body = out["body"] as? [String: Any], !body.isEmpty {
                throw RelayError.statusDetail(name, body)
            }
            throw RelayError.status(name, "")
        }
        return out["body"] as? [String: Any] ?? [:]
    }
}

extension Data {
    init?(hex: String) {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(chars.count / 2)
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 0x30...0x39: return c - 0x30
            case 0x61...0x66: return c - 0x61 + 10
            case 0x41...0x46: return c - 0x41 + 10
            default: return nil
            }
        }
        var i = 0
        while i < chars.count {
            guard let hi = nibble(chars[i]), let lo = nibble(chars[i + 1]) else { return nil }
            bytes.append(hi << 4 | lo)
            i += 2
        }
        self.init(bytes)
    }
}

/// Bridges Swift values into the JSON-shaped dictionaries the core's
/// dispatch expects without stringifying through Data each time.
enum JSONValue {
    static func of<T: Encodable>(_ value: T) -> Any {
        guard let data = try? JSONEncoder().encode(value),
              let obj = try? JSONSerialization.jsonObject(with: data) else { return NSNull() }
        return obj
    }
}
