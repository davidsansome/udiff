import Foundation

/// Lightweight stdio JSON-RPC 2.0 MCP server (`udiff --mcp`).
/// Exposes `open_diff`, `open_patch`, and `review_diff` tools for Antigravity and Claude Code.
public final class MCPServer: @unchecked Sendable {
    public typealias DispatchRequest = @Sendable (IPCRequest) throws -> IPCResponse

    private let dispatchRequest: DispatchRequest
    private let writeLock = NSLock()
    private let workQueue = DispatchQueue(label: "udiff.mcp.worker", qos: .userInitiated, attributes: .concurrent)

    public init(dispatchRequest: @escaping DispatchRequest) {
        self.dispatchRequest = dispatchRequest
    }

    private func writeStdoutLine(_ line: String) {
        writeLock.lock()
        defer { writeLock.unlock() }
        try? FileHandle.standardOutput.write(contentsOf: Data((line + "\n").utf8))
        fflush(stdout)
    }

    public func runStdioLoop() {
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            // Run tools/call asynchronously so `ping` and concurrent requests stay responsive
            if trimmed.contains("\"tools/call\"") {
                workQueue.async { [weak self] in
                    if let responseLine = self?.handleMessageLine(trimmed) {
                        self?.writeStdoutLine(responseLine)
                    }
                }
            } else if let responseLine = handleMessageLine(trimmed) {
                writeStdoutLine(responseLine)
            }
        }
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
            let result: [String: Any] = [
                "protocolVersion": "2024-11-05",
                "capabilities": [
                    "tools": [:]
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

        default:
            return encodeJSONRPCError(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private func toolDefinitions() -> [[String: Any]] {
        [
            [
                "name": "open_diff",
                "description": "Open a native macOS side-by-side diff window in μdiff for a local or remote git repository (working tree, commit, or commit range), or a GitHub pull request (showing each PR commit individually via gh CLI credentials). Returns immediately unless wait_for_review is true.",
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
                "description": "Open a .diff or .patch file (or raw unified diff text) in the native macOS μdiff viewer.",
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
                "description": "Open a diff in μdiff and wait for the user to inspect it, leave inline review comments, and click Submit Review. Returns structured review comments.",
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
            ]
        ]
    }

    private func handleToolCall(id: Any?, params: [String: Any]) -> String {
        guard let toolName = params["name"] as? String else {
            return encodeJSONRPCError(id: id, code: -32602, message: "Missing tool name")
        }
        let args = params["arguments"] as? [String: Any] ?? [:]

        let request: IPCRequest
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
            request = IPCRequest(
                source: source,
                title: title,
                contextLines: contextLines,
                waitForReview: wait
            )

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
                return encodeToolError(id: id, message: "Provide either 'path' or 'diff_text'.")
            }

            request = IPCRequest(
                source: source,
                title: title,
                contextLines: contextLines,
                waitForReview: wait
            )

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

            request = IPCRequest(
                source: source,
                title: title,
                contextLines: nil,
                waitForReview: true
            )

        default:
            return encodeJSONRPCError(id: id, code: -32602, message: "Unknown tool: \(toolName)")
        }

        do {
            let response = try dispatchRequest(request)
            if !response.ok {
                return encodeToolError(id: id, message: response.error ?? "μdiff failed to open diff")
            }

            let text: String
            if let review = response.review {
                text = review.toMarkdown() + "\n\n---\nJSON:\n```json\n" + review.toJSON() + "\n```"
            } else {
                text = "Opened diff in μdiff."
            }

            let result: [String: Any] = [
                "content": [
                    ["type": "text", "text": text]
                ],
                "isError": false
            ]
            return encodeJSONRPCResult(id: id, result: result)
        } catch {
            return encodeToolError(id: id, message: error.localizedDescription)
        }
    }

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
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return expanded }
        let cwd = FileManager.default.currentDirectoryPath
        return URL(fileURLWithPath: cwd).appendingPathComponent(expanded).standardizedFileURL.path
    }

    private func encodeToolError(id: Any?, message: String) -> String {
        let result: [String: Any] = [
            "content": [
                ["type": "text", "text": message]
            ],
            "isError": true
        ]
        return encodeJSONRPCResult(id: id, result: result)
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
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let str = String(data: data, encoding: .utf8) else {
            return "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32603,\"message\":\"Serialization error\"}}"
        }
        return str
    }
}
