import Foundation

/// Disk-backed store for submitted review sessions so comments survive
/// agent/host restarts and can be retrieved later via `get_review` or `get_latest_review`.
public final class ReviewStore: Sendable {
    public static let shared = ReviewStore()

    public let directoryURL: URL
    public let maxStoredReviews: Int

    public init(directoryURL: URL? = nil, maxStoredReviews: Int = 100) {
        if let directoryURL {
            self.directoryURL = directoryURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
                .appendingPathComponent("udiff", isDirectory: true)
                .appendingPathComponent("reviews", isDirectory: true)
            self.directoryURL = appSupport
        }
        self.maxStoredReviews = max(1, maxStoredReviews)
    }

    /// Validates that a review ID contains only safe filename characters (preventing path traversal).
    public static func isValidReviewID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 128 else { return false }
        return id.unicodeScalars.allSatisfy { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_"
        }
    }

    private func fileURL(for id: String) -> URL? {
        guard Self.isValidReviewID(id) else { return nil }
        return directoryURL.appendingPathComponent("\(id).json")
    }

    public func save(_ review: ReviewSessionResult) throws {
        guard let url = fileURL(for: review.id) else {
            throw NSError(
                domain: "udiff.ReviewStore",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Invalid review ID: \(review.id)"]
            )
        }
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(review)
        try data.write(to: url, options: .atomic)

        pruneIfNeeded()
    }

    public func load(id: String) -> ReviewSessionResult? {
        guard let url = fileURL(for: id),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(ReviewSessionResult.self, from: data)
    }

    /// Returns stored reviews sorted newest-first, optionally filtered by a repo path or substring match on `source`.
    public func list(limit: Int = 20, repoFilter: String? = nil) -> [ReviewSessionResult] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let normalizedFilter: String? = repoFilter.flatMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if trimmed.hasPrefix("~") || UDiffPlatform.isAbsolutePath(trimmed) {
                let expanded = (trimmed as NSString).expandingTildeInPath
                return URL(fileURLWithPath: expanded).standardizedFileURL.path
            }
            return trimmed
        }

        var reviews: [ReviewSessionResult] = []
        for url in urls where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let review = try? decoder.decode(ReviewSessionResult.self, from: data) else {
                continue
            }
            if let filter = normalizedFilter {
                let matches = review.source.localizedCaseInsensitiveContains(filter)
                    || review.title.localizedCaseInsensitiveContains(filter)
                if !matches { continue }
            }
            reviews.append(review)
        }

        reviews.sort { lhs, rhs in
            if lhs.submittedAt != rhs.submittedAt {
                return lhs.submittedAt > rhs.submittedAt
            }
            return lhs.id > rhs.id
        }

        let clampedLimit = max(1, limit)
        if reviews.count > clampedLimit {
            return Array(reviews.prefix(clampedLimit))
        }
        return reviews
    }

    public func latest(repoFilter: String? = nil) -> ReviewSessionResult? {
        list(limit: 1, repoFilter: repoFilter).first
    }

    private func pruneIfNeeded() {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let jsonURLs = urls.filter { $0.pathExtension == "json" }
        guard jsonURLs.count > maxStoredReviews else { return }

        let dated: [(url: URL, date: Date)] = jsonURLs.map { url in
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return (url, mtime)
        }

        let sorted = dated.sorted { $0.date > $1.date }
        for item in sorted.dropFirst(maxStoredReviews) {
            try? FileManager.default.removeItem(at: item.url)
        }
    }
}
