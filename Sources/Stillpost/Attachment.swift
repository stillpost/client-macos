import AppKit
import Compression
import Foundation
import SPCore

/// Attachments (§14), ported from the web's attachments.ts. Files are
/// hashed, described, and stored on this device first, then sealed chunk
/// by chunk with the file key and uploaded as opaque ciphertext.
/// Downloads verify every chunk and the whole-file SHA-384 before
/// anything is shown.
enum Attachment {

    static let CHUNK = 1 << 20
    static let TRANSFER_TTL = 7 * 86400
    static let THUMB_MAX = 46 * 1024

    struct Location: Codable {
        let server_id: String
        var transfer_id: String
    }

    /// An attachment on a letter (§14). The manifest holds the file key,
    /// so it lives only inside the encrypted vault; it is persisted as a
    /// JSON string because its shape is the core's, not Swift's.
    struct Ref: Codable {
        var manifestJSON: String
        var locations: [Location] = []
        var kind: String // image | video | audio | voice | file
        var status: String // preparing | uploading | sent | remote | downloading | ready | failed
        var progress: Double = 0
        /// Chunks already uploaded, per relay id (resume).
        var uploaded: [String: Int] = [:]
        var error: String?

        var manifest: [String: Any] {
            (try? JSONSerialization.jsonObject(with: Data(manifestJSON.utf8))) as? [String: Any] ?? [:]
        }
        static func from(manifest: [String: Any]) -> Ref {
            Ref(manifestJSON: String(data: (try? JSONSerialization.data(withJSONObject: manifest)) ?? Data("{}".utf8), encoding: .utf8) ?? "{}",
                kind: manifest["kind"] as? String ?? "file",
                status: "preparing")
        }
        var fileId: String { manifest["file_id"] as? String ?? "" }
        var chunkCount: Int { manifest["chunk_count"] as? Int ?? 0 }
        var digest: String { manifest["digest"] as? String ?? "" }
        var name: String { manifest["name"] as? String ?? "file" }
        var mediaType: String { manifest["media_type"] as? String ?? "application/octet-stream" }
        var size: Int { manifest["size"] as? Int ?? 0 }
        var comp: String? { manifest["comp"] as? String }
    }

    static func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "avif": return "image/avif"
        case "mp4", "mov": return "video/" + (url.pathExtension.lowercased() == "mp4" ? "mp4" : "quicktime")
        case "mp3": return "audio/mpeg"
        case "m4a": return "audio/mp4"
        case "wav": return "audio/wav"
        case "pdf": return "application/pdf"
        case "txt": return "text/plain"
        case "zip": return "application/zip"
        default: return "application/octet-stream"
        }
    }

    static func kindOf(_ type: String, voice: Bool = false) -> String {
        if voice { return "voice" }
        if ["image/png", "image/jpeg", "image/webp", "image/gif", "image/avif"].contains(type) { return "image" }
        if type.hasPrefix("video/") { return "video" }
        if type.hasPrefix("audio/") { return "audio" }
        return "file"
    }

    // MARK: Compression (the web's compress.ts, native)

    enum CompError: Error { case fail }

    /// Raw deflate (Apple's COMPRESSION_ZLIB is the raw stream, which is
    /// exactly deflate-raw on the wire).
    static func deflateRaw(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        var dst = Data(count: data.count + data.count / 2 + 64)
        let cap = dst.count
        let written = dst.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Int in
            data.withUnsafeBytes { (sbp: UnsafeRawBufferPointer) -> Int in
                compression_encode_buffer(raw.bindMemory(to: UInt8.self).baseAddress!, cap, sbp.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { return nil }
        return dst.prefix(written)
    }

    static func inflateRaw(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        // Unknown output size: grow until the decoder says done.
        var dst = Data(count: max(data.count * 4, 1 << 20))
        while true {
            let cap = dst.count
            let n = dst.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Int in
                data.withUnsafeBytes { (sbp: UnsafeRawBufferPointer) -> Int in
                    compression_decode_buffer(raw.bindMemory(to: UInt8.self).baseAddress!, cap, sbp.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, COMPRESSION_ZLIB)
                }
            }
            if n > 0 { return dst.prefix(n) }
            if dst.count > 1 << 30 { return nil }
            dst = Data(count: dst.count * 2)
        }
    }

    static func crc32(_ data: Data) -> UInt32 {
        let table: [UInt32] = (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 { c = (c & 1) == 1 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
            return c
        }
        var crc: UInt32 = 0xFFFFFFFF
        for b in data { crc = table[Int((crc ^ UInt32(b)) & 0xff)] ^ (crc >> 8) }
        return crc ^ 0xFFFFFFFF
    }

    static func adler32(_ data: Data) -> UInt32 {
        var a: UInt32 = 1, b: UInt32 = 0
        for x in data {
            a = (a + UInt32(x)) % 65521
            b = (b + a) % 65521
        }
        return (b << 16) | a
    }

    /// gzip: header + raw deflate + crc32 + size trailer.
    static func gzip(_ data: Data) -> Data? {
        guard let raw = deflateRaw(data) else { return nil }
        var out = Data([0x1f, 0x8b, 0x08, 0, 0, 0, 0, 0, 0, 0xff])
        out.append(raw)
        var crc = crc32(data).littleEndian
        var len = UInt32(data.count).littleEndian
        withUnsafeBytes(of: &crc) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
        return out
    }

    static func gunzip(_ data: Data) -> Data? {
        guard data.count > 18, data.prefix(2) == Data([0x1f, 0x8b]) else { return nil }
        return inflateRaw(data.dropFirst(10).dropLast(8))
    }

    /// zlib stream: 0x78 0x9c + raw deflate + adler32.
    static func zlib(_ data: Data) -> Data? {
        guard let raw = deflateRaw(data) else { return nil }
        var out = Data([0x78, 0x9c])
        out.append(raw)
        var ad = adler32(raw.isEmpty ? data : data).bigEndian
        withUnsafeBytes(of: &ad) { out.append(contentsOf: $0) }
        return out
    }

    static func unzlib(_ data: Data) -> Data? {
        guard data.count > 6, data.prefix(2) == Data([0x78, 0x9c]) else { return nil }
        return inflateRaw(data.dropFirst(2).dropLast(4))
    }

    /// 'auto' picks the smallest of the candidates; anything else is
    /// used as named. nil when nothing gains anything.
    static func compress(_ data: Data, format: String) -> (blob: Data, format: String)? {
        let candidates: [String]
        if format == "auto" { candidates = ["gzip", "deflate", "deflate-raw"] } else { candidates = [format] }
        var best: (Data, String)?
        for f in candidates {
            let blob: Data?
            switch f {
            case "gzip": blob = gzip(data)
            case "deflate": blob = zlib(data)
            case "deflate-raw": blob = deflateRaw(data)
            default: blob = nil
            }
            if let blob, blob.count < data.count, best == nil || blob.count < best!.0.count {
                best = (blob, f)
            }
        }
        return best
    }

    static func decompress(_ data: Data, format: String) -> Data? {
        switch format {
        case "gzip": return gunzip(data)
        case "deflate": return unzlib(data)
        case "deflate-raw": return inflateRaw(data)
        default: return nil
        }
    }

    // MARK: Chunk store (this device, §14.4)

    static func dir(for fileId: String) -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("StillpostAtt").appendingPathComponent(fileId)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static func putChunk(_ fileId: String, _ index: Int, _ bytes: Data) throws {
        try bytes.write(to: dir(for: fileId).appendingPathComponent("\(index)"))
    }

    static func getChunk(_ fileId: String, _ index: Int) -> Data? {
        try? Data(contentsOf: dir(for: fileId).appendingPathComponent("\(index)"))
    }

    static func deleteFile(_ fileId: String) {
        try? FileManager.default.removeItem(at: dir(for: fileId))
    }

    // MARK: Prepare (§14.2)

    /// Hashes the file, builds its manifest, and stores it locally so
    /// uploads can resume. Generic files are compressed before hashing
    /// when the preference asks and the stream gains anything: the
    /// manifest then describes the compressed bytes while name and media
    /// type still describe the original, and label 18 names the format.
    static func prepare(_ data: Data, name: String, type: String, voice: Bool = false, durationMs: Int? = nil) async throws -> Ref {
        let kind = kindOf(type, voice: voice)
        var stored = data
        var comp: String?
        if kind == "file", UserDefaults.standard.string(forKey: "sp-compress") == "on" {
            let format = UserDefaults.standard.string(forKey: "sp-compress-fmt") ?? "auto"
            if let picked = compress(data, format: format) {
                stored = picked.blob
                comp = picked.format
            }
        }
        let digest = try Core.call("sha384", ["data": AppModel.hex(stored)]) as? String ?? ""
        var manifest = try Core.callObject("attachment_new", [
            "size": stored.count,
            "digest": digest,
            "name": name,
            "media_type": type,
            "expires_at": Int(Date().timeIntervalSince1970) + TRANSFER_TTL,
        ])
        manifest["kind"] = kind
        if let durationMs { manifest["duration_ms"] = durationMs }
        if let comp { manifest["comp"] = comp }
        // A small verified preview uses the manifest for images, like
        // the web's describe() — so a bubble can show the picture before
        // any bytes are fetched.
        if kind == "image", let img = NSImage(data: data), let thumb = thumbData(for: img) {
            manifest["thumb"] = AppModel.hex(thumb)
            manifest["thumb_type"] = "image/jpeg"
            manifest["width"] = Int(img.size.width)
            manifest["height"] = Int(img.size.height)
        }
        let count = manifest["chunk_count"] as? Int ?? 0
        for i in 0..<count {
            let start = i * CHUNK
            let end = min(start + CHUNK, stored.count)
            guard start < end || count == 1 else { break }
            try putChunk(manifest["file_id"] as? String ?? "", i, stored[start..<end])
        }
        return Ref.from(manifest: manifest)
    }

    /// A small preview frame for images, under the thumb cap.
    static func thumbData(for image: NSImage) -> Data? {
        for side in [320.0, 240.0, 160.0] {
            let target = NSSize(width: side, height: side * image.size.height / max(1, image.size.width))
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(target.width), pixelsHigh: Int(target.height),
                                       bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                       colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            image.draw(in: NSRect(origin: .zero, size: target))
            NSGraphicsContext.restoreGraphicsState()
            if let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.6]), jpeg.count <= THUMB_MAX {
                return jpeg
            }
        }
        return nil
    }

    // MARK: Upload (§14.5)

    /// Seals and uploads every chunk not yet on this relay. Resumable:
    /// the relay accepts repeated chunks without overwriting. Returns
    /// the updated reference (locations + resume state) for the caller
    /// to store back on the letter.
    @discardableResult
    static func upload(_ id: Identity, _ relay: Relay, att: Ref, onProgress: @escaping (Double) -> Void) async throws -> Ref {
        let m = att.manifest
        let count = att.chunkCount
        var ref = att
        if !ref.locations.contains(where: { $0.server_id == relay.id }) {
            let tid = try Core.call("random_id", ["len": 16]) as? String ?? ""
            ref.locations.append(Location(server_id: relay.id, transfer_id: tid))
        }
        guard let loc = ref.locations.first(where: { $0.server_id == relay.id }) else { throw RelayError.unreachable("No location.") }
        var done = ref.uploaded[relay.id] ?? 0
        for i in done..<count {
            guard let plain = getChunk(ref.fileId, i) else {
                throw RelayError.unreachable("The original file is no longer on this device.")
            }
            let sealed = try Core.callBin("seal_chunk", ["manifest": m, "index": i], plain)
            let req = try Core.callBin("transfer_put", [
                "identity": JSONValue.of(id),
                "relay": JSONValue.of(relay.info),
                "transfer_id": loc.transfer_id,
                "index": i,
                "count": count,
                "now": Int(Date().timeIntervalSince1970),
            ], sealed.bytes)
            let body = try await RelayTransport.postRaw(relay.url, relay.info, req.bytes)
            let out = try Core.callObject("control_response", [
                "identity": JSONValue.of(id),
                "relay": JSONValue.of(relay.info),
                "op": 12,
                "request_id": req.json["request_id"] as? String ?? "",
                "blob": AppModel.hex(body),
            ])
            guard out["status"] as? Int == 0 else {
                let name = out["status_name"] as? String ?? "TRANSFER_FAILED"
                throw RelayError.status(name, name == "TRANSFER_QUOTA" ? "You have too much waiting in uploads on this relay. Try again later." : "The relay refused the upload (\(name)).")
            }
            done = i + 1
            ref.uploaded[relay.id] = done
            ref.progress = Double(done) / Double(max(1, count))
            onProgress(ref.progress)
        }
        return ref
    }

    // MARK: Download (§14.6)

    /// Authenticated plaintext of one chunk: fetched from the relay,
    /// verified against the manifest, stored for replay.
    static func fetchChunk(_ id: Identity, _ relays: [Relay], _ att: Ref, _ i: Int) async throws -> Data {
        let m = att.manifest
        if let have = getChunk(att.fileId, i) { return have }
        guard let loc = att.locations.first(where: { l in relays.contains { $0.id == l.server_id && $0.account != nil } }),
              let relay = relays.first(where: { $0.id == loc.server_id }) else {
            throw RelayError.unreachable("This file is stored on a relay where you have no account.")
        }
        let req = try Core.callObject("control_request", [
            "identity": JSONValue.of(id),
            "relay": JSONValue.of(relay.info),
            "op": 13,
            "body": ["transfer_id": loc.transfer_id, "index": i],
            "now": Int(Date().timeIntervalSince1970),
        ])
        guard let blobHex = req["blob"] as? String, let blob = AppModel.bytes(blobHex) else {
            throw RelayError.unreachable("Couldn't build the download request.")
        }
        let res = try await RelayTransport.postRaw(relay.url, relay.info, blob)
        let out = try Core.callBin("transfer_get_open", [
            "identity": JSONValue.of(id),
            "relay": JSONValue.of(relay.info),
            "request_id": req["request_id"] as? String ?? "",
            "manifest": m,
            "index": i,
        ], res)
        guard out.json["status"] as? Int == 0 else {
            let name = out.json["status_name"] as? String ?? "TRANSFER_FAILED"
            let msg = name == "TRANSFER_NOT_FOUND" ? "This file has expired on the relay (files are kept seven days)."
                : name == "TRANSFER_INCOMPLETE" ? "The sender is still uploading this file."
                : "Download failed (\(name))."
            throw RelayError.status(name, msg)
        }
        try putChunk(att.fileId, i, out.bytes)
        return out.bytes
    }

    /// Downloads, verifies, and returns the file's plaintext; a
    /// compressed attachment is integrity-checked as its stored bytes,
    /// then decompressed (§14.6).
    static func download(_ id: Identity, _ relays: [Relay], _ att: Ref, onProgress: @escaping (Double) -> Void) async throws -> Data {
        let count = att.chunkCount
        var whole = Data()
        for i in 0..<count {
            whole.append(try await fetchChunk(id, relays, att, i))
            onProgress(Double(i + 1) / Double(max(1, count)))
        }
        guard (try? Core.call("sha384", ["data": AppModel.hex(whole)]) as? String) == att.digest else {
            throw RelayError.status("INTEGRITY", "The file failed its integrity check and was discarded.")
        }
        if let comp = att.comp, let plain = decompress(whole, format: comp) { return plain }
        return whole
    }

    static func formatSize(_ n: Int) -> String {
        if n < 1024 { return "\(n) B" }
        if n < 1 << 20 { return String(format: "%.1f KB", Double(n) / 1024) }
        if n < 1 << 30 { return String(format: "%.1f MB", Double(n) / Double(1 << 20)) }
        return String(format: "%.1f GB", Double(n) / Double(1 << 30))
    }
}

// A tiny on-disk cache keyed by file id: auto-fetched voice notes and
// images land here so a bubble never downloads twice and playback can
// start without a second round trip.
enum AttachmentCache {
    static var dir: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Stillpost/attachments", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static func url(_ fileId: String) -> URL { dir.appendingPathComponent(fileId) }

    static func store(_ fileId: String, _ data: Data) {
        try? data.write(to: url(fileId), options: .completeFileProtection)
    }

    static func load(_ fileId: String) -> Data? {
        try? Data(contentsOf: url(fileId))
    }
}
