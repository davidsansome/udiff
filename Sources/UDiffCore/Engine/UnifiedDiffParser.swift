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
    /// Preserves `.added`, `.deleted`, `.renamed`, or `.modified` even when `status == .binary`.
    public let underlyingStatus: FileChangeStatus
    public let hunks: [ParsedHunk]

    public init(
        oldPath: String,
        newPath: String,
        status: FileChangeStatus,
        underlyingStatus: FileChangeStatus? = nil,
        hunks: [ParsedHunk]
    ) {
        self.oldPath = oldPath
        self.newPath = newPath
        self.status = status
        self.underlyingStatus = underlyingStatus ?? status
        self.hunks = hunks
    }
}

public enum UnifiedDiffParser {
    public static func parse(_ diffText: String) -> [ParsedFilePatch] {
        let normalized: String
        if diffText.utf8.contains(0x0D) {
            normalized = diffText
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
        } else {
            normalized = diffText
        }
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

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
        var underlyingStatus: FileChangeStatus = .modified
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
                underlyingStatus = .added
            } else if line.hasPrefix("deleted file mode ") {
                status = .deleted
                underlyingStatus = .deleted
            } else if line.hasPrefix("rename from ") {
                status = .renamed
                underlyingStatus = .renamed
                oldPath = String(line.dropFirst("rename from ".count))
            } else if line.hasPrefix("rename to ") {
                status = .renamed
                underlyingStatus = .renamed
                newPath = String(line.dropFirst("rename to ".count))
            } else if line.hasPrefix("Binary files ") || line == "GIT binary patch" {
                isBinary = true
                if line.hasPrefix("Binary files /dev/null and ") {
                    underlyingStatus = .added
                } else if line.contains(" and /dev/null ") {
                    underlyingStatus = .deleted
                }
                status = .binary
            } else if line.hasPrefix("--- ") {
                let cleaned = cleanPatchPath(String(line.dropFirst(4)))
                if cleaned == "/dev/null" {
                    status = .added
                    underlyingStatus = .added
                } else if !cleaned.isEmpty {
                    oldPath = cleaned
                }
            } else if line.hasPrefix("+++ ") {
                let cleaned = cleanPatchPath(String(line.dropFirst(4)))
                if cleaned == "/dev/null" {
                    status = .deleted
                    underlyingStatus = .deleted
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

        return (ParsedFilePatch(
            oldPath: oldPath,
            newPath: newPath,
            status: status,
            underlyingStatus: underlyingStatus,
            hunks: hunks
        ), i)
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

    /// Fast zero-regex parser for unified diff hunk headers:
    /// `@@ -oldStart[,oldCount] +newStart[,newCount] @@[ context]`
    private static func parseHunkHeader(_ header: String) -> (oldStart: Int, oldCount: Int, newStart: Int, newCount: Int, context: String)? {
        guard header.hasPrefix("@@ -") else { return nil }
        var idx = header.index(header.startIndex, offsetBy: 4)
        let end = header.endIndex

        func parseInt() -> Int? {
            let start = idx
            var value = 0
            while idx < end {
                let ch = header[idx]
                guard let ascii = ch.asciiValue, ascii >= 48 && ascii <= 57 else { break }
                let (mul, overflow1) = value.multipliedReportingOverflow(by: 10)
                let (sum, overflow2) = mul.addingReportingOverflow(Int(ascii - 48))
                if overflow1 || overflow2 { return nil }
                value = sum
                idx = header.index(after: idx)
            }
            return idx > start ? value : nil
        }

        guard let oldStart = parseInt() else { return nil }
        let oldCount: Int
        if idx < end && header[idx] == "," {
            idx = header.index(after: idx)
            guard let count = parseInt() else { return nil }
            oldCount = count
        } else {
            oldCount = 1
        }

        guard idx < end && header[idx] == " " else { return nil }
        idx = header.index(after: idx)
        guard idx < end && header[idx] == "+" else { return nil }
        idx = header.index(after: idx)

        guard let newStart = parseInt() else { return nil }
        let newCount: Int
        if idx < end && header[idx] == "," {
            idx = header.index(after: idx)
            guard let count = parseInt() else { return nil }
            newCount = count
        } else {
            newCount = 1
        }

        guard header[idx...].hasPrefix(" @@") else { return nil }
        idx = header.index(idx, offsetBy: 3)
        if idx < end && header[idx] == " " {
            idx = header.index(after: idx)
        }
        let contextText = idx < end ? String(header[idx...]) : ""
        return (oldStart, oldCount, newStart, newCount, contextText)
    }

    private static func parseHunk(lines: [String], start: Int) -> (ParsedHunk?, Int) {
        let header = lines[start]
        guard let parsed = parseHunkHeader(header) else {
            return (nil, start + 1)
        }

        let oldStart = parsed.oldStart
        let oldCount = parsed.oldCount
        let newStart = parsed.newStart
        let newCount = parsed.newCount
        let contextText = parsed.context

        var hunkLines: [ParsedPatchLine] = []
        let remainingLines = max(0, lines.count - start - 1)
        hunkLines.reserveCapacity(min(max(oldCount, newCount), remainingLines))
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
