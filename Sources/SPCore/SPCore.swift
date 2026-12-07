// Swift wrapper over the Stillpost core's C ABI (protocol/src/ffi.rs).
// One dispatch: JSON in, JSON out; bulk bytes beside the arguments for
// the attachment methods. Errors surface as thrown CoreError with the
// core's own message — there is no partial result and no plaintext
// fallback, here or in the core.

import Foundation

enum CoreError: Error, LocalizedError {
    case call(String)
    var errorDescription: String? {
        switch self { case let .call(m): return m }
    }
}

public enum Core {
    /// The ABI revision this wrapper speaks. A core reporting anything
    /// else is refused before any key material is generated.
    public static let expectedABI: UInt32 = 1

    @_silgen_name("sp_abi_version")
    private static func _abiVersion() -> UInt32
    @_silgen_name("sp_version")
    private static func _version() -> UnsafePointer<CChar>!
    @_silgen_name("sp_last_error")
    private static func _lastError() -> UnsafePointer<CChar>!
    @_silgen_name("sp_call")
    private static func _call(_ method: UnsafePointer<CChar>!, _ args: UnsafePointer<CChar>!, _ out: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>!) -> Int32
    @_silgen_name("sp_call_bin")
    private static func _callBin(_ method: UnsafePointer<CChar>!, _ args: UnsafePointer<CChar>!, _ data: UnsafePointer<UInt8>!, _ dataLen: Int, _ outBin: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>!, _ outLen: UnsafeMutablePointer<Int>!) -> Int32
    @_silgen_name("sp_buf_free")
    private static func _bufFree(_ p: UnsafeMutableRawPointer?)
    @_silgen_name("sp_string_free")
    private static func _stringFree(_ s: UnsafeMutablePointer<CChar>!)

    // The client core (client-core/src/ffi.rs): brand-stamped QR codes.
    @_silgen_name("sptc_qr_png")
    private static func _qrPng(_ payload: UnsafePointer<CChar>!, _ size: UInt32) -> OpaquePointer!
    @_silgen_name("sptc_qr_svg")
    private static func _qrSvg(_ payload: UnsafePointer<CChar>!) -> OpaquePointer!
    @_silgen_name("sptc_free_buf")
    private static func _freeBuf(_ buf: OpaquePointer!) -> Void

    /// A QR code with the Stillpost mark riding the quiet centre, as PNG
    /// bytes (level H error correction; the mark's card knocks its
    /// modules out). The renderer lives in the shared client core.
    public static func qrPng(payload: String, size: UInt32 = 480) -> Data? {
        guard let buf = _qrPng(payload, size) else { return nil }
        defer { _freeBuf(buf) }
        return bufData(buf)
    }

    /// Reads an SptcBuf { data: *mut u8; len: usize } into Data.
    static func bufData(_ buf: OpaquePointer) -> Data? {
        let p = UnsafeRawPointer(buf)
        let dataPtr = p.load(as: UnsafeMutablePointer<UInt8>.self)
        let len = p.load(fromByteOffset: MemoryLayout<UnsafeMutablePointer<UInt8>>.stride, as: Int.self)
        guard len > 0 else { return nil }
        return Data(bytes: dataPtr, count: len)
    }

    // ---- The call engine (client-core/src/ffi.rs). ------------------------

    @_silgen_name("sptc_call_create")
    private static func _callCreate(_ ice: UnsafePointer<CChar>!) -> UInt64
    @_silgen_name("sptc_call_offer")
    private static func _callOffer(_ handle: UInt64) -> OpaquePointer!
    @_silgen_name("sptc_call_answer")
    private static func _callAnswer(_ handle: UInt64, _ sdp: UnsafePointer<CChar>!) -> OpaquePointer!
    @_silgen_name("sptc_call_set_answer")
    private static func _callSetAnswer(_ handle: UInt64, _ sdp: UnsafePointer<CChar>!) -> Int32
    @_silgen_name("sptc_call_set_keys")
    private static func _callSetKeys(_ handle: UInt64, _ myKid: UInt64, _ peerKid: UInt64, _ secret: UnsafePointer<CChar>!) -> Int32
    @_silgen_name("sptc_call_push_mic")
    private static func _callPushMic(_ handle: UInt64, _ pcm: UnsafePointer<Int16>!, _ samples: Int) -> Int32
    @_silgen_name("sptc_call_pull_speaker")
    private static func _callPullSpeaker(_ handle: UInt64, _ out: UnsafeMutablePointer<Int16>!, _ max: Int) -> Int
    @_silgen_name("sptc_call_state")
    private static func _callState(_ handle: UInt64) -> Int32
    @_silgen_name("sptc_call_close")
    private static func _callClose(_ handle: UInt64) -> Void

    /// Starts a call leg; the handle lives in the core's registry.
    public static func callCreate(ice: String) -> UInt64? {
        let h = _callCreate(ice)
        return h == 0 ? nil : h
    }

    public static func callOffer(_ handle: UInt64) -> String? {
        guard let buf = _callOffer(handle) else { return nil }
        defer { _freeBuf(buf) }
        return bufData(buf).flatMap { String(data: $0, encoding: .utf8) }
    }

    public static func callAnswer(_ handle: UInt64, sdp: String) -> String? {
        guard let buf = _callAnswer(handle, sdp) else { return nil }
        defer { _freeBuf(buf) }
        return bufData(buf).flatMap { String(data: $0, encoding: .utf8) }
    }

    public static func callSetAnswer(_ handle: UInt64, sdp: String) -> Bool { _callSetAnswer(handle, sdp) == 0 }

    public static func callSetKeys(_ handle: UInt64, myKid: UInt64, peerKid: UInt64, secret: String) -> Bool {
        _callSetKeys(handle, myKid, peerKid, secret) == 0
    }

    public static func callPushMic(_ handle: UInt64, _ pcm: UnsafePointer<Int16>, samples: Int) {
        _ = _callPushMic(handle, pcm, samples)
    }

    /// Decoded peer PCM; returns samples written.
    public static func callPullSpeaker(_ handle: UInt64, out: UnsafeMutablePointer<Int16>, max: Int) -> Int {
        _callPullSpeaker(handle, out, max)
    }

    public static func callState(_ handle: UInt64) -> Int32 { _callState(handle) }

    public static func callClose(_ handle: UInt64) { _callClose(handle) }

    public static var abiVersion: UInt32 { _abiVersion() }
    public static var version: String { String(cString: _version()) }

    /// One call at a time: the core is a single C library and the app
    /// drives it from concurrent tasks (stream, sweeps, sends). Calls
    /// cost microseconds to milliseconds, so a gate here costs nothing
    /// and makes a whole class of corrupted output impossible.
    private static let gate = NSLock()

    /// Dispatch for methods whose result is an object.
    public static func callObject(_ method: String, _ args: [String: Any] = [:]) throws -> [String: Any] {
        let result = try call(method, args)
        guard let obj = result as? [String: Any] else {
            throw CoreError.call("The core returned \(type(of: result)) where an object was expected.")
        }
        return obj
    }

    /// Binary dispatch (attachments): bulk bytes in, JSON + bulk bytes
    /// out - the sealed chunk and the transfer request it wraps.
    public static func callBin(_ method: String, _ args: [String: Any], _ data: Data) throws -> (json: [String: Any], bytes: Data) {
        guard abiVersion == expectedABI else {
            throw CoreError.call("The core reports ABI \(abiVersion); this build expects \(expectedABI).")
        }
        let argsJSON = (try? JSONSerialization.data(withJSONObject: args))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        gate.lock()
        defer { gate.unlock() }
        var outBin: UnsafeMutablePointer<UInt8>? = nil
        var outLen = 0
        let rc = try method.withCString { m in
            try argsJSON.withCString { a in
                _callBin(m, a, data.isEmpty ? nil : Array(data), data.count, &outBin, &outLen)
            }
        }
        guard rc == 0 else { throw CoreError.call(String(cString: _lastError())) }
        var bytes = Data()
        var json: [String: Any] = [:]
        if let p = outBin, outLen >= 4 {
            let all = Data(bytes: p, count: outLen)
            _bufFree(UnsafeMutableRawPointer(p))
            // The core frames the result: 4-byte big-endian JSON length,
            // the JSON object, then the bulk bytes.
            let n = all.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            if n > 0, n + 4 <= all.count {
                if let obj = try? JSONSerialization.jsonObject(with: all[4..<4 + n]),
                   let dict = obj as? [String: Any] { json = dict }
            }
            if all.count > 4 + n { bytes = all[(4 + n)...] }
        }
        return (json: json, bytes: bytes)
    }

    /// The single JSON dispatch over the core.
    public static func call(_ method: String, _ args: [String: Any] = [:]) throws -> Any {
        guard abiVersion == expectedABI else {
            throw CoreError.call("The core reports ABI \(abiVersion); this build expects \(expectedABI).")
        }
        let argsJSON = (try? JSONSerialization.data(withJSONObject: args))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        gate.lock()
        defer { gate.unlock() }
        return try method.withCString { m in
            try argsJSON.withCString { a in
                var out: UnsafeMutablePointer<CChar>? = nil
                guard _call(m, a, &out) == 0, let cstr = out else {
                    throw CoreError.call(String(cString: _lastError()))
                }
                defer { _stringFree(cstr) }
                let data = Data(bytes: cstr, count: strlen(cstr))
                do {
                    return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
                } catch {
                    throw CoreError.call("The core's answer was not JSON: \(error) — \(String(data: data, encoding: .utf8)?.prefix(200) ?? "?")")
                }
            }
        }
    }
}
