import Foundation
#if canImport(Darwin)
import Darwin
#endif

public struct IPCRequest: Codable, Sendable {
    public let id: String
    public let source: DiffSourceSpec
    public let title: String?
    public let contextLines: Int?
    public let waitForReview: Bool

    public init(
        id: String = UUID().uuidString,
        source: DiffSourceSpec,
        title: String? = nil,
        contextLines: Int? = nil,
        waitForReview: Bool = false
    ) {
        self.id = id
        self.source = source
        self.title = title
        self.contextLines = contextLines
        self.waitForReview = waitForReview
    }
}

public struct IPCResponse: Codable, Sendable {
    public let ok: Bool
    public let review: ReviewSessionResult?
    public let error: String?

    public init(ok: Bool, review: ReviewSessionResult? = nil, error: String? = nil) {
        self.ok = ok
        self.review = review
        self.error = error
    }
}

public enum IPCPaths {
    public static var customSocketPath: String? {
        guard let custom = ProcessInfo.processInfo.environment["UDIFF_IPC_SOCKET"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !custom.isEmpty else {
            return nil
        }
        return custom
    }

    public static var hasCustomSocket: Bool {
        customSocketPath != nil
    }

    public static var socketPath: String {
        if let custom = customSocketPath {
            return custom
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("udiff", isDirectory: true)
        try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        return appSupport.appendingPathComponent("ipc.sock").path
    }
}

public enum IPCError: LocalizedError, Sendable {
    case socketCreationFailed(Int32)
    case bindFailed(Int32)
    case alreadyRunning
    case connectFailed(Int32)
    case sendFailed
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .socketCreationFailed(let code): return "Failed to create IPC socket (errno \(code))"
        case .bindFailed(let code): return "Failed to bind IPC socket (errno \(code))"
        case .alreadyRunning: return "Another μdiff instance is already running"
        case .connectFailed(let code): return "Failed to connect to μdiff app (errno \(code))"
        case .sendFailed: return "Failed to send request to μdiff app"
        case .invalidResponse: return "Received invalid response from μdiff app"
        }
    }
}

#if canImport(Darwin)
private func configureNoSigPipe(fd: Int32) {
    var one: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
}

private func configureReadTimeout(fd: Int32, seconds: Int) {
    var tv = timeval(tv_sec: seconds, tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
}

public final class IPCClient: Sendable {
    public static func send(_ request: IPCRequest, socketPath: String = IPCPaths.socketPath) throws -> IPCResponse {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw IPCError.socketCreationFailed(errno)
        }
        defer { close(fd) }
        configureNoSigPipe(fd: fd)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketPath.utf8CString
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            throw IPCError.connectFailed(ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, byte) in pathBytes.enumerated() {
                raw[i] = UInt8(bitPattern: byte)
            }
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, addrLen)
            }
        }
        guard connectResult == 0 else {
            throw IPCError.connectFailed(errno)
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var payload = try encoder.encode(request)
        payload.append(0x0A) // newline delimiter

        let sent = payload.withUnsafeBytes { buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            var total = 0
            while total < buf.count {
                let n = Darwin.write(fd, base.advanced(by: total), buf.count - total)
                if n <= 0 { return false }
                total += n
            }
            return true
        }
        guard sent else {
            throw IPCError.sendFailed
        }

        // Read response until newline or EOF
        var responseData = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            responseData.append(contentsOf: buffer[0..<n])
            if responseData.contains(0x0A) { break }
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let response = try? decoder.decode(IPCResponse.self, from: responseData) else {
            throw IPCError.invalidResponse
        }
        return response
    }

    public static func isServerRunning(socketPath: String = IPCPaths.socketPath) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        configureNoSigPipe(fd: fd)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketPath.utf8CString
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, byte) in pathBytes.enumerated() {
                raw[i] = UInt8(bitPattern: byte)
            }
        }
        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, addrLen)
            }
        }
        return res == 0
    }
}

public final class IPCServer: @unchecked Sendable {
    public typealias RequestHandler = @Sendable (IPCRequest, @escaping @Sendable (IPCResponse) -> Void) -> Void

    private let socketPath: String
    private let handler: RequestHandler
    private let stateLock = NSLock()
    private var listenFD: Int32 = -1
    private var lockFD: Int32 = -1
    private var isRunning = false
    private let queue = DispatchQueue(label: "udiff.ipc.server", qos: .userInitiated)

    public init(socketPath: String = IPCPaths.socketPath, handler: @escaping RequestHandler) {
        self.socketPath = socketPath
        self.handler = handler
    }

    public func start() throws {
        // Ignore SIGPIPE process-wide so disconnected clients never terminate the GUI app
        signal(SIGPIPE, SIG_IGN)

        // Serialize socket ownership across concurrent launches with a non-blocking flock
        // so two simultaneous GUI startups can never unlink each other's listening socket.
        let lockPath = socketPath + ".lock"
        var acquiredLockFD = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        if acquiredLockFD >= 0 {
            if flock(acquiredLockFD, LOCK_EX | LOCK_NB) != 0 {
                let err = errno
                close(acquiredLockFD)
                acquiredLockFD = -1
                if err == EWOULDBLOCK || err == EAGAIN {
                    throw IPCError.alreadyRunning
                }
            }
        }
        var keepLock = false
        defer {
            if !keepLock && acquiredLockFD >= 0 {
                _ = flock(acquiredLockFD, LOCK_UN)
                close(acquiredLockFD)
            }
        }

        // Never unlink an actively listening udiff instance's socket
        if IPCClient.isServerRunning(socketPath: socketPath) {
            throw IPCError.alreadyRunning
        }

        unlink(socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw IPCError.socketCreationFailed(errno)
        }
        configureNoSigPipe(fd: fd)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketPath.utf8CString
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            close(fd)
            throw IPCError.bindFailed(ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, byte) in pathBytes.enumerated() {
                raw[i] = UInt8(bitPattern: byte)
            }
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, addrLen)
            }
        }
        guard bindResult == 0 else {
            let err = errno
            close(fd)
            throw IPCError.bindFailed(err)
        }

        guard listen(fd, 16) == 0 else {
            let err = errno
            close(fd)
            throw IPCError.bindFailed(err)
        }

        stateLock.lock()
        self.listenFD = fd
        self.lockFD = acquiredLockFD
        self.isRunning = true
        stateLock.unlock()
        keepLock = true

        queue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    public func stop() {
        stateLock.lock()
        isRunning = false
        let fd = listenFD
        listenFD = -1
        let heldLockFD = lockFD
        lockFD = -1
        stateLock.unlock()

        if fd >= 0 {
            _ = shutdown(fd, SHUT_RDWR)
            close(fd)
            unlink(socketPath)
        }
        if heldLockFD >= 0 {
            _ = flock(heldLockFD, LOCK_UN)
            close(heldLockFD)
        }
    }

    private func currentListenState() -> (running: Bool, fd: Int32) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (isRunning, listenFD)
    }

    private func acceptLoop() {
        while true {
            let state = currentListenState()
            guard state.running && state.fd >= 0 else { break }

            let clientFD = accept(state.fd, nil, nil)
            if clientFD < 0 {
                if !currentListenState().running { break }
                // Back off briefly on transient/persistent accept errors (e.g. EMFILE)
                usleep(20_000)
                continue
            }
            configureNoSigPipe(fd: clientFD)
            configureReadTimeout(fd: clientFD, seconds: 5)

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            data.append(contentsOf: buffer[0..<n])
            if data.contains(0x0A) { break }
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let request = try? decoder.decode(IPCRequest.self, from: data) else {
            Self.writeResponse(IPCResponse(ok: false, error: "Invalid JSON request"), to: fd)
            close(fd)
            return
        }

        let closed = LockedBool()
        handler(request) { response in
            guard closed.tryMarkTrue() else { return }
            Self.writeResponse(response, to: fd)
            close(fd)
        }
    }

    private static func writeResponse(_ response: IPCResponse, to fd: Int32) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard var data = try? encoder.encode(response) else { return }
        data.append(0x0A)
        data.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return }
            var total = 0
            while total < buf.count {
                let n = Darwin.write(fd, base.advanced(by: total), buf.count - total)
                if n <= 0 { break }
                total += n
            }
        }
    }
}

#endif

final class LockedBool: @unchecked Sendable {
    private var value = false
    private let lock = NSLock()
    func tryMarkTrue() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if value { return false }
        value = true
        return true
    }
}
