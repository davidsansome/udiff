import Foundation

public enum DiffLanguage: String, Codable, Sendable, CaseIterable {
    case swift
    case rust
    case cpp
    case javascript
    case typescript
    case tsx
    case plainText

    public var displayName: String {
        switch self {
        case .swift: return "Swift"
        case .rust: return "Rust"
        case .cpp: return "C++"
        case .javascript: return "JavaScript"
        case .typescript: return "TypeScript"
        case .tsx: return "TSX"
        case .plainText: return "Plain Text"
        }
    }

    public var supportsBlockExpansion: Bool {
        self != .plainText
    }

    public static func detect(from path: String) -> DiffLanguage {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        switch ext {
        case "swift":
            return .swift
        case "rs":
            return .rust
        case "c", "h", "cc", "cpp", "cxx", "hpp", "hh", "hxx", "ipp", "m", "mm":
            return .cpp
        case "js", "mjs", "cjs", "jsx":
            return .javascript
        case "ts", "mts", "cts":
            return .typescript
        case "tsx":
            return .tsx
        default:
            return .plainText
        }
    }
}

public enum DiffSide: String, Codable, Sendable {
    case old
    case new
}

public enum FileChangeStatus: String, Codable, Sendable {
    case modified
    case added
    case deleted
    case renamed
    case binary
}

public struct CharacterRange: Hashable, Codable, Sendable {
    public let location: Int
    public let length: Int

    public init(location: Int, length: Int) {
        self.location = location
        self.length = length
    }

    public var end: Int { location + length }
}

public enum RowKind: Hashable, Codable, Sendable {
    case unchanged
    case added
    case deleted
    case modified
    case unloadedGap(hiddenCount: Int)

    public var isChanged: Bool {
        switch self {
        case .added, .deleted, .modified:
            return true
        case .unchanged, .unloadedGap:
            return false
        }
    }
}

public struct SideBySideRow: Identifiable, Hashable, Sendable {
    public let id: Int
    public let kind: RowKind
    public let oldLineNumber: Int?
    public let newLineNumber: Int?
    public let oldText: String?
    public let newText: String?
    public let oldHighlights: [CharacterRange]
    public let newHighlights: [CharacterRange]

    public init(
        id: Int,
        kind: RowKind,
        oldLineNumber: Int?,
        newLineNumber: Int?,
        oldText: String?,
        newText: String?,
        oldHighlights: [CharacterRange] = [],
        newHighlights: [CharacterRange] = []
    ) {
        self.id = id
        self.kind = kind
        self.oldLineNumber = oldLineNumber
        self.newLineNumber = newLineNumber
        self.oldText = oldText
        self.newText = newText
        self.oldHighlights = oldHighlights
        self.newHighlights = newHighlights
    }
}

public struct FileDiff: Identifiable, Sendable {
    public let id: String
    public let oldPath: String
    public let newPath: String
    public let status: FileChangeStatus
    public let language: DiffLanguage
    public let oldLines: [String]?
    public let newLines: [String]?
    public let rows: [SideBySideRow]
    public let addedCount: Int
    public let deletedCount: Int
    public let imageDiff: ImageDiffData?

    public var isImage: Bool {
        imageDiff != nil
    }

    public var typeBadgeLabel: String {
        if isImage {
            return ImageDiffEngine.formatDisplayName(for: status == .deleted ? oldPath : newPath)
        }
        return language.displayName
    }

    public var displayPath: String {
        if status == .deleted { return oldPath }
        if status == .renamed && oldPath != newPath { return "\(oldPath) → \(newPath)" }
        return newPath
    }

    public var commentFilePath: String {
        status == .deleted ? oldPath : newPath
    }

    public var hasFullSource: Bool {
        oldLines != nil || newLines != nil
    }

    public init(
        oldPath: String,
        newPath: String,
        status: FileChangeStatus,
        language: DiffLanguage,
        oldLines: [String]?,
        newLines: [String]?,
        rows: [SideBySideRow],
        addedCount: Int,
        deletedCount: Int,
        imageDiff: ImageDiffData? = nil
    ) {
        self.id = "\(oldPath)->\(newPath)"
        self.oldPath = oldPath
        self.newPath = newPath
        self.status = status
        self.language = language
        self.oldLines = oldLines
        self.newLines = newLines
        self.rows = rows
        self.addedCount = addedCount
        self.deletedCount = deletedCount
        self.imageDiff = imageDiff
    }
}

public struct CommitInfo: Identifiable, Hashable, Codable, Sendable {
    public let id: String // full SHA
    public let shortHash: String
    public let subject: String
    public let author: String
    public let body: String
    public let date: String

    public var fullDescription: String {
        if body.isEmpty {
            return subject
        }
        return "\(subject)\n\n\(body)"
    }

    public var formattedBody: String {
        Self.formatBodyForTooltip(body)
    }

    /// Formats a raw commit body for display in a wrapping tooltip:
    /// - Preserves any `\n` preceded by a punctuation or non-alphanumeric character.
    /// - Preserves runs of multiple consecutive `\n`s (paragraph breaks) and blank lines.
    /// - Preserves structural boundaries: list items, git trailers (`Key: value`), fenced code
    ///   blocks, blockquotes, and Markdown headings.
    /// - Otherwise unwraps a single `\n` preceded by an alphanumeric character into a single space.
    public static func formatBodyForTooltip(_ raw: String) -> String {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        guard !normalized.isEmpty else { return "" }

        var result = ""
        result.reserveCapacity(normalized.count)

        var inFencedCodeBlock = false
        var fenceChar: Character? = nil
        var fenceLength = 0

        var lineStart = normalized.startIndex
        while lineStart < normalized.endIndex {
            let lineEnd = normalized[lineStart...].firstIndex(of: "\n") ?? normalized.endIndex
            let currentLine = normalized[lineStart..<lineEnd]

            var nextLineStart = lineEnd
            var newlineCount = 0
            while nextLineStart < normalized.endIndex && normalized[nextLineStart] == "\n" {
                newlineCount += 1
                nextLineStart = normalized.index(after: nextLineStart)
            }

            let wasInFence = inFencedCodeBlock
            if let fence = parseCodeFence(currentLine) {
                if !inFencedCodeBlock {
                    inFencedCodeBlock = true
                    fenceChar = fence.char
                    fenceLength = fence.length
                } else if fence.isClosingCandidate && fence.char == fenceChar && fence.length >= fenceLength {
                    inFencedCodeBlock = false
                    fenceChar = nil
                    fenceLength = 0
                }
            }

            var shouldUnwrap = false
            var trimmedNextLineStart = nextLineStart
            if !wasInFence && !inFencedCodeBlock && newlineCount == 1 && nextLineStart < normalized.endIndex {
                let nextLineEnd = normalized[nextLineStart...].firstIndex(of: "\n") ?? normalized.endIndex
                let nextLine = normalized[nextLineStart..<nextLineEnd]

                var contentStart = nextLineStart
                while contentStart < nextLineEnd && (normalized[contentStart] == " " || normalized[contentStart] == "\t") {
                    contentStart = normalized.index(after: contentStart)
                }
                let nextLineHasContent = contentStart < nextLineEnd

                let currentLineTrimmed = trimTrailingHorizontalWhitespace(currentLine)
                let currentIsIndentedCode = isIndentedCodeLine(currentLine)
                let nextIsIndentedCode = isIndentedCodeLine(nextLine) && !startsWithListMarker(currentLine)

                if nextLineHasContent,
                   let prev = currentLineTrimmed.last,
                   (prev.isLetter || prev.isNumber),
                   !currentIsIndentedCode,
                   !nextIsIndentedCode,
                   !isMarkdownHeading(currentLine),
                   !startsWithStructuralPrefix(nextLine) {
                    shouldUnwrap = true
                    trimmedNextLineStart = contentStart
                }
            }

            if shouldUnwrap {
                result.append(contentsOf: trimTrailingHorizontalWhitespace(currentLine))
                result.append(" ")
                lineStart = trimmedNextLineStart
            } else {
                result.append(contentsOf: currentLine)
                if newlineCount > 0 {
                    result.append(contentsOf: normalized[lineEnd..<nextLineStart])
                }
                lineStart = nextLineStart
            }
        }

        return result
    }

    private static func trimTrailingHorizontalWhitespace(_ line: Substring) -> Substring {
        var end = line.endIndex
        while end > line.startIndex {
            let prev = line.index(before: end)
            if line[prev] == " " || line[prev] == "\t" {
                end = prev
            } else {
                break
            }
        }
        return line[..<end]
    }

    private static func isIndentedCodeLine(_ line: Substring) -> Bool {
        if line.first == "\t" {
            return true
        }
        return line.prefix(while: { $0 == " " }).count >= 4
    }

    private static func parseCodeFence(_ line: Substring) -> (char: Character, length: Int, isClosingCandidate: Bool)? {
        // CommonMark: code fences allow at most 3 leading spaces (not tabs or >=4 spaces)
        let leadingSpaces = line.prefix(while: { $0 == " " })
        guard leadingSpaces.count <= 3 else { return nil }
        let trimmed = line[leadingSpaces.endIndex...]
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        let fenceChars = trimmed.prefix(while: { $0 == first })
        guard fenceChars.count >= 3 else { return nil }
        let rest = trimmed[fenceChars.endIndex...]
        // CommonMark: backtick fence info strings cannot contain backticks (avoids inline ```foo```)
        if first == "`" && rest.contains("`") {
            return nil
        }
        let isClosingCandidate = rest.allSatisfy { $0 == " " || $0 == "\t" }
        return (first, fenceChars.count, isClosingCandidate)
    }

    private static func isMarkdownHeading(_ line: Substring) -> Bool {
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        let hashes = trimmed.prefix(while: { $0 == "#" })
        guard (1...6).contains(hashes.count) else { return false }
        let afterHashes = trimmed[hashes.endIndex...]
        guard let next = afterHashes.first else { return false }
        return next == " " || next == "\t"
    }

    private static func startsWithListMarker(_ line: Substring) -> Bool {
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let first = trimmed.first else { return false }

        // Unordered list marker (-, *, +, • followed by space/tab)
        if first == "-" || first == "*" || first == "+" || first == "•" {
            let afterMarker = trimmed.index(after: trimmed.startIndex)
            if afterMarker < trimmed.endIndex && (trimmed[afterMarker] == " " || trimmed[afterMarker] == "\t") {
                return true
            }
        }
        // Ordered list marker (e.g. "1. ", "2) ")
        if first.isASCII && first.isNumber {
            let digitsEnd = trimmed.firstIndex(where: { !($0.isASCII && $0.isNumber) }) ?? trimmed.endIndex
            if digitsEnd < trimmed.endIndex && (trimmed[digitsEnd] == "." || trimmed[digitsEnd] == ")") {
                let afterPunct = trimmed.index(after: digitsEnd)
                if afterPunct < trimmed.endIndex && (trimmed[afterPunct] == " " || trimmed[afterPunct] == "\t") {
                    return true
                }
            }
        }
        return false
    }

    private static func startsWithStructuralPrefix(_ line: Substring) -> Bool {
        if startsWithGitTrailer(line) || startsWithListMarker(line) {
            return true
        }
        if parseCodeFence(line) != nil {
            return true
        }
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let first = trimmed.first else { return false }
        // Blockquote
        if first == ">" {
            return true
        }
        // Markdown heading
        if isMarkdownHeading(trimmed) {
            return true
        }
        return false
    }

    private static func startsWithGitTrailer(_ line: Substring) -> Bool {
        guard let first = line.first, first.isASCII && first.isUppercase else { return false }
        var idx = line.index(after: line.startIndex)
        while idx < line.endIndex {
            let ch = line[idx]
            if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-") {
                idx = line.index(after: idx)
            } else {
                break
            }
        }
        guard idx < line.endIndex && line[idx] == ":" else { return false }
        let afterColon = line.index(after: idx)
        return afterColon < line.endIndex && (line[afterColon] == " " || line[afterColon] == "\t")
    }

    public init(
        id: String,
        shortHash: String,
        subject: String,
        author: String = "",
        body: String = "",
        date: String = ""
    ) {
        self.id = id
        self.shortHash = shortHash
        self.subject = subject
        self.author = author
        self.body = body
        self.date = date
    }
}

public enum GitRepoLocation: Codable, Sendable, Equatable {
    case local(repoRoot: String)
    case remote(url: String)
    case githubPR(remoteURL: String, host: String, owner: String, repo: String, number: Int, title: String)

    /// Web URL for viewing the pull request in a browser when this location represents a GitHub PR.
    public var pullRequestWebURL: URL? {
        guard case .githubPR(_, let host, let owner, let repo, let number, _) = self else {
            return nil
        }
        return GitHubPRReference(host: host, owner: owner, repo: repo, number: number).url
    }
}

public struct BranchCommitContext: Sendable {
    /// Commits pane expands to its maximum height on load when more than this many commits are displayed.
    public static let expandedPaneCommitThreshold = 4

    public let repoLocation: GitRepoLocation
    public let webContext: RepoWebContext?
    public let branchName: String?
    public let activeCommitSHA: String
    public let commits: [CommitInfo]

    public var shouldExpandCommitsPaneOnLoad: Bool {
        commits.count > Self.expandedPaneCommitThreshold
    }

    public init(
        repoLocation: GitRepoLocation,
        branchName: String?,
        activeCommitSHA: String,
        commits: [CommitInfo],
        webContext: RepoWebContext? = nil
    ) {
        self.repoLocation = repoLocation
        self.webContext = webContext ?? repoLocation.webContext
        self.branchName = branchName
        self.activeCommitSHA = activeCommitSHA
        self.commits = commits
    }

    /// Returns up to `radius` commit SHAs on each side of `activeCommitSHA`,
    /// interleaved by distance (`+1, -1, +2, -2, ...`) so immediate neighbors preload first.
    public func adjacentCommitSHAs(radius: Int = 3) -> [String] {
        guard radius > 0,
              let activeIdx = commits.firstIndex(where: { $0.id == activeCommitSHA }) else {
            return []
        }
        var result: [String] = []
        result.reserveCapacity(radius * 2)
        for offset in 1...radius {
            let nextIdx = activeIdx + offset
            if nextIdx < commits.count {
                let sha = commits[nextIdx].id
                if sha != activeCommitSHA {
                    result.append(sha)
                }
            }
            let prevIdx = activeIdx - offset
            if prevIdx >= 0 {
                let sha = commits[prevIdx].id
                if sha != activeCommitSHA {
                    result.append(sha)
                }
            }
        }
        return result
    }
}

public struct DiffDocument: Sendable {
    public let title: String
    public let subtitle: String?
    public let sourceDescription: String
    public let files: [FileDiff]
    public let branchContext: BranchCommitContext?
    public let commitInfo: CommitInfo?

    public var totalAdded: Int { files.reduce(0) { $0 + $1.addedCount } }
    public var totalDeleted: Int { files.reduce(0) { $0 + $1.deletedCount } }

    public var activeCommit: CommitInfo? {
        if let commitInfo { return commitInfo }
        if let branchContext {
            return branchContext.commits.first(where: { $0.id == branchContext.activeCommitSHA })
        }
        return nil
    }

    public init(
        title: String,
        subtitle: String? = nil,
        sourceDescription: String,
        files: [FileDiff],
        branchContext: BranchCommitContext? = nil,
        commitInfo: CommitInfo? = nil
    ) {
        self.title = title
        self.subtitle = subtitle
        self.sourceDescription = sourceDescription
        self.files = DiffFileSorter.sort(files)
        self.branchContext = branchContext
        self.commitInfo = commitInfo
    }
}

public enum DiffSourceSpec: Codable, Sendable, Equatable {
    case gitLocal(repoPath: String, revSpec: String?)
    case gitRemote(url: String, revSpec: String?)
    case githubPR(reference: String, repo: String?)
    case patchFile(path: String)
    case rawDiff(text: String, title: String)
}
