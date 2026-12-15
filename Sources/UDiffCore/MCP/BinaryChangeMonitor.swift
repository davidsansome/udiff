import Foundation
import Darwin

/// Monitors an executable path on disk and invokes `onChange` once when the file
/// is modified, replaced (including atomic parent-directory swaps), renamed, or deleted.
public final class BinaryChangeMonitor: @unchecked Sendable {
    public struct FileIdentity: Equatable, Sendable {
        public let device: dev_t
        public let inode: ino_t
        public let mtimeSec: Int
        public let mtimeNsec: Int
        public let size: off_t
    }

    private let path: String
    private let pollInterval: TimeInterval
    private let settleDelay: TimeInterval
    private let onChange: @Sendable () -> Void

    private let queue = DispatchQueue(label: "udiff.binary.monitor", qos: .utility)
    private var initialIdentity: FileIdentity?
    private var vnodeSource: DispatchSourceFileSystemObject?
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
        vnodeSource?.cancel()
    }

    /// Resolves the current process's executable path (following symlinks).
    public static func currentExecutablePath() -> String? {
        guard let raw = Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments.first,
              !raw.isEmpty else {
            return nil
        }
        return URL(fileURLWithPath: raw).resolvingSymlinksInPath().path
    }

    /// Reads the `stat` identity of the file at `path`, or `nil` if inaccessible.
    public static func statIdentity(at path: String) -> FileIdentity? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return FileIdentity(
            device: st.st_dev,
            inode: st.st_ino,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            size: st.st_size
        )
    }

    public func start() {
        queue.async { [weak self] in
            self?.startLocked()
        }
    }

    public func stop() {
        queue.async { [weak self] in
            self?.stopLocked()
        }
    }

    private func startLocked() {
        guard !isStopped, !hasFired else { return }
        guard let identity = Self.statIdentity(at: path) else {
            // Binary is already missing at startup; treat as changed so caller can exit when idle.
            handleChangeDetectedLocked()
            return
        }
        initialIdentity = identity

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
        vnodeSource?.cancel()
        vnodeSource = nil
    }
}
