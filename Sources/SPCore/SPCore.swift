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
    @_silgen_name("sp_string_free")
    private static func _stringFree(_ s: UnsafeMutablePointer<CChar>!)

    public static var abiVersion: UInt32 { _abiVersion() }
    public static var version: String { String(cString: _version()) }

    /// Dispatch for methods whose result is an object.
    public static func callObject(_ method: String, _ args: [String: Any] = [:]) throws -> [String: Any] {
        let result = try call(method, args)
        guard let obj = result as? [String: Any] else {
            throw CoreError.call("The core returned \(type(of: result)) where an object was expected.")
        }
        return obj
    }

    /// The single JSON dispatch over the core.
    public static func call(_ method: String, _ args: [String: Any] = [:]) throws -> Any {
        guard abiVersion == expectedABI else {
            throw CoreError.call("The core reports ABI \(abiVersion); this build expects \(expectedABI).")
        }
        let argsJSON = (try? JSONSerialization.data(withJSONObject: args))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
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
