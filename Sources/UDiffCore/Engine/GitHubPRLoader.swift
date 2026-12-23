import Foundation

public struct GitHubPRReference: Equatable, Sendable {
    public let host: String
    public let owner: String
    public let repo: String
    public let number: Int
    public let initialCommitSHA: String?

    public init(
        host: String = "github.com",
        owner: String,
        repo: String,
        number: Int,
        initialCommitSHA: String? = nil
    ) {
        self.host = host
        self.owner = owner
        self.repo = repo
        self.number = number
        self.initialCommitSHA = initialCommitSHA
    }

    public var cloneURL: String {
        "https://\(host)/\(owner)/\(repo).git"
    }

    public var displaySlug: String {
        "\(owner)/\(repo)#\(number)"
    }

    public var webURL: String {
        url?.absoluteString ?? "https://\(host)/\(owner)/\(repo)/pull/\(number)"
    }

    public var url: URL? {
        let normalizedHost = host.lowercased()
        guard GitHubPRLoader.isValidHost(normalizedHost),
              GitHubPRLoader.isValidSlugComponent(owner),
              GitHubPRLoader.isValidSlugComponent(repo),
              number > 0 else {
            return nil
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = normalizedHost
        components.path = "/\(owner)/\(repo)/pull/\(number)"
        return components.url
    }
}

public enum GitHubPRLoader {
    // MARK: - Reference Parsing

    /// Parses a GitHub (or configured GitHub Enterprise) pull request URL:
    /// - `https://github.com/owner/repo/pull/123`
    /// - `https://github.com/owner/repo/pull/123/files`
    /// - `https://github.com/owner/repo/pull/123/commits`
    /// - `https://github.com/owner/repo/pull/123/commits/<sha>`
    ///
    /// When `requireAuthorizedHost` is true (default), only `github.com`, `GH_HOST`,
    /// or hosts explicitly configured in `gh`'s `hosts.yml` are accepted so arbitrary
    /// untrusted URLs cannot trigger `gh` credential lookups.
    public static func parseURL(_ raw: String, requireAuthorizedHost: Bool = true) -> GitHubPRReference? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("https://") || trimmed.hasPrefix("http://"),
              let url = URL(string: trimmed),
              let host = url.host?.lowercased(),
              isValidHost(host) else {
            return nil
        }

        if requireAuthorizedHost && !isAuthorizedGHHost(host) {
            return nil
        }

        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count >= 4,
              parts[2] == "pull",
              let number = Int(parts[3]),
              number > 0 else {
            return nil
        }

        let owner = parts[0]
        let repo = parts[1]
        guard isValidSlugComponent(owner), isValidSlugComponent(repo) else {
            return nil
        }

        var initialSHA: String?
        if parts.count >= 6, parts[4] == "commits", isValidHexSHA(parts[5]) {
            initialSHA = parts[5]
        }

        return GitHubPRReference(
            host: host,
            owner: owner,
            repo: repo,
            number: number,
            initialCommitSHA: initialSHA
        )
    }

    /// Returns true if `host` is `github.com`, matches `GH_HOST`, or appears as a configured
    /// host entry in `gh`'s `hosts.yml`.
    public static func isAuthorizedGHHost(
        _ host: String,
        hostsYAML: String? = nil,
        ghHostEnv: String? = ProcessInfo.processInfo.environment["GH_HOST"]
    ) -> Bool {
        let lower = host.lowercased()
        if lower == "github.com" { return true }
        if let envHost = ghHostEnv?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !envHost.isEmpty, envHost == lower {
            return true
        }
        let yaml = hostsYAML ?? readGHHostsYAML()
        guard let yaml else { return false }
        return configuredHosts(inHostsYAML: yaml).contains(lower)
    }

    static func configuredHosts(inHostsYAML yaml: String) -> Set<String> {
        var hosts = Set<String>()
        for rawLine in yaml.components(separatedBy: .newlines) {
            // Top-level YAML keys have no leading whitespace and end with ':'
            guard !rawLine.isEmpty,
                  let first = rawLine.first,
                  !first.isWhitespace,
                  first != "#" else {
                continue
            }
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard let colonIdx = trimmed.firstIndex(of: ":") else { continue }
            var key = String(trimmed[..<colonIdx]).trimmingCharacters(in: .whitespaces)
            if (key.hasPrefix("\"") && key.hasSuffix("\"")) || (key.hasPrefix("'") && key.hasSuffix("'")) {
                key = String(key.dropFirst().dropLast())
            }
            let lower = key.lowercased()
            if isValidHost(lower) {
                hosts.insert(lower)
            }
        }
        return hosts
    }

    private static func readGHHostsYAML() -> String? {
        let env = ProcessInfo.processInfo.environment
        let configDir: URL
        if let ghConfigDir = env["GH_CONFIG_DIR"], !ghConfigDir.isEmpty {
            configDir = URL(fileURLWithPath: (ghConfigDir as NSString).expandingTildeInPath, isDirectory: true)
        } else if let xdg = env["XDG_CONFIG_HOME"], !xdg.isEmpty {
            configDir = URL(fileURLWithPath: (xdg as NSString).expandingTildeInPath, isDirectory: true)
                .appendingPathComponent("gh", isDirectory: true)
        } else {
            #if os(Windows)
            guard let appData = UDiffPlatform.environmentValue("AppData") else { return nil }
            configDir = URL(fileURLWithPath: appData, isDirectory: true)
                .appendingPathComponent("GitHub CLI", isDirectory: true)
            #else
            configDir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".config/gh", isDirectory: true)
            #endif
        }
        let hostsFile = configDir.appendingPathComponent("hosts.yml")
        guard let data = try? Data(contentsOf: hostsFile) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func requireAuthorizedHost(_ host: String) throws {
        guard isAuthorizedGHHost(host) else {
            throw DiffLoadError.ghFailed(
                "Refusing to send `gh` credentials to unconfigured host '\(host)'. Run `gh auth login --hostname \(host)` first."
            )
        }
    }

    /// Parses shorthand PR syntax:
    /// - `owner/repo#123`
    /// - `github.example.com/owner/repo#123`
    public static func parseShorthand(_ raw: String) -> GitHubPRReference? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let hashIdx = trimmed.firstIndex(of: "#") else { return nil }
        let repoPart = String(trimmed[..<hashIdx])
        let numPart = String(trimmed[trimmed.index(after: hashIdx)...])
        guard !repoPart.isEmpty, let number = Int(numPart), number > 0 else { return nil }

        guard let parsed = parseRepoIdentifier(repoPart) else { return nil }
        return GitHubPRReference(
            host: parsed.host,
            owner: parsed.owner,
            repo: parsed.repo,
            number: number
        )
    }

    /// Parses a repository identifier (`owner/repo`, `host/owner/repo`, HTTPS URL, or SSH URL)
    /// into `(host, owner, repo)`.
    public static func parseRepoIdentifier(_ raw: String) -> (host: String, owner: String, repo: String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("-") else { return nil }

        // SCP-style SSH URL: git@github.com:owner/repo(.git)
        if trimmed.hasPrefix("git@"), let colonIdx = trimmed.firstIndex(of: ":") {
            let hostStart = trimmed.index(trimmed.startIndex, offsetBy: 4)
            let host = String(trimmed[hostStart..<colonIdx]).lowercased()
            let path = String(trimmed[trimmed.index(after: colonIdx)...])
            return splitOwnerRepo(path, host: host)
        }

        // Standard URL: https://github.com/owner/repo(.git) or ssh://git@github.com/owner/repo(.git)
        if trimmed.contains("://"), let url = URL(string: trimmed), let host = url.host?.lowercased() {
            let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return splitOwnerRepo(path, host: host)
        }

        // Plain slug: owner/repo or host/owner/repo
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if parts.count == 2 {
            return splitOwnerRepo(trimmed, host: "github.com")
        }
        if parts.count == 3, parts[0].contains(".") {
            return splitOwnerRepo("\(parts[1])/\(parts[2])", host: parts[0].lowercased())
        }
        return nil
    }

    /// Resolves a PR URL, `owner/repo#123` shorthand, or bare PR number (`123` / `#123`)
    /// using an optional `repo` (URL, `owner/repo`, or local git repository path).
    public static func resolveReference(_ raw: String, repo: String?) throws -> GitHubPRReference {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DiffLoadError.invalidArgument("Empty GitHub pull request reference.")
        }

        if let fromURL = parseURL(trimmed, requireAuthorizedHost: false) {
            return fromURL
        }
        if let fromShorthand = parseShorthand(trimmed) {
            return fromShorthand
        }

        let numString = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        if let number = Int(numString), number > 0 {
            let targetRepo = repo?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let targetRepo, !targetRepo.isEmpty {
                // Check if targetRepo is a local directory on disk first
                let expanded = (targetRepo as NSString).expandingTildeInPath
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
                    let inferred = try inferRepoFromLocalGit(directory: expanded)
                    return GitHubPRReference(
                        host: inferred.host,
                        owner: inferred.owner,
                        repo: inferred.repo,
                        number: number
                    )
                }
                if let parsed = parseRepoIdentifier(targetRepo) {
                    return GitHubPRReference(
                        host: parsed.host,
                        owner: parsed.owner,
                        repo: parsed.repo,
                        number: number
                    )
                }
                throw DiffLoadError.invalidArgument(
                    "Could not resolve GitHub repository '\(targetRepo)' for PR #\(number). Use owner/repo, a GitHub URL, or a local git repo path."
                )
            }

            let cwd = FileManager.default.currentDirectoryPath
            let inferred = try inferRepoFromLocalGit(directory: cwd)
            return GitHubPRReference(
                host: inferred.host,
                owner: inferred.owner,
                repo: inferred.repo,
                number: number
            )
        }

        throw DiffLoadError.invalidArgument(
            "Invalid GitHub pull request '\(trimmed)'. Expected a PR URL (https://github.com/owner/repo/pull/123), owner/repo#123, or a PR number."
        )
    }

    private static func inferRepoFromLocalGit(directory: String) throws -> (host: String, owner: String, repo: String) {
        for remote in ["origin", "upstream"] {
            if let remoteURL = try? DiffLoader.runGit(["remote", "get-url", remote], cwd: directory)
                .trimmingCharacters(in: .whitespacesAndNewlines),
               let parsed = parseRepoIdentifier(remoteURL) {
                return parsed
            }
        }
        // Fallback: ask `gh repo view` in the local directory
        if let data = try? runGH(["repo", "view", "--json", "url", "-q", ".url"], cwd: directory) {
            let urlStr = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsed = parseRepoIdentifier(urlStr) {
                return parsed
            }
        }
        throw DiffLoadError.invalidArgument(
            "Could not infer a GitHub repository from '\(directory)'. Specify --repo owner/repo or pass the full PR URL."
        )
    }

    // MARK: - Loading a GitHub PR

    public static func load(
        reference rawReference: String,
        repo: String?,
        customTitle: String? = nil
    ) throws -> DiffDocument {
        let parsed = try resolveReference(rawReference, repo: repo)
        return try load(parsedReference: parsed, customTitle: customTitle)
    }

    public static func load(
        parsedReference prRef: GitHubPRReference,
        customTitle: String? = nil
    ) throws -> DiffDocument {
        try requireAuthorizedHost(prRef.host)
        let ghURL = try requireGHExecutable()
        let credHelper = credentialHelperString(ghURL: ghURL)
        let (cacheBase, bareDir) = try DiffLoader.bareCachePaths(forRemoteURL: "pr:\(prRef.cloneURL)")

        // Fetch PR metadata, PR commit list, and git PR ref in parallel!
        final class FetchBox: @unchecked Sendable {
            var metadata: PRMetadata?
            var commits: [CommitInfo]?
            var metadataError: Error?
            var commitsError: Error?
            var gitError: Error?
        }
        let box = FetchBox()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                box.metadata = try fetchPRMetadata(prRef, ghURL: ghURL)
            } catch {
                box.metadataError = error
            }
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                box.commits = try fetchPRCommits(prRef, ghURL: ghURL)
            } catch {
                box.commitsError = error
            }
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try ensurePRBareCache(
                    prRef: prRef,
                    bareDir: bareDir,
                    cacheBase: cacheBase,
                    credentialHelper: credHelper
                )
            } catch {
                box.gitError = error
            }
            group.leave()
        }

        group.wait()

        if let err = box.metadataError { throw err }
        if let err = box.commitsError { throw err }
        if let err = box.gitError { throw err }

        let metadata = box.metadata!
        let commits = box.commits ?? []
        let prSubtitle = formatPRSubtitle(owner: prRef.owner, repo: prRef.repo, number: prRef.number, prTitle: metadata.title)

        guard !commits.isEmpty else {
            return DiffDocument(
                title: customTitle ?? "PR #\(prRef.number): \(metadata.title)",
                subtitle: prSubtitle,
                sourceDescription: prRef.webURL,
                files: [],
                branchContext: nil
            )
        }

        // Select requested commit if URL was .../pull/N/commits/<sha>, else newest commit in PR
        let selectedCommit: CommitInfo
        if let requestedSHA = prRef.initialCommitSHA?.lowercased(),
           let match = commits.first(where: { $0.id.lowercased().hasPrefix(requestedSHA) }) {
            selectedCommit = match
        } else {
            selectedCommit = commits[0]
        }

        try ensureCommitPresent(
            sha: selectedCommit.id,
            bareDir: bareDir,
            credentialHelper: credHelper
        )

        let repoLocation = GitRepoLocation.githubPR(
            remoteURL: prRef.cloneURL,
            host: prRef.host,
            owner: prRef.owner,
            repo: prRef.repo,
            number: prRef.number,
            title: metadata.title
        )
        let branchContext = BranchCommitContext(
            repoLocation: repoLocation,
            branchName: "PR #\(prRef.number)",
            activeCommitSHA: selectedCommit.id,
            commits: commits
        )

        return try DiffLoader.loadSingleBareCommit(
            bareRepoPath: bareDir.path,
            commitSHA: selectedCommit.id,
            subtitle: prSubtitle,
            customTitle: customTitle,
            sourceDescription: "\(prRef.webURL) (\(selectedCommit.shortHash))",
            branchContext: branchContext,
            fallbackCommitInfo: selectedCommit,
            credentialHelper: credHelper
        )
    }

    /// Loads a single commit belonging to an already-opened GitHub PR using the cached bare repo
    /// and `gh` CLI credentials (without re-querying GitHub's PR API).
    public static func loadCommit(
        remoteURL: String,
        host: String,
        owner: String,
        repo: String,
        number: Int,
        prTitle: String,
        commitSHA: String
    ) throws -> DiffDocument {
        try DiffLoader.validateRefToken(commitSHA)
        try requireAuthorizedHost(host)
        let ghURL = try requireGHExecutable()
        let credHelper = credentialHelperString(ghURL: ghURL)
        let (cacheBase, bareDir) = try DiffLoader.bareCachePaths(forRemoteURL: "pr:\(remoteURL)")

        let prRef = GitHubPRReference(host: host, owner: owner, repo: repo, number: number)
        if !FileManager.default.fileExists(atPath: bareDir.path) {
            try ensurePRBareCache(
                prRef: prRef,
                bareDir: bareDir,
                cacheBase: cacheBase,
                credentialHelper: credHelper
            )
        }
        try ensureCommitPresent(sha: commitSHA, bareDir: bareDir, credentialHelper: credHelper)

        let prSubtitle = formatPRSubtitle(owner: owner, repo: repo, number: number, prTitle: prTitle)
        return try DiffLoader.loadSingleBareCommit(
            bareRepoPath: bareDir.path,
            commitSHA: commitSHA,
            subtitle: prSubtitle,
            customTitle: nil,
            sourceDescription: "\(prRef.webURL) (\(String(commitSHA.prefix(8))))",
            branchContext: nil,
            credentialHelper: credHelper
        )
    }

    // MARK: - GitHub API via `gh`

    private struct PRMetadata: Decodable {
        let number: Int
        let title: String
    }

    private struct PRCommitPayload: Decodable {
        struct CommitDetails: Decodable {
            struct AuthorDetails: Decodable {
                let name: String?
                let date: String?
            }
            let message: String
            let author: AuthorDetails?
        }
        struct GitHubUser: Decodable {
            let login: String?
        }
        let sha: String
        let commit: CommitDetails
        let author: GitHubUser?
    }

    private static func fetchPRMetadata(_ prRef: GitHubPRReference, ghURL: URL) throws -> PRMetadata {
        let data = try runGH(
            ["api", "--hostname", prRef.host, "repos/\(prRef.owner)/\(prRef.repo)/pulls/\(prRef.number)"],
            ghURL: ghURL
        )
        do {
            return try JSONDecoder().decode(PRMetadata.self, from: data)
        } catch {
            throw DiffLoadError.ghFailed("Failed to parse pull request metadata for \(prRef.displaySlug): \(error.localizedDescription)")
        }
    }

    private static func fetchPRCommits(_ prRef: GitHubPRReference, ghURL: URL) throws -> [CommitInfo] {
        let endpoint = "repos/\(prRef.owner)/\(prRef.repo)/pulls/\(prRef.number)/commits?per_page=100"
        let data: Data
        do {
            data = try runGH(
                ["api", "--hostname", prRef.host, "--paginate", "--slurp", endpoint],
                ghURL: ghURL
            )
        } catch let error as DiffLoadError {
            // Compatibility fallback for older `gh` versions (< 2.48) that do not support `--slurp`
            if case .ghFailed(let msg) = error, msg.contains("unknown flag") && msg.contains("--slurp") {
                data = try runGH(["api", "--hostname", prRef.host, endpoint], ghURL: ghURL)
            } else {
                throw error
            }
        }
        return try parsePRCommitsJSON(data)
    }

    /// Parses the JSON returned by `gh api --paginate --slurp .../pulls/<n>/commits`
    /// into `[CommitInfo]` ordered newest-first to match μdiff's commits pane convention.
    public static func parsePRCommitsJSON(_ data: Data) throws -> [CommitInfo] {
        let decoder = JSONDecoder()
        let payloads: [PRCommitPayload]
        if let pages = try? decoder.decode([[PRCommitPayload]].self, from: data) {
            payloads = pages.flatMap { $0 }
        } else {
            payloads = try decoder.decode([PRCommitPayload].self, from: data)
        }

        // GitHub returns commits chronologically (oldest first); reverse to newest-first
        // to stay consistent with μdiff's linear branch & commit-range pane.
        return payloads.reversed().map { item in
            let normalized = item.commit.message
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            let subject: String
            let body: String
            if let nl = normalized.firstIndex(of: "\n") {
                subject = String(normalized[..<nl])
                body = DiffLoader.trimCommitBody(String(normalized[normalized.index(after: nl)...]))
            } else {
                subject = normalized
                body = ""
            }
            let authorName = (item.commit.author?.name?.isEmpty == false)
                ? item.commit.author!.name!
                : (item.author?.login ?? "")
            let datePrefix: String
            if let rawDate = item.commit.author?.date, rawDate.count >= 10 {
                datePrefix = String(rawDate.prefix(10))
            } else {
                datePrefix = ""
            }
            return CommitInfo(
                id: item.sha,
                shortHash: String(item.sha.prefix(8)),
                subject: subject,
                author: authorName,
                body: body,
                date: datePrefix
            )
        }
    }

    // MARK: - Bare Cache & `gh` Subprocess Helpers

    private static func ensurePRBareCache(
        prRef: GitHubPRReference,
        bareDir: URL,
        cacheBase: URL,
        credentialHelper: String
    ) throws {
        DiffLoader.remoteCacheLock.lock()
        defer { DiffLoader.remoteCacheLock.unlock() }

        if !FileManager.default.fileExists(atPath: bareDir.path) {
            let tmpDir = cacheBase.appendingPathComponent("tmp-\(UUID().uuidString).git", isDirectory: true)
            do {
                // Initialize a bare partial-clone repo without cloning every branch in the repository
                _ = try DiffLoader.runGit(["init", "--bare", tmpDir.path], cwd: cacheBase.path)
                _ = try DiffLoader.runGit(["remote", "add", "origin", "--", prRef.cloneURL], cwd: tmpDir.path)
                _ = try DiffLoader.runGit(["config", "remote.origin.fetch", "+refs/heads/*:refs/heads/*"], cwd: tmpDir.path)
                _ = try DiffLoader.runGit(["config", "remote.origin.promisor", "true"], cwd: tmpDir.path)
                _ = try DiffLoader.runGit(["config", "remote.origin.partialclonefilter", "blob:none"], cwd: tmpDir.path)
                try FileManager.default.moveItem(at: tmpDir, to: bareDir)
            } catch {
                try? FileManager.default.removeItem(at: tmpDir)
                throw error
            }
        }

        // Fetch only the PR head ref (works for fork PRs and merged/closed PRs without fetching all branches)
        let prRefSpec = "+refs/pull/\(prRef.number)/head:refs/udiff/pr/\(prRef.number)"
        _ = try DiffLoader.runGit(
            ["fetch", "--no-tags", "--filter=blob:none", "origin", prRefSpec],
            cwd: bareDir.path,
            credentialHelper: credentialHelper
        )
    }

    private static func ensureCommitPresent(
        sha: String,
        bareDir: URL,
        credentialHelper: String
    ) throws {
        try DiffLoader.validateRefToken(sha)
        if (try? DiffLoader.runGit(
            ["cat-file", "-e", "--end-of-options", "\(sha)^{commit}"],
            cwd: bareDir.path,
            credentialHelper: credentialHelper
        )) != nil {
            return
        }
        DiffLoader.remoteCacheLock.lock()
        defer { DiffLoader.remoteCacheLock.unlock() }
        if (try? DiffLoader.runGit(
            ["cat-file", "-e", "--end-of-options", "\(sha)^{commit}"],
            cwd: bareDir.path,
            credentialHelper: credentialHelper
        )) != nil {
            return
        }
        _ = try DiffLoader.runGit(
            ["fetch", "--no-tags", "--filter=blob:none", "origin", "--end-of-options", sha],
            cwd: bareDir.path,
            credentialHelper: credentialHelper
        )
    }

    private final class GHExecutableCache: @unchecked Sendable {
        let lock = NSLock()
        var cachedURL: URL?
    }
    private static let ghExecutableCache = GHExecutableCache()

    public static func resolveGHExecutable() -> URL? {
        ghExecutableCache.lock.lock()
        if let cached = ghExecutableCache.cachedURL {
            ghExecutableCache.lock.unlock()
            return cached
        }
        ghExecutableCache.lock.unlock()

        if let resolved = resolveGHExecutableUncached() {
            ghExecutableCache.lock.lock()
            ghExecutableCache.cachedURL = resolved
            ghExecutableCache.lock.unlock()
            return resolved
        }
        return nil
    }

    private static func resolveGHExecutableUncached() -> URL? {
        var candidates = UDiffPlatform.pathCandidates(for: "gh")
        #if os(Windows)
        if let programFiles = UDiffPlatform.environmentValue("ProgramFiles") {
            candidates.append("\(programFiles)\\GitHub CLI\\gh.exe")
        }
        #else
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/gh",
            "/usr/local/bin/gh",
            "/usr/bin/gh"
        ])
        #endif
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    private static func requireGHExecutable() throws -> URL {
        guard let url = resolveGHExecutable() else {
            #if os(Windows)
            let installHint = "winget install GitHub.cli"
            #else
            let installHint = "brew install gh"
            #endif
            throw DiffLoadError.ghFailed(
                "GitHub CLI (`gh`) not found. Install it (e.g. `\(installHint)`) and authenticate with `gh auth login`."
            )
        }
        return url
    }

    private static func credentialHelperString(ghURL: URL) -> String {
        let quoted = "'" + ghURL.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return "!\(quoted) auth git-credential"
    }

    private static func runGH(_ arguments: [String], cwd: String? = nil, ghURL: URL? = nil) throws -> Data {
        let executable = try ghURL ?? requireGHExecutable()
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let cwd {
            process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        }

        var env = ProcessInfo.processInfo.environment
        env["GH_PROMPT_DISABLED"] = "1"
        process.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            exitSemaphore.signal()
        }

        try process.run()

        final class DataBox: @unchecked Sendable { var data = Data() }
        let outBox = DataBox()
        let errBox = DataBox()

        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        group.wait()
        exitSemaphore.wait()

        if process.terminationStatus != 0 {
            let stderr = String(decoding: errBox.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = stderr.lowercased()
            if lower.contains("gh auth login") || lower.contains("not logged into")
                || lower.contains("http 401") || lower.contains("authentication") {
                throw DiffLoadError.ghFailed(
                    "GitHub CLI (`gh`) is not authenticated. Run `gh auth login` and try again.\n\(stderr)"
                )
            }
            throw DiffLoadError.ghFailed("`gh \(arguments.joined(separator: " "))` failed: \(stderr)")
        }

        return outBox.data
    }

    // MARK: - Validation & Formatting Helpers

    private static func formatPRSubtitle(owner: String, repo: String, number: Int, prTitle: String) -> String {
        let trimmedTitle = prTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedTitle.isEmpty {
            return "\(owner)/\(repo) #\(number)"
        }
        return "\(owner)/\(repo) #\(number) · \(trimmedTitle)"
    }

    private static func splitOwnerRepo(_ path: String, host: String) -> (host: String, owner: String, repo: String)? {
        guard isValidHost(host) else { return nil }
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count == 2 else { return nil }
        let owner = parts[0]
        var repo = parts[1]
        if repo.hasSuffix(".git") {
            repo = String(repo.dropLast(4))
        }
        guard isValidSlugComponent(owner), isValidSlugComponent(repo) else { return nil }
        return (host, owner, repo)
    }

    static func isValidHost(_ host: String) -> Bool {
        guard !host.isEmpty, !host.hasPrefix("-"), host.contains(".") else { return false }
        return host.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "." || ch == "-")
        }
    }

    static func isValidSlugComponent(_ value: String) -> Bool {
        guard !value.isEmpty, value != ".", value != "..", !value.hasPrefix("-") else { return false }
        return value.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "." || ch == "_" || ch == "-")
        }
    }

    static func isValidHexSHA(_ value: String) -> Bool {
        guard (7...40).contains(value.count) else { return false }
        return value.allSatisfy { ch in
            ch.isASCII && (ch.isNumber || ("a"..."f").contains(ch) || ("A"..."F").contains(ch))
        }
    }
}
