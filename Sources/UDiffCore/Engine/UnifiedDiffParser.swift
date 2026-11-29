import Foundation

public struct ParsedPatchLine: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case context
        case added
        case deleted
    }

    public let kind: Kind
    public let text: String

    public init(kind: Kind, text: String) {
        self.kind = kind
        self.text = text
    }
}

public struct ParsedHunk: Equatable, Sendable {
    public let oldStart: Int
    public let oldCount: Int
    public let newStart: Int
    public let newCount: Int
    public let headerContext: String
    public let lines: [ParsedPatchLine]

    public init(
        oldStart: Int,
        oldCount: Int,
        newStart: Int,
        newCount: Int,
        headerContext: String,
        lines: [ParsedPatchLine]
    ) {
        self.oldStart = oldStart
        self.oldCount = oldCount
        self.newStart = newStart
        self.newCount = newCount
        self.headerContext = headerContext
        self.lines = lines
    }
}

public struct ParsedFilePatch: Equatable, Sendable {
    public let oldPath: String
    public let newPath: String
    public let status: FileChangeStatus
    public let hunks: [ParsedHunk]

    public init(
        oldPath: String,
        newPath: String,
        status: FileChangeStatus,
        hunks: [ParsedHunk]
    ) {
        self.oldPath = oldPath
        self.newPath = newPath
        self.status = status
        self.hunks = hunks
    }
}

public enum UnifiedDiffParser {
    private static let hunkHeaderRegex = try! NSRegularExpression(
        pattern: #"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@ ?(.*)$"#
    )

    public static func parse(_ diffText: String) -> [ParsedFilePatch] {
        let normalized = diffText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var results: [ParsedFilePatch] = []
        var i = 0

        while i < lines.count {
            let line = lines[i]

            if line.hasPrefix("diff --git ") {
                let (patch, nextIdx) = parseGitFileSection(lines: lines, start: i)
                if let patch { results.append(patch) }
                i = nextIdx
                continue
            }

            if line.hasPrefix("--- ") && i + 1 < lines.count && lines[i + 1].hasPrefix("+++ ") {
                let (patch, nextIdx) = parsePlainUnifiedSection(lines: lines, start: i)
                if let patch { results.append(patch) }
                i = nextIdx
                continue
            }

            i += 1
        }

        return results
    }

    private static func parseGitFileSection(lines: [String], start: Int) -> (ParsedFilePatch?, Int) {
        var i = start
        var oldPath = ""
        var newPath = ""
        var status: FileChangeStatus = .modified
        var isBinary = false

        // Parse header: diff --git a/foo b/foo
        if let pair = extractGitDiffPaths(from: lines[i]) {
            oldPath = pair.0
            newPath = pair.1
        }
        i += 1

        var hunks: [ParsedHunk] = []

        while i < lines.count {
            let line = lines[i]
            if line.hasPrefix("diff --git ") {
                break
            }
            if line.hasPrefix("-- ") && i + 1 < lines.count && !line.hasPrefix("--- ") {
                // git format-patch email signature separator
                i += 1
                break
            }

            if line.hasPrefix("new file mode ") {
                status = .added
            } else if line.hasPrefix("deleted file mode ") {
                status = .deleted
            } else if line.hasPrefix("rename from ") {
                status = .renamed
                oldPath = String(line.dropFirst("rename from ".count))
            } else if line.hasPrefix("rename to ") {
                status = .renamed
                newPath = String(line.dropFirst("rename to ".count))
            } else if line.hasPrefix("Binary files ") || line == "GIT binary patch" {
                isBinary = true
                status = .binary
            } else if line.hasPrefix("--- ") {
                let cleaned = cleanPatchPath(String(line.dropFirst(4)))
                if cleaned == "/dev/null" {
                    status = .added
                } else if !cleaned.isEmpty {
                    oldPath = cleaned
                }
            } else if line.hasPrefix("+++ ") {
                let cleaned = cleanPatchPath(String(line.dropFirst(4)))
                if cleaned == "/dev/null" {
                    status = .deleted
                } else if !cleaned.isEmpty {
                    newPath = cleaned
                }
            } else if line.hasPrefix("@@ ") {
                let (hunk, nextIdx) = parseHunk(lines: lines, start: i)
                if let hunk { hunks.append(hunk) }
                i = nextIdx
                continue
            }

            i += 1
        }

        if oldPath.isEmpty && newPath.isEmpty {
            return (nil, i)
        }
        if isBinary {
            status = .binary
        }
        if oldPath.isEmpty { oldPath = newPath }
        if newPath.isEmpty { newPath = oldPath }

        return (ParsedFilePatch(oldPath: oldPath, newPath: newPath, status: status, hunks: hunks), i)
    }

    private static func parsePlainUnifiedSection(lines: [String], start: Int) -> (ParsedFilePatch?, Int) {
        var i = start
        let rawOld = cleanPatchPath(String(lines[i].dropFirst(4)))
        let rawNew = cleanPatchPath(String(lines[i + 1].dropFirst(4)))
        i += 2

        var status: FileChangeStatus = .modified
        var oldPath = rawOld
        var newPath = rawNew
        if rawOld == "/dev/null" {
            status = .added
            oldPath = rawNew
        } else if rawNew == "/dev/null" {
            status = .deleted
            newPath = rawOld
        }

        var hunks: [ParsedHunk] = []
        while i < lines.count {
            let line = lines[i]
            if line.hasPrefix("diff --git ") {
                break
            }
            if line.hasPrefix("--- ") && i + 1 < lines.count && lines[i + 1].hasPrefix("+++ ") {
                break
            }
            if line.hasPrefix("@@ ") {
                let (hunk, nextIdx) = parseHunk(lines: lines, start: i)
                if let hunk { hunks.append(hunk) }
                i = nextIdx
                continue
            }
            i += 1
        }

        if hunks.isEmpty {
            return (nil, i)
        }
        return (ParsedFilePatch(oldPath: oldPath, newPath: newPath, status: status, hunks: hunks), i)
    }

    private static func parseHunk(lines: [String], start: Int) -> (ParsedHunk?, Int) {
        let header = lines[start]
        let nsHeader = header as NSString
        let fullRange = NSRange(location: 0, length: nsHeader.length)
        guard let match = hunkHeaderRegex.firstMatch(in: header, range: fullRange) else {
            return (nil, start + 1)
        }

        let oldStart = Int(nsHeader.substring(with: match.range(at: 1))) ?? 1
        let oldCount: Int
        if match.range(at: 2).location != NSNotFound {
            oldCount = Int(nsHeader.substring(with: match.range(at: 2))) ?? 1
        } else {
            oldCount = 1
        }
        let newStart = Int(nsHeader.substring(with: match.range(at: 3))) ?? 1
        let newCount: Int
        if match.range(at: 4).location != NSNotFound {
            newCount = Int(nsHeader.substring(with: match.range(at: 4))) ?? 1
        } else {
            newCount = 1
        }
        let contextText = match.range(at: 5).location != NSNotFound
            ? nsHeader.substring(with: match.range(at: 5))
            : ""

        var hunkLines: [ParsedPatchLine] = []
        var oldSeen = 0
        var newSeen = 0
        var i = start + 1

        while i < lines.count {
            let line = lines[i]

            if oldSeen >= oldCount && newSeen >= newCount {
                if line.hasPrefix("\\ No newline at end of file") {
                    i += 1
                }
                break
            }

            if line.hasPrefix("diff --git ") || line.hasPrefix("@@ ") {
                break
            }

            if line.hasPrefix("+") {
                hunkLines.append(ParsedPatchLine(kind: .added, text: String(line.dropFirst())))
                newSeen += 1
            } else if line.hasPrefix("-") {
                hunkLines.append(ParsedPatchLine(kind: .deleted, text: String(line.dropFirst())))
                oldSeen += 1
            } else if line.hasPrefix(" ") {
                hunkLines.append(ParsedPatchLine(kind: .context, text: String(line.dropFirst())))
                oldSeen += 1
                newSeen += 1
            } else if line.hasPrefix("\\ No newline at end of file") {
                // Skip metadata marker
            } else if line.isEmpty && (oldSeen < oldCount || newSeen < newCount) {
                // Some patches strip the leading space on blank context lines
                hunkLines.append(ParsedPatchLine(kind: .context, text: ""))
                oldSeen += 1
                newSeen += 1
            } else {
                break
            }
            i += 1
        }

        let hunk = ParsedHunk(
            oldStart: oldStart,
            oldCount: oldCount,
            newStart: newStart,
            newCount: newCount,
            headerContext: contextText,
            lines: hunkLines
        )
        return (hunk, i)
    }

    private static func extractGitDiffPaths(from line: String) -> (String, String)? {
        let rest = String(line.dropFirst("diff --git ".count))
        // Handle standard "a/path b/path" and quoted paths
        if let range = rest.range(of: " b/") {
            var left = String(rest[..<range.lowerBound])
            let right = String(rest[range.upperBound...])
            if left.hasPrefix("a/") { left = String(left.dropFirst(2)) }
            return (unquoteGitPath(left), unquoteGitPath(right))
        }
        return nil
    }

    private static func cleanPatchPath(_ raw: String) -> String {
        // Strip optional timestamp after tab (e.g. "--- a/foo.swift\t2026-01-01 ...")
        let beforeTab = raw.split(separator: "\t", maxSplits: 1).first.map(String.init) ?? raw
        let trimmed = unquoteGitPath(beforeTab.trimmingCharacters(in: .whitespaces))
        if trimmed == "/dev/null" { return trimmed }
        if trimmed.hasPrefix("a/") || trimmed.hasPrefix("b/") {
            return String(trimmed.dropFirst(2))
        }
        return trimmed
    }

    private static func unquoteGitPath(_ path: String) -> String {
        guard path.hasPrefix("\"") && path.hasSuffix("\"") && path.count >= 2 else {
            return path
        }
        let inner = String(path.dropFirst().dropLast())
        return inner
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }
}
