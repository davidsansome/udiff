import Foundation

/// A detected clickable link within plain text (e.g. a commit subject or body).
public struct DetectedTextLink: Equatable, Sendable {
    /// UTF-16 range in the source string.
    public let range: NSRange
    public let url: URL

    public init(range: NSRange, url: URL) {
        self.range = range
        self.url = url
    }
}

/// Web hosting metadata derived from a `GitRepoLocation` for building commit and issue links
/// without repeated URL parsing or disk I/O during UI rendering.
public struct RepoWebContext: Equatable, Sendable {
    public let host: String
    /// Path segments identifying the repository (e.g. `["owner", "repo"]`, or `["group", "sub", "repo"]` on GitLab).
    public let pathSegments: [String]
    public let isGitLab: Bool
    /// Non-nil when viewing a GitHub pull request so commit links point to `/pull/<number>/commits/<sha>`.
    public let pullRequestNumber: Int?

    public init(
        host: String,
        pathSegments: [String],
        isGitLab: Bool,
        pullRequestNumber: Int? = nil
    ) {
        self.host = host
        self.pathSegments = pathSegments
        self.isGitLab = isGitLab
        self.pullRequestNumber = pullRequestNumber
    }

    public var repoPath: String {
        pathSegments.joined(separator: "/")
    }

    public var displayHostName: String {
        isGitLab ? "GitLab" : "GitHub"
    }

    /// Web URL for viewing a specific commit in the browser.
    public func commitURL(forSHA sha: String) -> URL? {
        let trimmedSHA = sha.trimmingCharacters(in: .whitespacesAndNewlines)
        guard GitHubPRLoader.isValidHexSHA(trimmedSHA) else { return nil }

        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        if let prNumber = pullRequestNumber, prNumber > 0 {
            components.path = "/\(repoPath)/pull/\(prNumber)/commits/\(trimmedSHA)"
        } else if isGitLab {
            components.path = "/\(repoPath)/-/commit/\(trimmedSHA)"
        } else {
            components.path = "/\(repoPath)/commit/\(trimmedSHA)"
        }
        return components.url
    }
}

public extension GitRepoLocation {
    /// Resolved web host/repo context for supported remote hosts (GitHub, configured GHE hosts, GitLab).
    var webContext: RepoWebContext? {
        switch self {
        case .local:
            return nil
        case .githubPR(_, let host, let owner, let repo, let number, _):
            let normalizedHost = host.lowercased()
            guard GitHubPRLoader.isValidHost(normalizedHost),
                  GitHubPRLoader.isValidSlugComponent(owner),
                  GitHubPRLoader.isValidSlugComponent(repo),
                  number > 0 else {
                return nil
            }
            return RepoWebContext(
                host: normalizedHost,
                pathSegments: [owner, repo],
                isGitLab: false,
                pullRequestNumber: number
            )
        case .remote(let rawURL):
            return Self.parseRemoteWebContext(rawURL)
        }
    }

    /// Human-readable host name for UI labels (e.g. "GitHub" or "GitLab").
    var webHostDisplayName: String {
        webContext?.displayHostName ?? "Browser"
    }

    /// Web URL for viewing a specific commit in the browser, when backed by a supported remote host.
    func commitWebURL(forSHA sha: String) -> URL? {
        webContext?.commitURL(forSHA: sha)
    }

    private static func parseRemoteWebContext(_ rawURL: String) -> RepoWebContext? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let host: String
        let rawPath: String

        if trimmed.hasPrefix("git@"), let colonIdx = trimmed.firstIndex(of: ":") {
            let hostStart = trimmed.index(trimmed.startIndex, offsetBy: 4)
            host = String(trimmed[hostStart..<colonIdx]).lowercased()
            rawPath = String(trimmed[trimmed.index(after: colonIdx)...])
        } else if trimmed.contains("://"), let url = URL(string: trimmed), let h = url.host?.lowercased() {
            host = h
            rawPath = url.path
        } else {
            return nil
        }

        guard GitHubPRLoader.isValidHost(host) else { return nil }

        let isGitLab = host == "gitlab.com" || host.hasPrefix("gitlab.") || host.contains(".gitlab.")
        let isGitHub = !isGitLab && (host == "github.com" || GitHubPRLoader.isAuthorizedGHHost(host))
        guard isGitLab || isGitHub else { return nil }

        var segments = rawPath
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .split(separator: "/")
            .map(String.init)
        guard segments.count >= 2 else { return nil }

        if isGitLab {
            if let dashIdx = segments.firstIndex(of: "-"), dashIdx >= 2 {
                segments = Array(segments[..<dashIdx])
            }
        } else {
            // Standard GitHub owner/repo (strip any trailing /commit/..., /compare/..., etc.)
            segments = Array(segments.prefix(2))
        }

        if let last = segments.last, last.hasSuffix(".git") {
            segments[segments.count - 1] = String(last.dropLast(4))
        }

        guard segments.count >= 2,
              segments.allSatisfy({ GitHubPRLoader.isValidSlugComponent($0) }) else {
            return nil
        }

        return RepoWebContext(host: host, pathSegments: segments, isGitLab: isGitLab)
    }
}

/// Detects clickable `http`/`https` URLs, `owner/repo#123` references, and `#123` issue/PR references
/// inside commit subjects and bodies.
public enum CommitMessageLinkifier {
    #if canImport(Darwin)
    private static let linkDetector: NSDataDetector? = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue
    )

    private static func detectWebURLs(in text: String, range: NSRange) -> [(range: NSRange, url: URL)] {
        linkDetector?.matches(in: text, options: [], range: range).compactMap { match in
            match.url.map { (match.range, $0) }
        } ?? []
    }
    #else
    private static let webURLRegex = try! NSRegularExpression(
        pattern: #"https?://[^\s<>"`]+"#,
        options: [.caseInsensitive]
    )

    /// `NSDataDetector` only exists on Apple platforms. Matches explicit web URLs and, like it, leaves
    /// out trailing sentence punctuation and closing brackets that were opened before the URL.
    private static func detectWebURLs(in text: String, range: NSRange) -> [(range: NSRange, url: URL)] {
        let nsText = text as NSString
        return webURLRegex.matches(in: text, options: [], range: range).compactMap { match in
            var candidate = Substring(nsText.substring(with: match.range))
            while let last = candidate.last {
                if ".,;:!?'*_".contains(last) {
                    candidate.removeLast()
                } else if let open = [")": "(", "]": "[", "}": "{"][String(last)],
                          candidate.filter({ $0 == last }).count > candidate.filter({ String($0) == open }).count {
                    candidate.removeLast()
                } else {
                    break
                }
            }
            guard let url = URL(string: String(candidate)), url.host?.isEmpty == false else { return nil }
            return (NSRange(location: match.range.location, length: candidate.utf16.count), url)
        }
    }
    #endif
    private static let ownerRepoIssueRegex = try! NSRegularExpression(
        pattern: #"([A-Za-z0-9][A-Za-z0-9._-]*)/([A-Za-z0-9][A-Za-z0-9._-]*)#([1-9][0-9]*)"#
    )
    private static let bareIssueRegex = try! NSRegularExpression(
        pattern: #"#([1-9][0-9]*)"#
    )

    public static func detectLinks(in text: String, repoLocation: GitRepoLocation? = nil) -> [DetectedTextLink] {
        detectLinks(in: text, webContext: repoLocation?.webContext)
    }

    public static func detectLinks(in text: String, webContext: RepoWebContext?) -> [DetectedTextLink] {
        guard !text.isEmpty else { return [] }

        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        var results: [DetectedTextLink] = []

        func overlapsExisting(_ range: NSRange) -> Bool {
            results.contains { existing in
                NSIntersectionRange(existing.range, range).length > 0
            }
        }

        // 1. Explicit http:// and https:// URLs
        for (range, url) in detectWebURLs(in: text, range: fullRange) {
            guard let scheme = url.scheme?.lowercased(),
                  (scheme == "http" || scheme == "https") else {
                continue
            }
            let matchedText = nsText.substring(with: range).lowercased()
            guard matchedText.hasPrefix("http://") || matchedText.hasPrefix("https://") else {
                continue
            }
            if !overlapsExisting(range) {
                results.append(DetectedTextLink(range: range, url: url))
            }
        }

        // 2. Cross-repo `owner/repo#123` references.
        // Uses the active host & path convention (GitHub/GHE or GitLab) when known; defaults to github.com for local repos.
        let crossRepoHost = webContext?.host ?? "github.com"
        let crossRepoIsGitLab = webContext?.isGitLab ?? false

        for match in ownerRepoIssueRegex.matches(in: text, options: [], range: fullRange) {
            guard !overlapsExisting(match.range),
                  hasValidOwnerRepoBoundaries(in: nsText, range: match.range) else {
                continue
            }
            let owner = nsText.substring(with: match.range(at: 1))
            let repo = nsText.substring(with: match.range(at: 2))
            let numberStr = nsText.substring(with: match.range(at: 3))
            // GitHub usernames/orgs cannot contain '.' or '_' (avoids matching bare domains like example.com/page#12)
            let isValidOwner = crossRepoIsGitLab
                ? (GitHubPRLoader.isValidSlugComponent(owner) && !owner.contains("."))
                : (GitHubPRLoader.isValidSlugComponent(owner) && !owner.contains(".") && !owner.contains("_"))
            guard isValidOwner,
                  GitHubPRLoader.isValidSlugComponent(repo),
                  let number = Int(numberStr), number > 0 else {
                continue
            }
            var components = URLComponents()
            components.scheme = "https"
            components.host = crossRepoHost
            if crossRepoIsGitLab {
                components.path = "/\(owner)/\(repo)/-/issues/\(number)"
            } else {
                components.path = "/\(owner)/\(repo)/issues/\(number)"
            }
            if let url = components.url {
                results.append(DetectedTextLink(range: match.range, url: url))
            }
        }

        // 3. Repo-local `#123` issue/PR references (only when repo web context is known)
        if let ctx = webContext {
            for match in bareIssueRegex.matches(in: text, options: [], range: fullRange) {
                guard !overlapsExisting(match.range),
                      hasValidBareIssueBoundaries(in: nsText, range: match.range) else {
                    continue
                }
                let numberStr = nsText.substring(with: match.range(at: 1))
                guard let number = Int(numberStr), number > 0 else { continue }
                var components = URLComponents()
                components.scheme = "https"
                components.host = ctx.host
                if ctx.isGitLab {
                    components.path = "/\(ctx.repoPath)/-/issues/\(number)"
                } else {
                    components.path = "/\(ctx.repoPath)/issues/\(number)"
                }
                if let url = components.url {
                    results.append(DetectedTextLink(range: match.range, url: url))
                }
            }
        }

        return results.sorted { $0.range.location < $1.range.location }
    }

    private static func hasValidOwnerRepoBoundaries(in text: NSString, range: NSRange) -> Bool {
        if range.location > 0 {
            let prev = text.character(at: range.location - 1)
            if isWordOrPathChar(prev) || prev == 0x40 /* '@' */ || prev == 0x3A /* ':' */ {
                return false
            }
        }
        let end = range.location + range.length
        if end < text.length {
            let next = text.character(at: end)
            if isASCIIAlphaNumOrUnderscore(next) {
                return false
            }
        }
        return true
    }

    private static func hasValidBareIssueBoundaries(in text: NSString, range: NSRange) -> Bool {
        if range.location > 0 {
            let prev = text.character(at: range.location - 1)
            if isWordOrPathChar(prev) || prev == 0x23 /* '#' */ || prev == 0x26 /* '&' */ {
                return false
            }
        }
        let end = range.location + range.length
        if end < text.length {
            let next = text.character(at: end)
            if isASCIIAlphaNumOrUnderscore(next) {
                return false
            }
        }
        return true
    }

    private static func isASCIIAlphaNumOrUnderscore(_ ch: unichar) -> Bool {
        (ch >= 0x30 && ch <= 0x39) // 0-9
            || (ch >= 0x41 && ch <= 0x5A) // A-Z
            || (ch >= 0x61 && ch <= 0x7A) // a-z
            || ch == 0x5F // '_'
    }

    private static func isWordOrPathChar(_ ch: unichar) -> Bool {
        isASCIIAlphaNumOrUnderscore(ch)
            || ch == 0x2F // '/'
            || ch == 0x2D // '-'
            || ch == 0x2E // '.'
    }
}
