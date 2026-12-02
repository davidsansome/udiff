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
        deletedCount: Int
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
}

public struct BranchCommitContext: Sendable {
    public let repoLocation: GitRepoLocation
    public let branchName: String?
    public let activeCommitSHA: String
    public let commits: [CommitInfo]

    public init(
        repoLocation: GitRepoLocation,
        branchName: String?,
        activeCommitSHA: String,
        commits: [CommitInfo]
    ) {
        self.repoLocation = repoLocation
        self.branchName = branchName
        self.activeCommitSHA = activeCommitSHA
        self.commits = commits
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
