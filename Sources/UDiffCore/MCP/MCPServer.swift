import Foundation
#if canImport(Darwin)
import Darwin
#elseif os(Windows)
import ucrt
#endif

/// Lightweight stdio JSON-RPC 2.0 MCP server (`udiff --mcp`).
/// Exposes `open_diff`, `open_patch`, `review_diff`, `get_review`, and `get_latest_review` tools
/// for Antigravity and Claude Code, with MCP Tasks (`2025-11-25`) and `notifications/progress` support.
public final class MCPServer: @unchecked Sendable {
    public typealias DispatchRequest = @Sendable (IPCRequest) throws -> IPCResponse
    public typealias NotificationSink = @Sendable (String) -> Void

    private static let supportedProtocolVersions: Set<String> = [
        "2024-11-05",
        "2025-03-26",
        "2025-06-18",
        "2025-11-25"
    ]
    private static let defaultProtocolVersion = "2025-11-25"
    private static let defaultTaskTTLMs = 3_600_000 // 1 hour
    private static let defaultPollIntervalMs = 2_000

    private final class TaskEntry: @unchecked Sendable {
        let taskId: String
        var status: String // "working", "completed", "failed", "cancelled"
        var statusMessage: String?
        let createdAt: String
        var lastUpdatedAt: String
        let createdDate: Date
        let ttl: Int
        let pollInterval: Int
        var toolResult: [String: Any]?
        var waiters: [DispatchSemaphore] = []
        var completedDate: Date?
        var resultDelivered: Bool = false

        init(taskId: String, statusMessage: String?, now: Date, isoNow: String, ttl: Int, pollInterval: Int) {
            self.taskId = taskId
            self.status = "working"
            self.statusMessage = statusMessage
            self.createdAt = isoNow
            self.lastUpdatedAt = isoNow
            self.createdDate = now
            self.ttl = ttl
            self.pollInterval = pollInterval
        }

        var isTerminal: Bool {
            status == "completed" || status == "failed" || status == "cancelled"
        }

        func toTaskDictionary() -> [String: Any] {
            var dict: [String: Any] = [
                "taskId": taskId,
                "status": status,
                "createdAt": createdAt,
                "lastUpdatedAt": lastUpdatedAt,
                "ttl": ttl
            ]
            if let statusMessage {
                dict["statusMessage"] = statusMessage
            }
            if !isTerminal {
                dict["pollInterval"] = pollInterval
            }
            return dict
        }
    }

    private let dispatchRequest: DispatchRequest
    private let reviewStore: ReviewStore
    private let progressIntervalSeconds: TimeInterval
    private let taskResultGraceSeconds: TimeInterval
    private let onNotification: NotificationSink?

    private let writeLock = NSLock()
    private let taskLock = NSLock()
    private var tasks: [String: TaskEntry] = [:]
    private var isRunningStdio = false
    private var outputFD: Int32 = MCPServer.standardOutputFD
    private var inFlightRequests = 0
    private var exitRequested = false
    #if os(Windows)
    private static let standardOutputFD: Int32 = 1
    /// Wakes the stdio loop; non-nil only while the loop is running.
    private var inbox: StdioInbox?
    private var canWakeLoop: Bool { inbox != nil }
    #else
    private static let standardOutputFD: Int32 = STDOUT_FILENO
    private var wakeupWriteFD: Int32 = -1
    private var canWakeLoop: Bool { wakeupWriteFD >= 0 }
    #endif
    private var graceWakeupWorkItem: DispatchWorkItem?
    private let workQueue = DispatchQueue(label: "udiff.mcp.worker", qos: .userInitiated, attributes: .concurrent)
    private let progressQueue = DispatchQueue(label: "udiff.mcp.progress", qos: .utility)

    public init(
        reviewStore: ReviewStore = .shared,
        progressIntervalSeconds: TimeInterval = 30.0,
        taskResultGraceSeconds: TimeInterval = 5.0,
        onNotification: NotificationSink? = nil,
        dispatchRequest: @escaping DispatchRequest
    ) {
        self.reviewStore = reviewStore
        self.progressIntervalSeconds = max(0.01, progressIntervalSeconds)
        self.taskResultGraceSeconds = max(0.0, taskResultGraceSeconds)
        self.onNotification = onNotification
        self.dispatchRequest = dispatchRequest
    }

    /// Requests the stdio loop to exit cleanly as soon as no review sessions,
    /// in-flight tool calls, or active MCP tasks are running.
    public func requestGracefulExit() {
        taskLock.lock()
        exitRequested = true
        let graceDelay = triggerExitOrComputeGraceLocked()
        taskLock.unlock()
        if let graceDelay {
            scheduleGraceWakeup(after: graceDelay)
        }
    }

    private func writeStdoutLine(_ line: String) {
        writeLock.lock()
        defer { writeLock.unlock() }
        let fd = outputFD
        let data = Data((line + "\n").utf8)
        data.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return }
            var total = 0
            while total < buf.count {
                #if os(Windows)
                let n = Int(_write(fd, base.advanced(by: total), UInt32(min(buf.count - total, 1 << 20))))
                #else
                let n = Darwin.write(fd, base.advanced(by: total), buf.count - total)
                #endif
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                total += n
            }
        }
    }

    private func emitNotification(_ line: String) {
        if let onNotification {
            onNotification(line)
            return
        }
        writeLock.lock()
        let shouldWrite = isRunningStdio
        writeLock.unlock()
        if shouldWrite {
            writeStdoutLine(line)
        }
    }

    private static func iso8601Now(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    #if os(Windows)
    /// Hands stdin chunks from a blocking reader thread to the stdio loop. Windows can't `poll` an
    /// anonymous pipe, so the loop waits on this semaphore for either input or a wakeup.
    private final class StdioInbox: @unchecked Sendable {
        private let lock = NSLock()
        private let semaphore = DispatchSemaphore(value: 0)
        private var chunks: [Data] = []
        private var reachedEOF = false

        func wake() { semaphore.signal() }

        func push(_ chunk: Data?) {
            lock.lock()
            if let chunk { chunks.append(chunk) } else { reachedEOF = true }
            lock.unlock()
            semaphore.signal()
        }

        func wait() -> (data: Data, eof: Bool) {
            semaphore.wait()
            lock.lock()
            defer { lock.unlock() }
            let data = chunks.reduce(into: Data()) { $0.append($1) }
            chunks.removeAll()
            return (data, reachedEOF)
        }
    }

    public func runStdioLoop(inputFD: Int32 = 0, outputFD: Int32 = 1) {
        let inbox = StdioInbox()

        writeLock.lock()
        self.outputFD = outputFD
        isRunningStdio = true
        writeLock.unlock()

        taskLock.lock()
        self.inbox = inbox
        let preStartGraceDelay = triggerExitOrComputeGraceLocked()
        taskLock.unlock()
        if let preStartGraceDelay {
            scheduleGraceWakeup(after: preStartGraceDelay)
        }

        defer {
            taskLock.lock()
            self.inbox = nil
            graceWakeupWorkItem?.cancel()
            graceWakeupWorkItem = nil
            taskLock.unlock()

            writeLock.lock()
            isRunningStdio = false
            self.outputFD = Self.standardOutputFD
            writeLock.unlock()
        }

        let reader = Thread {
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let n = Int(_read(inputFD, &buffer, UInt32(buffer.count)))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { break }
                inbox.push(Data(buffer[0..<n]))
            }
            inbox.push(nil)
        }
        reader.start()

        var lineBuffer = Data()
        while !canExitNow() {
            let (data, eof) = inbox.wait()
            lineBuffer.append(data)
            while let newlineIndex = lineBuffer.firstIndex(of: 0x0A) {
                let line = String(decoding: lineBuffer[..<newlineIndex], as: UTF8.self)
                lineBuffer.removeSubrange(...newlineIndex)
                dispatchStdioLine(line)
            }
            if eof {
                if !lineBuffer.isEmpty {
                    dispatchStdioLine(String(decoding: lineBuffer, as: UTF8.self))
                }
                break
            }
        }
    }
    #else
    public func runStdioLoop(inputFD: Int32 = STDIN_FILENO, outputFD: Int32 = STDOUT_FILENO) {
        var wakeupPipe: [Int32] = [-1, -1]
        let hasWakeupPipe = (pipe(&wakeupPipe) == 0)
        if hasWakeupPipe {
            for fd in wakeupPipe {
                let flags = fcntl(fd, F_GETFL)
                if flags >= 0 {
                    _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
                }
                let fdFlags = fcntl(fd, F_GETFD)
                if fdFlags >= 0 {
                    _ = fcntl(fd, F_SETFD, fdFlags | FD_CLOEXEC)
                }
            }
        }

        writeLock.lock()
        self.outputFD = outputFD
        isRunningStdio = true
        writeLock.unlock()

        taskLock.lock()
        if hasWakeupPipe {
            wakeupWriteFD = wakeupPipe[1]
        }
        let preStartGraceDelay = triggerExitOrComputeGraceLocked()
        taskLock.unlock()
        if let preStartGraceDelay {
            scheduleGraceWakeup(after: preStartGraceDelay)
        }

        defer {
            taskLock.lock()
            wakeupWriteFD = -1
            graceWakeupWorkItem?.cancel()
            graceWakeupWorkItem = nil
            taskLock.unlock()

            if hasWakeupPipe {
                close(wakeupPipe[0])
                close(wakeupPipe[1])
            }

            writeLock.lock()
            isRunningStdio = false
            self.outputFD = STDOUT_FILENO
            writeLock.unlock()
        }

        var lineBuffer = Data()
        var readBuf = [UInt8](repeating: 0, count: 4096)

        while true {
            if canExitNow() { break }

            var pollFDs: [pollfd] = [
                pollfd(fd: inputFD, events: Int16(POLLIN), revents: 0)
            ]
            if hasWakeupPipe {
                pollFDs.append(pollfd(fd: wakeupPipe[0], events: Int16(POLLIN), revents: 0))
            }

            let ready = poll(&pollFDs, nfds_t(pollFDs.count), -1)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }

            if hasWakeupPipe && (pollFDs[1].revents & Int16(POLLIN)) != 0 {
                var drain = [UInt8](repeating: 0, count: 64)
                while Darwin.read(wakeupPipe[0], &drain, drain.count) > 0 {}
            }

            let inputEvents = pollFDs[0].revents
            if (inputEvents & Int16(POLLNVAL)) != 0 {
                break
            }
            if (inputEvents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                let n = Darwin.read(inputFD, &readBuf, readBuf.count)
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 {
                    if !lineBuffer.isEmpty {
                        dispatchStdioLine(String(decoding: lineBuffer, as: UTF8.self))
                    }
                    break
                }

                lineBuffer.append(contentsOf: readBuf[0..<n])
                while let newlineIndex = lineBuffer.firstIndex(of: 0x0A) {
                    let lineData = lineBuffer[..<newlineIndex]
                    lineBuffer.removeSubrange(...newlineIndex)
                    dispatchStdioLine(String(decoding: lineData, as: UTF8.self))
                }
            }

            if canExitNow() { break }
        }
    }

    #endif

    private func dispatchStdioLine(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return }

        // Run potentially blocking calls (`tools/call`, `tasks/result`) asynchronously
        // so `ping`, `tasks/get`, `tasks/list`, and `tasks/cancel` stay responsive.
        if shouldDispatchConcurrently(trimmed) {
            taskLock.lock()
            inFlightRequests += 1
            taskLock.unlock()

            workQueue.async { [weak self] in
                guard let self else { return }
                defer {
                    self.finishInFlightRequest()
                }
                if let responseLine = self.handleMessageLine(trimmed) {
                    self.writeStdoutLine(responseLine)
                }
            }
        } else if let responseLine = handleMessageLine(trimmed) {
            writeStdoutLine(responseLine)
            checkAndTriggerExitIfReady()
        }
    }

    private func canExitNow() -> Bool {
        taskLock.lock()
        defer { taskLock.unlock() }
        return canExitNowLocked()
    }

    private func canExitNowLocked(now: Date = Date()) -> Bool {
        guard exitRequested else { return false }
        if inFlightRequests > 0 { return false }
        for entry in tasks.values {
            if !entry.isTerminal { return false }
            if !entry.resultDelivered,
               let completedDate = entry.completedDate,
               now.timeIntervalSince(completedDate) < taskResultGraceSeconds {
                return false
            }
        }
        return true
    }

    /// Must be called while holding `taskLock`. Signals the non-blocking wakeup pipe
    /// immediately under the lock (preventing FD-close reuse races) if ready to exit,
    /// or returns a grace delay if only waiting on undelivered terminal task results.
    private func triggerExitOrComputeGraceLocked(now: Date = Date()) -> TimeInterval? {
        guard exitRequested else { return nil }
        if canExitNowLocked(now: now) {
            wakeStdioLoopLocked()
            return nil
        }
        guard inFlightRequests == 0 else { return nil }
        var maxRemainingGrace: TimeInterval = 0
        for entry in tasks.values {
            if !entry.isTerminal { return nil }
            if !entry.resultDelivered, let completedDate = entry.completedDate {
                let remaining = taskResultGraceSeconds - now.timeIntervalSince(completedDate)
                if remaining > maxRemainingGrace {
                    maxRemainingGrace = remaining
                }
            }
        }
        return maxRemainingGrace > 0 ? maxRemainingGrace : nil
    }

    private func scheduleGraceWakeup(after delay: TimeInterval) {
        taskLock.lock()
        guard exitRequested, canWakeLoop else {
            taskLock.unlock()
            return
        }
        graceWakeupWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.checkAndTriggerExitIfReady()
        }
        graceWakeupWorkItem = item
        taskLock.unlock()
        progressQueue.asyncAfter(deadline: .now() + delay + 0.01, execute: item)
    }

    private func checkAndTriggerExitIfReady() {
        taskLock.lock()
        let graceDelay = triggerExitOrComputeGraceLocked()
        taskLock.unlock()
        if let graceDelay {
            scheduleGraceWakeup(after: graceDelay)
        }
    }

    private func finishInFlightRequest() {
        taskLock.lock()
        inFlightRequests = max(0, inFlightRequests - 1)
        let graceDelay = triggerExitOrComputeGraceLocked()
        taskLock.unlock()
        if let graceDelay {
            scheduleGraceWakeup(after: graceDelay)
        }
    }

    private func wakeStdioLoopLocked() {
        #if os(Windows)
        inbox?.wake()
        #else
        guard wakeupWriteFD >= 0 else { return }
        var byte: UInt8 = 1
        _ = Darwin.write(wakeupWriteFD, &byte, 1)
        #endif
    }

    private func shouldDispatchConcurrently(_ line: String) -> Bool {
        guard let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = json["method"] as? String else {
            return false
        }
        return method == "tools/call" || method == "tasks/result"
    }

    public func handleMessageLine(_ line: String) -> String? {
        guard let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return encodeJSONRPCError(id: nil, code: -32700, message: "Parse error")
        }

        let id = json["id"]
        guard let method = json["method"] as? String else {
            return encodeJSONRPCError(id: id, code: -32600, message: "Invalid Request")
        }

        // Notifications have no id and expect no response
        if id == nil {
            return nil
        }

        let params = json["params"] as? [String: Any] ?? [:]

        switch method {
        case "initialize":
            let requestedVersion = params["protocolVersion"] as? String
            let negotiatedVersion: String
            if let requestedVersion, Self.supportedProtocolVersions.contains(requestedVersion) {
                negotiatedVersion = requestedVersion
            } else {
                negotiatedVersion = Self.defaultProtocolVersion
            }
            let result: [String: Any] = [
                "protocolVersion": negotiatedVersion,
                "capabilities": [
                    "tools": [:],
                    "tasks": [
                        "list": [:],
                        "cancel": [:],
                        "requests": [
                            "tools": [
                                "call": [:]
                            ]
                        ]
                    ]
                ],
                "serverInfo": [
                    "name": "udiff",
                    "title": "μdiff",
                    "version": UDiffVersion.current
                ]
            ]
            return encodeJSONRPCResult(id: id, result: result)

        case "ping":
            return encodeJSONRPCResult(id: id, result: [:])

        case "tools/list":
            let result: [String: Any] = ["tools": toolDefinitions()]
            return encodeJSONRPCResult(id: id, result: result)

        case "tools/call":
            return handleToolCall(id: id, params: params)

        case "tasks/get":
            return handleTaskGet(id: id, params: params)

        case "tasks/result":
            return handleTaskResult(id: id, params: params)

        case "tasks/list":
            return handleTaskList(id: id)

        case "tasks/cancel":
            return handleTaskCancel(id: id, params: params)

        default:
            return encodeJSONRPCError(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private func toolDefinitions() -> [[String: Any]] {
        [
            [
                "name": "open_diff",
                "title": "Open diff in μdiff",
                "description": "Open a native side-by-side diff window in μdiff for a local or remote git repository (working tree, commit, or commit range), or a GitHub pull request (showing each PR commit individually via gh CLI credentials). Returns immediately unless wait_for_review is true.",
                "annotations": [
                    "title": "Open diff in μdiff",
                    "readOnlyHint": true
                ],
                "execution": [
                    "taskSupport": "optional"
                ],
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "repo": [
                            "type": "string",
                            "description": "Local repository path or remote git / GitHub PR URL (e.g. /path/to/repo or https://github.com/org/repo/pull/123; also accepts owner/repo when used with 'pr'). Defaults to current working directory if omitted."
                        ],
                        "rev": [
                            "type": "string",
                            "description": "Optional commit SHA, branch, or commit range (e.g. HEAD, main..feature, HEAD~3..HEAD). Omit for working tree changes."
                        ],
                        "pr": [
                            "type": "string",
                            "description": "Optional GitHub pull request URL, owner/repo#number, or PR number (uses gh CLI credentials and lists each PR commit individually)."
                        ],
                        "title": [
                            "type": "string",
                            "description": "Optional window/tab title."
                        ],
                        "context_lines": [
                            "type": "integer",
                            "description": "Number of unchanged context lines around each change (default 6)."
                        ],
                        "wait_for_review": [
                            "type": "boolean",
                            "description": "If true, waits until the user submits their review or closes the tab and returns any inline review comments."
                        ]
                    ]
                ]
            ],
            [
                "name": "open_patch",
                "title": "Open patch in μdiff",
                "description": "Open a .diff or .patch file (or raw unified diff text) in the native μdiff viewer.",
                "annotations": [
                    "title": "Open patch in μdiff",
                    "readOnlyHint": true
                ],
                "execution": [
                    "taskSupport": "optional"
                ],
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "path": [
                            "type": "string",
                            "description": "Absolute path to a .diff or .patch file."
                        ],
                        "diff_text": [
                            "type": "string",
                            "description": "Raw unified diff text (used when path is not provided)."
                        ],
                        "title": [
                            "type": "string",
                            "description": "Optional window/tab title."
                        ],
                        "context_lines": [
                            "type": "integer",
                            "description": "Number of unchanged context lines around each change (default 6)."
                        ],
                        "wait_for_review": [
                            "type": "boolean",
                            "description": "If true, waits until the user submits their review or closes the tab and returns inline review comments."
                        ]
                    ]
                ]
            ],
            [
                "name": "review_diff",
                "title": "Review diff in μdiff",
                "description": "Open a diff in μdiff and wait for the user to inspect it, leave inline review comments, and click Submit Review. Returns structured review comments. Supports MCP Tasks for non-blocking background execution, and submitted reviews are also persisted to disk for retrieval via get_review / get_latest_review.",
                "annotations": [
                    "title": "Review diff in μdiff",
                    "readOnlyHint": true
                ],
                "execution": [
                    "taskSupport": "optional"
                ],
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "repo": [
                            "type": "string",
                            "description": "Local repository path or remote git / GitHub PR URL (also accepts owner/repo when used with 'pr')."
                        ],
                        "rev": [
                            "type": "string",
                            "description": "Optional commit or range (e.g. main..HEAD). Omit for working tree."
                        ],
                        "pr": [
                            "type": "string",
                            "description": "Optional GitHub pull request URL, owner/repo#number, or PR number (uses gh CLI credentials)."
                        ],
                        "patch_path": [
                            "type": "string",
                            "description": "Optional path to a .diff or .patch file instead of a git repo."
                        ],
                        "title": [
                            "type": "string",
                            "description": "Optional review title shown in μdiff."
                        ]
                    ]
                ]
            ],
            [
                "name": "get_review",
                "title": "Get μdiff review",
                "description": "Fetch a previously submitted μdiff review by its review ID from persistent local storage (useful if the host restarted mid-review or to re-read an earlier review).",
                "annotations": [
                    "title": "Get μdiff review",
                    "readOnlyHint": true,
                    "idempotentHint": true
                ],
                "inputSchema": [
                    "type": "object",
                    "required": ["id"],
                    "properties": [
                        "id": [
                            "type": "string",
                            "description": "The review ID (or MCP task ID) returned when the review was created or submitted."
                        ]
                    ]
                ]
            ],
            [
                "name": "get_latest_review",
                "title": "Get latest μdiff review",
                "description": "Fetch the most recently submitted μdiff review (or list recent reviews when limit > 1) from persistent local storage, optionally filtered by repository path or substring.",
                "annotations": [
                    "title": "Get latest μdiff review",
                    "readOnlyHint": true,
                    "idempotentHint": true
                ],
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "repo": [
                            "type": "string",
                            "description": "Optional repository path or substring to filter reviews by source/title."
                        ],
                        "limit": [
                            "type": "integer",
                            "description": "Number of recent reviews to return (default 1 returns full comments; > 1 returns a summary list with review IDs, up to 20)."
                        ]
                    ]
                ]
            ]
        ]
    }

    // MARK: - Tool Calls

    private func handleToolCall(id: Any?, params: [String: Any]) -> String {
        guard let toolName = params["name"] as? String else {
            return encodeJSONRPCError(id: id, code: -32602, message: "Missing tool name")
        }
        let args = params["arguments"] as? [String: Any] ?? [:]
        let taskParams = params["task"] as? [String: Any]

        // Instant local review-store tools (taskSupport = forbidden)
        if toolName == "get_review" || toolName == "get_latest_review" {
            if taskParams != nil {
                return encodeJSONRPCError(id: id, code: -32601, message: "Tool '\(toolName)' does not support task-augmented execution")
            }
            if toolName == "get_review" {
                return handleGetReview(id: id, args: args)
            } else {
                return handleGetLatestReview(id: id, args: args)
            }
        }

        let taskID = UUID().uuidString
        let request: IPCRequest
        switch buildIPCRequest(toolName: toolName, args: args, requestID: taskID) {
        case .success(let req):
            request = req
        case .failure(let err):
            switch err {
            case .unknownTool(let name):
                return encodeJSONRPCError(id: id, code: -32602, message: "Unknown tool: \(name)")
            case .toolError(let message):
                return encodeToolError(id: id, message: message)
            }
        }

        // Task-augmented execution (MCP 2025-11-25 Tasks)
        if let taskParams {
            return startBackgroundTask(id: id, taskID: taskID, request: request, taskParams: taskParams)
        }

        // Synchronous execution with optional `notifications/progress` keepalive heartbeats
        let progressToken = (params["_meta"] as? [String: Any])?["progressToken"]
        let stopProgress = startProgressHeartbeatIfNeeded(
            waitForReview: request.waitForReview,
            progressToken: progressToken
        )
        defer { stopProgress?() }

        let toolResult = executeIPCRequest(request)
        return encodeJSONRPCResult(id: id, result: toolResult)
    }

    private enum BuildRequestError: Error {
        case unknownTool(String)
        case toolError(String)
    }

    private func buildIPCRequest(
        toolName: String,
        args: [String: Any],
        requestID: String
    ) -> Result<IPCRequest, BuildRequestError> {
        switch toolName {
        case "open_diff":
            let repo = (args["repo"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rev = args["rev"] as? String
            let pr = (args["pr"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = args["title"] as? String
            let contextLines = args["context_lines"] as? Int
            let wait = (args["wait_for_review"] as? Bool) ?? false

            let source: DiffSourceSpec
            if let pr, !pr.isEmpty {
                source = makePRSource(pr: pr, repo: repo)
            } else {
                source = makeRepoSource(repo: repo, rev: rev)
            }
            return .success(IPCRequest(
                id: requestID,
                source: source,
                title: title,
                contextLines: contextLines,
                waitForReview: wait
            ))

        case "open_patch":
            let title = args["title"] as? String
            let contextLines = args["context_lines"] as? Int
            let wait = (args["wait_for_review"] as? Bool) ?? false

            let source: DiffSourceSpec
            if let path = args["path"] as? String, !path.isEmpty {
                source = .patchFile(path: resolveLocalPath(path))
            } else if let text = args["diff_text"] as? String, !text.isEmpty {
                source = .rawDiff(text: text, title: title ?? "Patch")
            } else {
                return .failure(.toolError("Provide either 'path' or 'diff_text'."))
            }

            return .success(IPCRequest(
                id: requestID,
                source: source,
                title: title,
                contextLines: contextLines,
                waitForReview: wait
            ))

        case "review_diff":
            let title = args["title"] as? String
            let source: DiffSourceSpec
            if let patchPath = args["patch_path"] as? String, !patchPath.isEmpty {
                source = .patchFile(path: resolveLocalPath(patchPath))
            } else if let pr = (args["pr"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !pr.isEmpty {
                let repo = (args["repo"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                source = makePRSource(pr: pr, repo: repo)
            } else {
                let repo = (args["repo"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let rev = args["rev"] as? String
                source = makeRepoSource(repo: repo, rev: rev)
            }

            return .success(IPCRequest(
                id: requestID,
                source: source,
                title: title,
                contextLines: nil,
                waitForReview: true
            ))

        default:
            return .failure(.unknownTool(toolName))
        }
    }

    private func executeIPCRequest(_ request: IPCRequest, relatedTaskID: String? = nil) -> [String: Any] {
        do {
            let response = try dispatchRequest(request)
            if !response.ok {
                return makeToolResult(
                    text: response.error ?? "μdiff failed to open diff",
                    isError: true,
                    relatedTaskID: relatedTaskID
                )
            }

            let text: String
            if let review = response.review {
                text = formatReviewText(review)
            } else {
                text = "Opened diff in μdiff."
            }

            return makeToolResult(text: text, isError: false, relatedTaskID: relatedTaskID)
        } catch {
            return makeToolResult(
                text: error.localizedDescription,
                isError: true,
                relatedTaskID: relatedTaskID
            )
        }
    }

    private func makeToolResult(text: String, isError: Bool, relatedTaskID: String? = nil) -> [String: Any] {
        var result: [String: Any] = [
            "content": [
                ["type": "text", "text": text]
            ],
            "isError": isError
        ]
        if let relatedTaskID {
            result["_meta"] = [
                "io.modelcontextprotocol/related-task": [
                    "taskId": relatedTaskID
                ]
            ]
        }
        return result
    }

    private func formatReviewText(_ review: ReviewSessionResult) -> String {
        review.toMarkdown() + "\n\n---\nJSON:\n```json\n" + review.toJSON() + "\n```"
    }

    // MARK: - Review Store Tools

    private func handleGetReview(id: Any?, args: [String: Any]) -> String {
        guard let reviewID = (args["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !reviewID.isEmpty else {
            return encodeToolError(id: id, message: "Missing required 'id' parameter.")
        }
        guard ReviewStore.isValidReviewID(reviewID) else {
            return encodeToolError(id: id, message: "Invalid review ID '\(reviewID)'.")
        }
        guard let review = reviewStore.load(id: reviewID) else {
            return encodeToolError(id: id, message: "No saved review found with ID '\(reviewID)'.")
        }
        return encodeJSONRPCResult(id: id, result: makeToolResult(text: formatReviewText(review), isError: false))
    }

    private func handleGetLatestReview(id: Any?, args: [String: Any]) -> String {
        let repo = (args["repo"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestedLimit = (args["limit"] as? Int) ?? 1
        let limit = max(1, min(20, requestedLimit))

        let reviews = reviewStore.list(limit: limit, repoFilter: repo)
        guard !reviews.isEmpty else {
            let suffix = (repo?.isEmpty == false) ? " matching '\(repo!)'" : ""
            return encodeJSONRPCResult(
                id: id,
                result: makeToolResult(text: "No saved μdiff reviews found\(suffix).", isError: false)
            )
        }

        if limit == 1, let latest = reviews.first {
            return encodeJSONRPCResult(id: id, result: makeToolResult(text: formatReviewText(latest), isError: false))
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]

        var lines: [String] = ["# Recent μdiff Reviews (\(reviews.count))", ""]
        var summaryItems: [[String: Any]] = []
        for review in reviews {
            let iso = formatter.string(from: review.submittedAt)
            lines.append("- `\(review.id)` — **\(review.title)** (\(review.status), \(review.comments.count) comment\(review.comments.count == 1 ? "" : "s"), \(iso))")
            lines.append("  Source: `\(review.source)`")
            summaryItems.append([
                "id": review.id,
                "title": review.title,
                "source": review.source,
                "status": review.status,
                "commentCount": review.comments.count,
                "submittedAt": iso
            ])
        }

        let jsonStr: String
        if let data = try? JSONSerialization.data(withJSONObject: summaryItems, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            jsonStr = str
        } else {
            jsonStr = "[]"
        }
        let text = lines.joined(separator: "\n") + "\n\n---\nJSON:\n```json\n" + jsonStr + "\n```"
        return encodeJSONRPCResult(id: id, result: makeToolResult(text: text, isError: false))
    }

    // MARK: - MCP Tasks (2025-11-25)

    private func startBackgroundTask(
        id: Any?,
        taskID: String,
        request: IPCRequest,
        taskParams: [String: Any]
    ) -> String {
        let now = Date()
        let isoNow = Self.iso8601Now(now)
        let requestedTTL = taskParams["ttl"] as? Int
        let ttl = max(1_000, requestedTTL ?? Self.defaultTaskTTLMs)
        let statusMsg = request.waitForReview
            ? "Opened diff in μdiff; waiting for user to submit review."
            : "Opening diff in μdiff..."

        let entry = TaskEntry(
            taskId: taskID,
            statusMessage: statusMsg,
            now: now,
            isoNow: isoNow,
            ttl: ttl,
            pollInterval: Self.defaultPollIntervalMs
        )

        taskLock.lock()
        pruneExpiredTasksLocked(now: now)
        tasks[taskID] = entry
        let initialTaskDict = entry.toTaskDictionary()
        taskLock.unlock()

        workQueue.async { [weak self] in
            guard let self else { return }
            let toolResult = self.executeIPCRequest(request, relatedTaskID: taskID)
            let isError = (toolResult["isError"] as? Bool) ?? false

            var waitersToSignal: [DispatchSemaphore] = []
            var notificationTaskDict: [String: Any]?

            self.taskLock.lock()
            if let existing = self.tasks[taskID], !existing.isTerminal {
                existing.status = isError ? "failed" : "completed"
                existing.statusMessage = isError
                    ? "μdiff review failed."
                    : "Review finished."
                let finishedAt = Date()
                existing.lastUpdatedAt = Self.iso8601Now(finishedAt)
                existing.completedDate = finishedAt
                existing.toolResult = toolResult
                waitersToSignal = existing.waiters
                existing.waiters.removeAll()
                notificationTaskDict = existing.toTaskDictionary()
            }
            self.taskLock.unlock()

            if let notificationTaskDict {
                self.emitTaskStatusNotification(notificationTaskDict)
            }
            for waiter in waitersToSignal {
                waiter.signal()
            }
            self.checkAndTriggerExitIfReady()
        }

        let immediateResponse = request.waitForReview
            ? "Opened diff in μdiff (review/task ID: \(taskID)). Waiting for the user to submit their review."
            : "Opening diff in μdiff (task ID: \(taskID))."

        let createResult: [String: Any] = [
            "task": initialTaskDict,
            "_meta": [
                "io.modelcontextprotocol/model-immediate-response": immediateResponse
            ]
        ]
        return encodeJSONRPCResult(id: id, result: createResult)
    }

    private func pruneExpiredTasksLocked(now: Date = Date()) {
        tasks = tasks.filter { _, entry in
            guard entry.isTerminal else { return true }
            let expiry = entry.createdDate.addingTimeInterval(TimeInterval(entry.ttl) / 1000.0)
            return now < expiry
        }
    }

    private func handleTaskGet(id: Any?, params: [String: Any]) -> String {
        guard let taskID = params["taskId"] as? String, !taskID.isEmpty else {
            return encodeJSONRPCError(id: id, code: -32602, message: "Missing taskId")
        }
        taskLock.lock()
        pruneExpiredTasksLocked()
        let taskDict = tasks[taskID]?.toTaskDictionary()
        taskLock.unlock()

        guard let taskDict else {
            return encodeJSONRPCError(id: id, code: -32602, message: "Unknown taskId: \(taskID)")
        }
        return encodeJSONRPCResult(id: id, result: taskDict)
    }

    private func handleTaskList(id: Any?) -> String {
        taskLock.lock()
        pruneExpiredTasksLocked()
        let sorted = tasks.values
            .sorted { $0.createdDate > $1.createdDate }
            .map { $0.toTaskDictionary() }
        taskLock.unlock()

        return encodeJSONRPCResult(id: id, result: ["tasks": sorted])
    }

    private func handleTaskCancel(id: Any?, params: [String: Any]) -> String {
        guard let taskID = params["taskId"] as? String, !taskID.isEmpty else {
            return encodeJSONRPCError(id: id, code: -32602, message: "Missing taskId")
        }

        var waitersToSignal: [DispatchSemaphore] = []
        var updatedTaskDict: [String: Any]?
        var errorMessage: String?

        taskLock.lock()
        if let entry = tasks[taskID] {
            if entry.isTerminal {
                errorMessage = "Cannot cancel task in terminal status '\(entry.status)'"
            } else {
                entry.status = "cancelled"
                entry.statusMessage = "The task was cancelled by request."
                let cancelledAt = Date()
                entry.lastUpdatedAt = Self.iso8601Now(cancelledAt)
                entry.completedDate = cancelledAt
                entry.resultDelivered = true
                waitersToSignal = entry.waiters
                entry.waiters.removeAll()
                updatedTaskDict = entry.toTaskDictionary()
            }
        } else {
            errorMessage = "Unknown taskId: \(taskID)"
        }
        taskLock.unlock()

        for waiter in waitersToSignal {
            waiter.signal()
        }

        if let errorMessage {
            return encodeJSONRPCError(id: id, code: -32602, message: errorMessage)
        }
        if let updatedTaskDict {
            emitTaskStatusNotification(updatedTaskDict)
            return encodeJSONRPCResult(id: id, result: updatedTaskDict)
        }
        return encodeJSONRPCError(id: id, code: -32603, message: "Internal error")
    }

    private func handleTaskResult(id: Any?, params: [String: Any]) -> String {
        guard let taskID = params["taskId"] as? String, !taskID.isEmpty else {
            return encodeJSONRPCError(id: id, code: -32602, message: "Missing taskId")
        }

        var semaphore: DispatchSemaphore?
        taskLock.lock()
        guard let entry = tasks[taskID] else {
            taskLock.unlock()
            return encodeJSONRPCError(id: id, code: -32602, message: "Unknown taskId: \(taskID)")
        }
        if !entry.isTerminal {
            let sem = DispatchSemaphore(value: 0)
            entry.waiters.append(sem)
            semaphore = sem
        }
        taskLock.unlock()

        semaphore?.wait()

        taskLock.lock()
        let finalStatus = tasks[taskID]?.status
        let finalResult = tasks[taskID]?.toolResult
        tasks[taskID]?.resultDelivered = true
        taskLock.unlock()

        if finalStatus == "cancelled" {
            return encodeJSONRPCError(id: id, code: -32602, message: "Task \(taskID) was cancelled")
        }
        if let finalResult {
            return encodeJSONRPCResult(id: id, result: finalResult)
        }
        return encodeJSONRPCError(id: id, code: -32603, message: "Task result unavailable for \(taskID)")
    }

    private func emitTaskStatusNotification(_ taskDict: [String: Any]) {
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "method": "notifications/tasks/status",
            "params": taskDict
        ]
        emitNotification(serializeJSON(payload))
    }

    // MARK: - Progress Keepalives

    private func startProgressHeartbeatIfNeeded(
        waitForReview: Bool,
        progressToken: Any?
    ) -> (() -> Void)? {
        guard waitForReview, let progressToken else { return nil }
        guard progressToken is String || progressToken is Int || progressToken is NSNumber else {
            return nil
        }

        let timer = DispatchSource.makeTimerSource(queue: progressQueue)
        let interval = progressIntervalSeconds
        final class HeartbeatState: @unchecked Sendable {
            var count = 0
            var stopped = false
        }
        let state = HeartbeatState()

        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self, !state.stopped else { return }
            state.count += 1
            let payload: [String: Any] = [
                "jsonrpc": "2.0",
                "method": "notifications/progress",
                "params": [
                    "progressToken": progressToken,
                    "progress": state.count,
                    "message": "Waiting for user to submit review in μdiff..."
                ]
            ]
            self.emitNotification(self.serializeJSON(payload))
        }
        timer.resume()
        let queue = progressQueue
        return {
            queue.sync {
                state.stopped = true
                timer.cancel()
            }
        }
    }

    // MARK: - Source Resolution & JSON-RPC Helpers

    private func makePRSource(pr: String, repo: String?) -> DiffSourceSpec {
        guard let repo, !repo.isEmpty else {
            return .githubPR(reference: pr, repo: FileManager.default.currentDirectoryPath)
        }
        let candidatePath = resolveLocalPath(repo)
        var isDir: ObjCBool = false
        if !repo.contains("://"),
           !repo.hasPrefix("git@"),
           FileManager.default.fileExists(atPath: candidatePath, isDirectory: &isDir),
           isDir.boolValue {
            return .githubPR(reference: pr, repo: candidatePath)
        }
        return .githubPR(reference: pr, repo: repo)
    }

    private func makeRepoSource(repo: String?, rev: String?) -> DiffSourceSpec {
        let target = (repo?.isEmpty == false) ? repo! : FileManager.default.currentDirectoryPath
        if target.hasPrefix("http://") || target.hasPrefix("https://") || target.hasPrefix("git@") || target.hasPrefix("ssh://") {
            if rev == nil, GitHubPRLoader.parseURL(target) != nil {
                return .githubPR(reference: target, repo: nil)
            }
            return .gitRemote(url: target, revSpec: rev)
        }
        return .gitLocal(repoPath: resolveLocalPath(target), revSpec: rev)
    }

    private func resolveLocalPath(_ path: String) -> String {
        UDiffPlatform.resolvePath(path, relativeTo: FileManager.default.currentDirectoryPath)
    }

    private func encodeToolError(id: Any?, message: String) -> String {
        return encodeJSONRPCResult(id: id, result: makeToolResult(text: message, isError: true))
    }

    private func encodeJSONRPCResult(id: Any?, result: [String: Any]) -> String {
        var payload: [String: Any] = [
            "jsonrpc": "2.0",
            "result": result
        ]
        if let id { payload["id"] = id }
        return serializeJSON(payload)
    }

    private func encodeJSONRPCError(id: Any?, code: Int, message: String) -> String {
        var payload: [String: Any] = [
            "jsonrpc": "2.0",
            "error": [
                "code": code,
                "message": message
            ]
        ]
        if let id { payload["id"] = id }
        return serializeJSON(payload)
    }

    private func serializeJSON(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]),
              let str = String(data: data, encoding: .utf8) else {
            return "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32603,\"message\":\"Serialization error\"}}"
        }
        return str
    }
}
