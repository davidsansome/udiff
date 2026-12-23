import Foundation

#if canImport(CryptoKit)
import CryptoKit
#endif
#if os(Windows)
import ucrt
import WinSDK
#endif

/// Small platform shims shared by the macOS and Windows builds.
public enum UDiffPlatform {
    /// True for `/unix/path`, and on Windows also for `C:\path`, `C:/path`, and `\\server\share`.
    public static func isAbsolutePath(_ path: String) -> Bool {
        if path.hasPrefix("/") { return true }
        #if os(Windows)
        if path.hasPrefix("\\") { return true }
        let chars = Array(path.unicodeScalars.prefix(3))
        return chars.count == 3
            && chars[0].isASCII && chars[0].properties.isAlphabetic
            && chars[1] == ":"
            && (chars[2] == "\\" || chars[2] == "/")
        #else
        return false
        #endif
    }

    /// Expands `~` and resolves `path` against `cwd` when it is relative.
    public static func resolvePath(_ path: String, relativeTo cwd: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        if isAbsolutePath(expanded) {
            #if os(Windows)
            return URL(fileURLWithPath: expanded).standardizedFileURL.path
            #else
            return expanded
            #endif
        }
        return URL(fileURLWithPath: cwd).appendingPathComponent(expanded).standardizedFileURL.path
    }

    /// Candidate locations for `name` on `PATH`, in search order.
    static func pathCandidates(
        for name: String,
        pathEnv: String? = UDiffPlatform.environmentValue("PATH")
    ) -> [String] {
        guard let pathEnv else { return [] }
        #if os(Windows)
        return pathEnv.split(separator: ";").map { dir in
            var trimmed = dir.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            while trimmed.hasSuffix("\\") || trimmed.hasSuffix("/") { trimmed.removeLast() }
            return trimmed + "\\\(name).exe"
        }
        .filter { isAbsolutePath($0) } // never run an executable out of the current directory
        #else
        return pathEnv.split(separator: ":").map { String($0) + "/\(name)" }
        #endif
    }

    /// Environment lookup that honours Windows' case-insensitive variable names (`Path` vs `PATH`).
    static func environmentValue(_ name: String) -> String? {
        let env = ProcessInfo.processInfo.environment
        if let exact = env[name] { return exact }
        #if os(Windows)
        return env.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
        #else
        return nil
        #endif
    }

    static func sha256(_ data: Data) -> [UInt8] {
        #if canImport(CryptoKit)
        return Array(SHA256.hash(data: data))
        #else
        return windowsSHA256(data)
        #endif
    }

    #if os(Windows)
    private static func windowsSHA256(_ data: Data) -> [UInt8] {
        var algorithm: BCRYPT_ALG_HANDLE?
        let opened = "SHA256".withCString(encodedAs: UTF16.self) {
            BCryptOpenAlgorithmProvider(&algorithm, $0, nil, 0)
        }
        precondition(opened >= 0, "SHA-256 provider unavailable")
        defer { BCryptCloseAlgorithmProvider(algorithm, 0) }

        var digest = [UInt8](repeating: 0, count: 32)
        var bytes = [UInt8](data)
        let status = BCryptHash(algorithm, nil, 0, &bytes, ULONG(bytes.count), &digest, ULONG(digest.count))
        precondition(status >= 0, "SHA-256 failed")
        return digest
    }

    /// Switches stdin/stdout to binary so CRLF translation can't corrupt diffs or JSON-RPC, and
    /// makes the console interpret our output as UTF-8.
    public static func configureStandardIO() {
        _ = _setmode(0, _O_BINARY)
        _ = _setmode(1, _O_BINARY)
        _ = SetConsoleOutputCP(UINT(CP_UTF8))
    }

    /// Full path of the running executable.
    public static func executablePath() -> String? {
        var buffer = [WCHAR](repeating: 0, count: 32_768)
        let length = GetModuleFileNameW(nil, &buffer, DWORD(buffer.count))
        guard length > 0, Int(length) < buffer.count else { return nil }
        return String(decoding: buffer[..<Int(length)], as: UTF16.self)
    }
    #endif
}

#if os(Windows)
/// Foundation on Windows doesn't expose CoreFoundation's clock.
public func CFAbsoluteTimeGetCurrent() -> Double {
    Date().timeIntervalSinceReferenceDate
}
#endif
