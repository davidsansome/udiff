#if os(Windows)
import Foundation
import WinSDK

/// Named-pipe transport for the same newline-delimited JSON protocol the macOS build
/// speaks over a Unix domain socket.
enum WindowsPipe {
    private static let bufferSize: DWORD = 64 * 1024
    /// `SECURITY_IDENTIFICATION` (a cast macro Swift can't import).
    private static let securityIdentification: DWORD = 1 << 16

    /// Derives a stable pipe name from the logical socket path. The default path lives in the
    /// user's profile, so each user gets their own pipe; `UDIFF_IPC_SOCKET` yields an isolated one.
    static func name(forSocketPath path: String) -> String {
        let canonical = path.replacingOccurrences(of: "\\", with: "/").lowercased()
        let digest = UDiffPlatform.sha256(Data(canonical.utf8)).prefix(16)
        return "\\\\.\\pipe\\udiff-" + digest.map { String(format: "%02x", $0) }.joined()
    }

    /// The current user's SID in string form (`S-1-5-21-…`).
    private static let currentUserSID: String? = {
        var token: HANDLE?
        guard OpenProcessToken(GetCurrentProcess(), DWORD(TOKEN_QUERY), &token), let token else { return nil }
        defer { CloseHandle(token) }
        var size: DWORD = 0
        GetTokenInformation(token, TokenUser, nil, 0, &size)
        guard size > 0 else { return nil }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { buffer.deallocate() }
        guard GetTokenInformation(token, TokenUser, buffer, size, &size) else { return nil }
        return string(forSID: buffer.load(as: TOKEN_USER.self).User.Sid)
    }()

    private static func string(forSID sid: PSID?) -> String? {
        var text: LPWSTR?
        guard let sid, ConvertSidToStringSidW(sid, &text), let text else { return nil }
        defer { LocalFree(text) }
        return String(decodingCString: text, as: UTF16.self)
    }

    /// Pipe names are guessable, so another account could create ours first to receive our requests.
    static func isOwnedByCurrentUser(_ pipe: HANDLE) -> Bool {
        var owner: PSID?
        var descriptor: PSECURITY_DESCRIPTOR?
        guard GetSecurityInfo(
            pipe, SE_KERNEL_OBJECT, SECURITY_INFORMATION(OWNER_SECURITY_INFORMATION),
            &owner, nil, nil, nil, &descriptor
        ) == DWORD(ERROR_SUCCESS) else { return false }
        defer { LocalFree(descriptor) }
        guard let user = currentUserSID else { return false }
        return string(forSID: owner) == user
    }

    static func createInstance(name: String, first: Bool) -> HANDLE? {
        // Owned by, and only open to, this user. The owner is explicit because an elevated
        // process would otherwise create it as the Administrators group.
        guard let user = currentUserSID else {
            SetLastError(DWORD(ERROR_NO_TOKEN))
            return nil
        }
        var descriptor: PSECURITY_DESCRIPTOR?
        guard "O:\(user)D:P(A;;GA;;;\(user))".withCString(encodedAs: UTF16.self, {
            ConvertStringSecurityDescriptorToSecurityDescriptorW($0, DWORD(SDDL_REVISION_1), &descriptor, nil)
        }) else { return nil }
        var attributes = SECURITY_ATTRIBUTES()
        attributes.nLength = DWORD(MemoryLayout<SECURITY_ATTRIBUTES>.size)
        attributes.lpSecurityDescriptor = descriptor

        var openMode = DWORD(PIPE_ACCESS_DUPLEX) | DWORD(FILE_FLAG_OVERLAPPED)
        if first { openMode |= DWORD(FILE_FLAG_FIRST_PIPE_INSTANCE) }
        let handle = name.withCString(encodedAs: UTF16.self) {
            CreateNamedPipeW(
                $0,
                openMode,
                DWORD(PIPE_TYPE_BYTE) | DWORD(PIPE_READMODE_BYTE) | DWORD(PIPE_WAIT)
                    | DWORD(PIPE_REJECT_REMOTE_CLIENTS),
                DWORD(PIPE_UNLIMITED_INSTANCES),
                bufferSize, bufferSize, 0, &attributes
            )
        }
        let error = GetLastError() // callers inspect this, and LocalFree may change it
        LocalFree(descriptor)
        SetLastError(error)
        return handle == INVALID_HANDLE_VALUE ? nil : handle
    }

    static func connect(name: String) throws -> HANDLE {
        let deadline = Date().addingTimeInterval(5)
        while true {
            let handle = name.withCString(encodedAs: UTF16.self) {
                CreateFileW(
                    $0,
                    DWORD(GENERIC_READ) | DWORD(bitPattern: GENERIC_WRITE),
                    0, nil, DWORD(OPEN_EXISTING),
                    // Never let whoever owns the pipe impersonate us.
                    DWORD(FILE_FLAG_OVERLAPPED) | DWORD(SECURITY_SQOS_PRESENT) | securityIdentification,
                    nil
                )
            }
            if let handle, handle != INVALID_HANDLE_VALUE { return handle }
            let error = GetLastError()
            // Every instance is momentarily taken: the server exists, so wait for a free one.
            guard error == DWORD(ERROR_PIPE_BUSY), Date() < deadline else {
                throw IPCError.connectFailed(Int32(bitPattern: error))
            }
            _ = name.withCString(encodedAs: UTF16.self) { WaitNamedPipeW($0, 200) }
        }
    }

    static func exists(name: String) -> Bool {
        let available = name.withCString(encodedAs: UTF16.self) { WaitNamedPipeW($0, 1) }
        return available || GetLastError() != DWORD(ERROR_FILE_NOT_FOUND)
    }

    /// Runs one overlapped operation to completion; `nil` on failure, EOF, or timeout.
    private static func transfer(
        _ handle: HANDLE,
        timeoutMs: DWORD,
        _ start: (UnsafeMutablePointer<OVERLAPPED>) -> Bool
    ) -> Int? {
        guard let event = CreateEventW(nil, true, false, nil) else { return nil }
        defer { CloseHandle(event) }
        let overlapped = UnsafeMutablePointer<OVERLAPPED>.allocate(capacity: 1)
        overlapped.initialize(to: OVERLAPPED())
        defer { overlapped.deallocate() }
        overlapped.pointee.hEvent = event

        var count: DWORD = 0
        if !start(overlapped) {
            guard GetLastError() == DWORD(ERROR_IO_PENDING) else { return nil }
            if WaitForSingleObject(event, timeoutMs) != WAIT_OBJECT_0 {
                CancelIoEx(handle, overlapped)
                // The kernel owns the buffer until the cancellation completes.
                _ = GetOverlappedResult(handle, overlapped, &count, true)
                return nil
            }
        }
        guard GetOverlappedResult(handle, overlapped, &count, true) else { return nil }
        return Int(count)
    }

    /// Reads up to and including the first newline (or until EOF / timeout).
    static func readLine(_ handle: HANDLE, timeoutMs: DWORD = INFINITE) -> Data {
        var data = Data()
        let capacity = 64 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
        defer { buffer.deallocate() }
        while true {
            let count = transfer(handle, timeoutMs: timeoutMs) {
                ReadFile(handle, buffer, DWORD(capacity), nil, $0)
            }
            guard let count, count > 0 else { return data }
            let chunk = UnsafeRawBufferPointer(start: buffer, count: count)
            data.append(contentsOf: chunk)
            if chunk.contains(0x0A) { return data }
        }
    }

    static func writeAll(_ handle: HANDLE, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var total = 0
            while total < raw.count {
                let count = transfer(handle, timeoutMs: 30_000) {
                    WriteFile(handle, base.advanced(by: total), DWORD(min(raw.count - total, 1 << 20)), nil, $0)
                }
                guard let count, count > 0 else { return false }
                total += count
            }
            return true
        }
    }

    enum AcceptResult { case connected, stopped, failed }

    static func waitForClient(_ pipe: HANDLE, stopEvent: HANDLE) -> AcceptResult {
        guard let event = CreateEventW(nil, true, false, nil) else { return .failed }
        defer { CloseHandle(event) }
        let overlapped = UnsafeMutablePointer<OVERLAPPED>.allocate(capacity: 1)
        overlapped.initialize(to: OVERLAPPED())
        defer { overlapped.deallocate() }
        overlapped.pointee.hEvent = event

        if ConnectNamedPipe(pipe, overlapped) { return .connected }
        switch GetLastError() {
        case DWORD(ERROR_PIPE_CONNECTED): return .connected
        case DWORD(ERROR_IO_PENDING): break
        default: return .failed
        }
        var handles: [HANDLE?] = [stopEvent, event]
        let result = WaitForMultipleObjects(2, &handles, false, INFINITE)
        var count: DWORD = 0
        if result == WAIT_OBJECT_0 {
            CancelIoEx(pipe, overlapped)
            _ = GetOverlappedResult(pipe, overlapped, &count, true)
            return .stopped
        }
        return GetOverlappedResult(pipe, overlapped, &count, true) ? .connected : .failed
    }
}

public final class IPCClient: Sendable {
    public static func send(_ request: IPCRequest, socketPath: String = IPCPaths.socketPath) throws -> IPCResponse {
        let pipe = try WindowsPipe.connect(name: WindowsPipe.name(forSocketPath: socketPath))
        defer { CloseHandle(pipe) }
        guard WindowsPipe.isOwnedByCurrentUser(pipe) else {
            throw IPCError.connectFailed(Int32(ERROR_ACCESS_DENIED))
        }

        // Windows only lets the foreground process hand focus to another one, so pass our right
        // to do so on to the GUI before asking it to show a window.
        var serverPID: ULONG = 0
        if GetNamedPipeServerProcessId(pipe, &serverPID) {
            _ = AllowSetForegroundWindow(serverPID)
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var payload = try encoder.encode(request)
        payload.append(0x0A)
        guard WindowsPipe.writeAll(pipe, payload) else { throw IPCError.sendFailed }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let response = try? decoder.decode(IPCResponse.self, from: WindowsPipe.readLine(pipe)) else {
            throw IPCError.invalidResponse
        }
        return response
    }

    public static func isServerRunning(socketPath: String = IPCPaths.socketPath) -> Bool {
        WindowsPipe.exists(name: WindowsPipe.name(forSocketPath: socketPath))
    }
}

public final class IPCServer: @unchecked Sendable {
    public typealias RequestHandler = @Sendable (IPCRequest, @escaping @Sendable (IPCResponse) -> Void) -> Void

    private let pipeName: String
    private let handler: RequestHandler
    private let stateLock = NSLock()
    private var stopEvent: HANDLE?
    private var acceptLoopDone: DispatchSemaphore?
    private let queue = DispatchQueue(label: "udiff.ipc.server", qos: .userInitiated)

    public init(socketPath: String = IPCPaths.socketPath, handler: @escaping RequestHandler) {
        self.pipeName = WindowsPipe.name(forSocketPath: socketPath)
        self.handler = handler
    }

    public func start() throws {
        // FILE_FLAG_FIRST_PIPE_INSTANCE makes ownership atomic, so no lock file is needed.
        guard let first = WindowsPipe.createInstance(name: pipeName, first: true) else {
            let error = GetLastError()
            if error == DWORD(ERROR_ACCESS_DENIED) || error == DWORD(ERROR_PIPE_BUSY) {
                throw IPCError.alreadyRunning
            }
            throw IPCError.bindFailed(Int32(bitPattern: error))
        }
        guard let stop = CreateEventW(nil, true, false, nil) else {
            CloseHandle(first)
            throw IPCError.socketCreationFailed(Int32(bitPattern: GetLastError()))
        }
        let done = DispatchSemaphore(value: 0)
        stateLock.lock()
        stopEvent = stop
        acceptLoopDone = done
        stateLock.unlock()

        let context = LoopContext(first: first, stop: stop)
        let name = pipeName
        let handler = self.handler
        queue.async {
            Self.acceptLoop(name: name, context: context, handler: handler)
            done.signal()
        }
    }

    private struct LoopContext: @unchecked Sendable {
        let first: HANDLE
        let stop: HANDLE
    }

    private struct ClientPipe: @unchecked Sendable {
        let handle: HANDLE
    }

    public func stop() {
        stateLock.lock()
        let event = stopEvent
        let done = acceptLoopDone
        stopEvent = nil
        acceptLoopDone = nil
        stateLock.unlock()
        guard let event else { return }
        SetEvent(event)
        done?.wait()
        CloseHandle(event)
    }

    private static func acceptLoop(name: String, context: LoopContext, handler: @escaping RequestHandler) {
        var next: HANDLE? = context.first
        while true {
            guard let pipe = next ?? WindowsPipe.createInstance(name: name, first: false) else {
                if WaitForSingleObject(context.stop, 20) == WAIT_OBJECT_0 { return }
                continue
            }
            next = nil
            switch WindowsPipe.waitForClient(pipe, stopEvent: context.stop) {
            case .stopped:
                CloseHandle(pipe)
                return
            case .failed:
                CloseHandle(pipe)
                if WaitForSingleObject(context.stop, 20) == WAIT_OBJECT_0 { return }
            case .connected:
                // Replace the listening instance before serving so the pipe name never disappears.
                next = WindowsPipe.createInstance(name: name, first: false)
                let client = ClientPipe(handle: pipe)
                DispatchQueue.global(qos: .userInitiated).async {
                    serve(client, handler: handler)
                }
            }
        }
    }

    private static func serve(_ client: ClientPipe, handler: RequestHandler) {
        let data = WindowsPipe.readLine(client.handle, timeoutMs: 5_000)
        let once = LockedBool()
        let reply: @Sendable (IPCResponse) -> Void = { response in
            guard once.tryMarkTrue() else { return }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            if var payload = try? encoder.encode(response) {
                payload.append(0x0A)
                _ = WindowsPipe.writeAll(client.handle, payload)
            }
            // Closing (without DisconnectNamedPipe) leaves buffered bytes readable by the client.
            CloseHandle(client.handle)
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let request = try? decoder.decode(IPCRequest.self, from: data) else {
            reply(IPCResponse(ok: false, error: "Invalid JSON request"))
            return
        }
        handler(request, reply)
    }
}
#endif
