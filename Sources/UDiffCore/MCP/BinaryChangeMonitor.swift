import Foundation
#if canImport(Darwin)
import Darwin
#elseif os(Windows)
import WinSDK
#endif

/// Monitors an executable path on disk and invokes `onChange` once when the file
/// is modified, replaced (including atomic parent-directory swaps), renamed, or deleted.
public final class BinaryChangeMonitor: @unchecked Sendable {
    public struct FileIdentity: Equatable, Sendable {
        #if os(Windows)
        public let volume: UInt32
        public let fileIndex: UInt64
        public let lastWriteTime: UInt64
        public let size: UInt64
        #else
        public let device: dev_t
        public let inode: ino_t
        public let mtimeSec: Int
        public let mtimeNsec: Int
        public let size: off_t
        #endif
    }

    private let path: String
    private let pollInterval: TimeInterval
    private let settleDelay: TimeInterval
    private let onChange: @Sendable () -> Void

    private let queue = DispatchQueue(label: "udiff.binary.monitor", qos: .utility)
    private var initialIdentity: FileIdentity?
    #if canImport(Darwin)
    private var vnodeSource: DispatchSourceFileSystemObject?
    #endif
    private var pollTimer: DispatchSourceTimer?
    private var pendingSettle: DispatchWorkItem?
    private var hasFired = false
    private var isStopped = false

    public init(
        path: String,
        pollInterval: TimeInterval = 2.0,
        settleDelay: TimeInterval = 0.25,
        onChange: @escaping @Sendable () -> Void
    ) {
        self.path = path
        self.pollInterval = max(0.05, pollInterval)
        self.settleDelay = max(0, settleDelay)
        self.onChange = onChange
    }

    deinit {
        pendingSettle?.cancel()
        pollTimer?.cancel()
        #if canImport(Darwin)
        vnodeSource?.cancel()
        #endif
    }

    /// Resolves the current process's executable path (following symlinks).
    public static func currentExecutablePath() -> String? {
        #if os(Windows)
        return UDiffPlatform.executablePath()
        #else
        guard let raw = Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments.first,
              !raw.isEmpty else {
            return nil
        }
        return URL(fileURLWithPath: raw).resolvingSymlinksInPath().path
        #endif
    }

    /// Reads the `stat` identity of the file at `path`, or `nil` if inaccessible.
    public static func statIdentity(at path: String) -> FileIdentity? {
        #if os(Windows)
        let handle = path.withCString(encodedAs: UTF16.self) {
            // Share everything: watching the binary must never block an installer replacing it.
            CreateFileW(
                $0, DWORD(FILE_READ_ATTRIBUTES),
                DWORD(FILE_SHARE_READ) | DWORD(FILE_SHARE_WRITE) | DWORD(FILE_SHARE_DELETE),
                nil, DWORD(OPEN_EXISTING), DWORD(FILE_ATTRIBUTE_NORMAL), nil
            )
        }
        guard let handle, handle != INVALID_HANDLE_VALUE else { return nil }
        defer { CloseHandle(handle) }
        var info = BY_HANDLE_FILE_INFORMATION()
        guard GetFileInformationByHandle(handle, &info) else { return nil }
        func join(_ high: DWORD, _ low: DWORD) -> UInt64 { UInt64(high) << 32 | UInt64(low) }
        return FileIdentity(
            volume: info.dwVolumeSerialNumber,
            fileIndex: join(info.nFileIndexHigh, info.nFileIndexLow),
            lastWriteTime: join(info.ftLastWriteTime.dwHighDateTime, info.ftLastWriteTime.dwLowDateTime),
            size: join(info.nFileSizeHigh, info.nFileSizeLow)
        )
        #else
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return FileIdentity(
            device: st.st_dev,
            inode: st.st_ino,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            size: st.st_size
        )
        #endif
    }

    public func start() {
        // Taken now, not on the queue: a change made before a busy system got round to it would be missed.
        let identity = Self.statIdentity(at: path)
        queue.async { [weak self] in
            self?.startLocked(identity: identity)
        }
    }

    public func stop() {
        queue.async { [weak self] in
            self?.stopLocked()
        }
    }

    private func startLocked(identity: FileIdentity?) {
        guard !isStopped, !hasFired else { return }
        guard let identity else {
            // Binary is already missing at startup; treat as changed so caller can exit when idle.
            handleChangeDetectedLocked()
            return
        }
        initialIdentity = identity

        #if canImport(Darwin)
        // Watch the open vnode for immediate notification on unlink, overwrite, or rename.
        let fd = open(path, O_EVTONLY)
        if fd >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.delete, .write, .rename, .revoke],
                queue: queue
            )
            source.setEventHandler { [weak self] in
                self?.handleChangeDetectedLocked()
            }
            source.setCancelHandler {
                close(fd)
            }
            vnodeSource = source
            source.resume()
        }
        #endif

        // Periodic stat fallback catches parent-directory atomic swaps (e.g. renamex_np RENAME_SWAP)
        // even if the old bundle has not been unlinked yet.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let leewayMs = min(500, max(10, Int(pollInterval * 250)))
        timer.schedule(
            deadline: .now() + pollInterval,
            repeating: pollInterval,
            leeway: .milliseconds(leewayMs)
        )
        timer.setEventHandler { [weak self] in
            guard let self, !self.isStopped, !self.hasFired else { return }
            if Self.statIdentity(at: self.path) != self.initialIdentity {
                self.handleChangeDetectedLocked()
            }
        }
        pollTimer = timer
        timer.resume()
    }

    private func handleChangeDetectedLocked() {
        guard !isStopped, !hasFired, pendingSettle == nil else { return }

        if settleDelay <= 0 {
            fireNowLocked()
            return
        }

        let workItem = DispatchWorkItem { [weak self] in
            self?.fireNowLocked()
        }
        pendingSettle = workItem
        queue.asyncAfter(deadline: .now() + settleDelay, execute: workItem)
    }

    private func fireNowLocked() {
        guard !isStopped, !hasFired else { return }
        hasFired = true
        let callback = onChange
        stopLocked()
        DispatchQueue.global(qos: .utility).async {
            callback()
        }
    }

    private func stopLocked() {
        isStopped = true
        pendingSettle?.cancel()
        pendingSettle = nil
        pollTimer?.cancel()
        pollTimer = nil
        #if canImport(Darwin)
        vnodeSource?.cancel()
        vnodeSource = nil
        #endif
    }
}
