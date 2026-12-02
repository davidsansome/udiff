import Foundation

public struct ReviewComment: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public let filePath: String
    public let side: DiffSide
    public let lineNumber: Int
    public let codeSnippet: String
    public var body: String
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        filePath: String,
        side: DiffSide,
        lineNumber: Int,
        codeSnippet: String,
        body: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.filePath = filePath
        self.side = side
        self.lineNumber = lineNumber
        self.codeSnippet = codeSnippet
        self.body = body
        self.createdAt = createdAt
    }
}

public struct ReviewSessionResult: Codable, Sendable {
    public let id: String
    public let title: String
    public let source: String
    public let status: String // "submitted" or "closed"
    public let comments: [ReviewComment]
    public let submittedAt: Date

    public init(
        id: String = UUID().uuidString,
        title: String,
        source: String,
        status: String,
        comments: [ReviewComment],
        submittedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.source = source
        self.status = status
        self.comments = comments
        self.submittedAt = submittedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, source, status, comments, submittedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        self.title = try container.decode(String.self, forKey: .title)
        self.source = try container.decode(String.self, forKey: .source)
        self.status = try container.decode(String.self, forKey: .status)
        self.comments = try container.decode([ReviewComment].self, forKey: .comments)
        self.submittedAt = try container.decodeIfPresent(Date.self, forKey: .submittedAt) ?? Date()
    }

    public func toJSON(pretty: Bool = true) -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if pretty {
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        }
        guard let data = try? encoder.encode(self),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    public func toMarkdown() -> String {
        if comments.isEmpty {
            return "# Review: \(title)\nReview ID: `\(id)`\nSource: `\(source)`\nStatus: \(status)\n\nNo inline comments left."
        }
        var lines: [String] = [
            "# Review: \(title)",
            "Review ID: `\(id)`",
            "Source: `\(source)`",
            "Status: \(status)",
            "Comments: \(comments.count)",
            ""
        ]
        let grouped = Dictionary(grouping: comments, by: \.filePath)
        for file in grouped.keys.sorted() {
            lines.append("## `\(file)`")
            let sorted = (grouped[file] ?? []).sorted { $0.lineNumber < $1.lineNumber }
            for comment in sorted {
                let sideLabel = comment.side == .old ? "old" : "new"
                lines.append("- **Line \(comment.lineNumber) (\(sideLabel))**: \(comment.body)")
                let trimmed = comment.codeSnippet.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    lines.append("  ```")
                    lines.append("  \(trimmed)")
                    lines.append("  ```")
                }
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }
}
