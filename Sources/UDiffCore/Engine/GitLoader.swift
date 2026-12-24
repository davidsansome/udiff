import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum DiffLoadError: LocalizedError, Sendable {
    case gitFailed(command: String, stderr: String)
    case ghFailed(String)
    case fileNotFound(String)
    case invalidRemoteURL(String)
    case invalidArgument(String)
    case networkError(String)
    case emptyDiff(String)

    public var errorDescription: String? {
        switch self {
        case .gitFailed(let cmd, let stderr):
            return "Git command failed (`\(cmd)`): \(stderr)"
        case .ghFailed(let msg):
            return msg
        case .fileNotFound(let path):
            return "File not found: \(path)"
        case .invalidRemoteURL(let url):
            return "Invalid remote repository URL: \(url)"
        case .invalidArgument(let msg):
            return "Invalid argument: \(msg)"
        case .networkError(let msg):
            return "Network error: \(msg)"
        case .emptyDiff(let desc):
            return "No diff changes found for \(desc)."
        }
    }
}

public enum DiffLoader {
    static let emptyTreeSHA = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
    static let remoteCacheLock = NSLock()

    /// Resolves the actual `git` binary directly to bypass macOS's `/usr/bin/git` xcrun shim (~85ms/spawn → ~4ms/spawn).
    private static let gitExecutableURL: URL = {
        #if os(Windows)
        var candidates = UDiffPlatform.pathCandidates(for: "git")
        for root in ["ProgramFiles", "ProgramW6432", "LOCALAPPDATA"] {
            guard let base = UDiffPlatform.environmentValue(root) else { continue }
            let prefix = root == "LOCALAPPDATA" ? "\\Programs" : ""
            candidates.append("\(base)\(prefix)\\Git\\cmd\\git.exe")
        }
        #else
        let candidates = [
            "/opt/homebrew/bin/git",
            "/usr/local/bin/git",
            "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
            "/Library/Developer/CommandLineTools/usr/bin/git",
            "/usr/bin/git"
        ]
        #endif
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        #if os(Windows)
        return URL(fileURLWithPath: "C:\\Program Files\\Git\\cmd\\git.exe")
        #else
        return URL(fileURLWithPath: "/usr/bin/git")
        #endif
    }()

    /// Cached isolated git environment so we don't re-filter ProcessInfo.environment on every git call.
    private static let baseGitEnvironment: [String: String] = {
        let allowedGitEnv: Set<String> = ["GIT_SSH", "GIT_SSH_COMMAND", "GIT_ASKPASS", "GIT_SSL_CAINFO", "GIT_SSL_CAPATH"]
        var env = ProcessInfo.processInfo.environment.filter { key, _ in
            !key.hasPrefix("GIT_") || allowedGitEnv.contains(key)
        }
        env["GIT_TERMINAL_PROMPT"] = "0"
        if env["GIT_SSH_COMMAND"] == nil {
            env["GIT_SSH_COMMAND"] = "ssh -oBatchMode=yes"
        }
        return env
    }()

    public static func load(
        source: DiffSourceSpec,
        customTitle: String? = nil,
        includeBranchContext: Bool = true,
        skipRemoteFetchIfPresent: Bool = false
    ) throws -> DiffDocument {
        switch source {
        case .gitLocal(let repoPath, let revSpec):
            return try loadLocalGit(
                repoPath: repoPath,
                revSpec: revSpec,
                customTitle: customTitle,
                includeBranchContext: includeBranchContext
            )
        case .gitRemote(let url, let revSpec):
            return try loadRemoteGit(
                url: url,
                revSpec: revSpec,
                customTitle: customTitle,
                includeBranchContext: includeBranchContext,
                skipFetchIfPresent: skipRemoteFetchIfPresent
            )
        case .githubPR(let reference, let repo):
            return try GitHubPRLoader.load(
                reference: reference,
                repo: repo,
                customTitle: customTitle
            )
        case .patchFile(let path):
            return try loadPatchFile(path: path, customTitle: customTitle)
        case .rawDiff(let text, let title):
            return buildFromRawDiff(text: text, title: customTitle ?? title, sourceDescription: title)
        }
    }

    public static func loadPatchFile(path: String, customTitle: String? = nil) throws -> DiffDocument {
        let expanded = (path as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: expanded) else {
            throw DiffLoadError.fileNotFound(expanded)
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: expanded))
        let text = String(decoding: data, as: UTF8.self)
        let filename = URL(fileURLWithPath: expanded).lastPathComponent
        return buildFromRawDiff(
            text: text,
            title: customTitle ?? filename,
            sourceDescription: expanded
        )
    }

    public static func buildFromRawDiff(text: String, title: String, sourceDescription: String) -> DiffDocument {
        let patches = UnifiedDiffParser.parse(text)
        let files = patches.map { patch in
            SideBySideBuilder.buildFileDiff(from: patch, oldLines: nil, newLines: nil)
        }
        return DiffDocument(
            title: title,
            subtitle: "\(files.count) file\(files.count == 1 ? "" : "s")",
            sourceDescription: sourceDescription,
            files: files
        )
    }

    // MARK: - Validation (Prevents Git Argument Injection)

    public static func validateRefToken(_ ref: String) throws {
        let trimmed = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            throw DiffLoadError.invalidArgument("Empty git revision")
        }
        if trimmed.hasPrefix("-") || trimmed.hasPrefix("+") {
            throw DiffLoadError.invalidArgument("Git revision must not start with '-' or '+': \(trimmed)")
        }
        let forbidden: [Character] = ["\0", "\n", "\r", ":", "*", "?", "[", " ", "\t"]
        if trimmed.contains(where: { forbidden.contains($0) }) {
            throw DiffLoadError.invalidArgument("Git revision contains invalid characters: \(trimmed)")
        }
    }

    public static func validateRevSpec(_ revSpec: String) throws {
        let trimmed = revSpec.trimmingCharacters(in: .whitespacesAndNewlines)
        try validateRefToken(trimmed)
        for part in extractRefs(from: trimmed) where !part.isEmpty {
            try validateRefToken(part)
        }
    }

    private static func validateRemoteURL(_ url: String) throws {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("-") else {
            throw DiffLoadError.invalidRemoteURL(url)
        }
        guard trimmed.hasPrefix("https://") || trimmed.hasPrefix("http://")
                || trimmed.hasPrefix("git@") || trimmed.hasPrefix("ssh://") else {
            throw DiffLoadError.invalidRemoteURL(url)
        }
    }

    // MARK: - Local Git Repository

    public static func loadLocalGit(
        repoPath: String,
        revSpec: String?,
        customTitle: String?,
        includeBranchContext: Bool = true
    ) throws -> DiffDocument {
        let profile = ProcessInfo.processInfo.environment["UDIFF_PROFILE"] == "1"
        var lastT = CFAbsoluteTimeGetCurrent()
        func mark(_ label: String) {
            guard profile else { return }
            let now = CFAbsoluteTimeGetCurrent()
            fputs(String(format: "[profile] %-28s %.1f ms\n", (label as NSString).utf8String!, (now - lastT) * 1000), stderr)
            lastT = now
        }

        let expandedPath = (repoPath as NSString).expandingTildeInPath
        // Fast-path repo root detection: if `.git` exists directly in expandedPath, skip `rev-parse --show-toplevel`!
        let repoRoot: String
        let directGit = URL(fileURLWithPath: expandedPath).appendingPathComponent(".git").path
        if FileManager.default.fileExists(atPath: directGit) {
            repoRoot = URL(fileURLWithPath: expandedPath).standardizedFileURL.path
        } else {
            repoRoot = try runGit(["rev-parse", "--show-toplevel"], cwd: expandedPath)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        mark("resolve toplevel")
        let repoName = URL(fileURLWithPath: repoRoot).lastPathComponent

        let trimmedRev = revSpec?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveRev: String? = (trimmedRev?.isEmpty == false) ? trimmedRev : nil
        if let effectiveRev {
            try validateRevSpec(effectiveRev)
        }

        let diffText: String
        let oldRef: String?
        let newRef: String? // nil means working tree
        let displaySpec: String
        let subtitle: String?
        let sourceRefDescription: String
        var resolvedSingleCommitSHA: String? = nil
        var resolvedCommitInfo: CommitInfo? = nil
        var preloadedBranchContext: BranchCommitContext? = nil
        var workingTreeUntrackedPaths: [String] = []

        let baseDiffFlags = [
            "diff", "--no-color", "--no-ext-diff", "--no-textconv",
            "--src-prefix=a/", "--dst-prefix=b/", "--find-renames"
        ]

        if let rev = effectiveRev {
            if rev.contains("..") {
                // Commit range (a..b or a...b): list each commit individually in the sidebar
                // and display the newest commit in the range first.
                let rangeCommits = try loadRangeCommits(revSpec: rev, cwd: repoRoot)
                guard let firstCommit = rangeCommits.first else {
                    return DiffDocument(
                        title: customTitle ?? rev,
                        subtitle: "\(repoName) · \(rev)",
                        sourceDescription: "\(repoRoot) (\(rev))",
                        files: [],
                        branchContext: nil
                    )
                }

                let parsed = try runGitShow(rev: firstCommit.id, cwd: repoRoot)
                diffText = parsed.patchBody
                oldRef = parsed.parent
                newRef = parsed.sha
                resolvedSingleCommitSHA = parsed.sha
                resolvedCommitInfo = parsed.commitInfo ?? firstCommit
                let shortSHA = String(parsed.sha.prefix(8))
                displaySpec = "\(shortSHA) \(parsed.subject)".trimmingCharacters(in: .whitespaces)
                subtitle = "\(repoName) · \(rev)"
                sourceRefDescription = rev
                preloadedBranchContext = BranchCommitContext(
                    repoLocation: .local(repoRoot: repoRoot),
                    branchName: rev,
                    activeCommitSHA: parsed.sha,
                    commits: rangeCommits
                )
            } else {
                // Single commit: fetch SHA, parent SHA, subject, metadata, body, and full patch in ONE `git show` call!
                let parsed = try runGitShow(rev: rev, cwd: repoRoot)
                diffText = parsed.patchBody
                oldRef = parsed.parent
                newRef = parsed.sha
                resolvedSingleCommitSHA = parsed.sha
                resolvedCommitInfo = parsed.commitInfo
                let shortSHA = String(parsed.sha.prefix(8))
                displaySpec = "\(shortSHA) \(parsed.subject)".trimmingCharacters(in: .whitespaces)
                subtitle = "\(repoName) · \(shortSHA)"
                sourceRefDescription = rev
            }
        } else {
            let wtDiff = try runGit(baseDiffFlags + ["--end-of-options", "HEAD"], cwd: repoRoot)
            let untrackedPaths = listUntrackedFiles(cwd: repoRoot)
            if !wtDiff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !untrackedPaths.isEmpty {
                diffText = wtDiff
                oldRef = "HEAD"
                newRef = nil
                displaySpec = "Working Tree"
                subtitle = "\(repoName) · uncommitted changes"
                sourceRefDescription = "working tree"
                workingTreeUntrackedPaths = untrackedPaths
            } else {
                let parsed = try runGitShow(rev: "HEAD", cwd: repoRoot)
                diffText = parsed.patchBody
                oldRef = parsed.parent
                newRef = parsed.sha
                resolvedSingleCommitSHA = parsed.sha
                resolvedCommitInfo = parsed.commitInfo
                let shortSHA = String(parsed.sha.prefix(8))
                displaySpec = "\(shortSHA) \(parsed.subject)".trimmingCharacters(in: .whitespaces)
                subtitle = "\(repoName) · HEAD (\(shortSHA))"
                sourceRefDescription = "HEAD"
            }
        }

        mark("git diff + rev-parse")
        var patches = UnifiedDiffParser.parse(diffText)
        var untrackedLinesByPath: [String: [String]] = [:]
        var untrackedImageDataByPath: [String: Data] = [:]
        var untrackedImageBytes = 0
        if !workingTreeUntrackedPaths.isEmpty {
            let existingNewPaths = Set(patches.map(\.newPath))
            for relPath in workingTreeUntrackedPaths where !existingNewPaths.contains(relPath) {
                let (patch, lines, imageData) = buildUntrackedFilePatch(relPath: relPath, repoRoot: repoRoot)
                if let patch {
                    patches.append(patch)
                    if let lines {
                        untrackedLinesByPath[relPath] = lines
                    }
                    if let imageData,
                       untrackedImageBytes + imageData.count <= ImageDiffEngine.maxTotalDocumentImageBytes {
                        untrackedImageDataByPath[relPath] = imageData
                        untrackedImageBytes += imageData.count
                    }
                }
            }
        }
        mark("UnifiedDiffParser.parse")

        // Batch-fetch all git blobs (text + images) in a single `git cat-file --batch` subprocess
        let (textBlobSpecs, imageBlobSpecs) = collectBlobSpecs(
            patches: patches,
            oldRef: oldRef,
            newRef: newRef
        )
        // Run `git cat-file --batch` and `loadLinearBranchContext` in parallel!
        final class ParallelBox: @unchecked Sendable {
            var blobs = GitBlobBatch()
            var branch: BranchCommitContext?
        }
        let parallelBox = ParallelBox()
        let parallelGroup = DispatchGroup()

        parallelGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            parallelBox.blobs = batchReadGitBlobs(
                textSpecs: textBlobSpecs,
                rawSpecs: imageBlobSpecs,
                cwd: repoRoot
            )
            parallelGroup.leave()
        }

        if preloadedBranchContext == nil, includeBranchContext, let sha = resolvedSingleCommitSHA {
            parallelGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                parallelBox.branch = loadLinearBranchContext(
                    cwd: repoRoot,
                    activeCommitSHA: sha,
                    repoLocation: .local(repoRoot: repoRoot)
                )
                parallelGroup.leave()
            }
        }

        parallelGroup.wait()
        let blobBatch = parallelBox.blobs
        let branchContext = preloadedBranchContext ?? parallelBox.branch
        mark("blobs (\(textBlobSpecs.count + imageBlobSpecs.count)) + branch")

        let files = buildFileDiffs(
            patches: patches,
            oldRef: oldRef,
            newRef: newRef,
            blobCache: blobBatch.text,
            rawBlobCache: blobBatch.raw,
            workingTreeRoot: newRef == nil ? repoRoot : nil,
            preloadedNewLines: untrackedLinesByPath,
            preloadedNewImageData: untrackedImageDataByPath
        )
        mark("SideBySideBuilder")

        return DiffDocument(
            title: customTitle ?? displaySpec,
            subtitle: subtitle,
            sourceDescription: "\(repoRoot) (\(sourceRefDescription))",
            files: files,
            branchContext: branchContext,
            commitInfo: resolvedCommitInfo
        )
    }

    // MARK: - Remote Git Repository / GitHub / GitLab URLs

    public static func loadRemoteGit(
        url rawURL: String,
        revSpec: String?,
        customTitle: String?,
        includeBranchContext: Bool = true,
        skipFetchIfPresent: Bool = false
    ) throws -> DiffDocument {
        try validateRemoteURL(rawURL)

        // 1. Direct .diff / .patch URL
        if rawURL.hasSuffix(".diff") || rawURL.hasSuffix(".patch") {
            guard let url = URL(string: rawURL) else {
                throw DiffLoadError.invalidRemoteURL(rawURL)
            }
            let text = try fetchURLText(url)
            let doc = buildFromRawDiff(
                text: text,
                title: customTitle ?? url.lastPathComponent,
                sourceDescription: rawURL
            )
            if doc.files.isEmpty {
                throw DiffLoadError.emptyDiff(rawURL)
            }
            return doc
        }

        // 1.5. GitHub Pull Request URLs (e.g. https://github.com/owner/repo/pull/123)
        if revSpec == nil, let prRef = GitHubPRLoader.parseURL(rawURL) {
            return try GitHubPRLoader.load(parsedReference: prRef, customTitle: customTitle)
        }

        // 2. Parse GitHub / GitLab commit or compare URLs into (cloneURL, inferredRevSpec)
        let (cloneURL, effectiveRev) = parseRemoteURL(rawURL, explicitRevSpec: revSpec)
        try validateRemoteURL(cloneURL)
        if let effectiveRev, !effectiveRev.isEmpty {
            try validateRevSpec(effectiveRev)
        }

        // 3. Bare blobless clone/fetch into ~/Library/Caches/udiff/repos/<sha256>.git
        let (cacheBase, bareDir) = try bareCachePaths(forRemoteURL: cloneURL)

        try ensureRemoteBareCache(
            cloneURL: cloneURL,
            bareDir: bareDir,
            cacheBase: cacheBase,
            revSpec: effectiveRev,
            skipFetchIfPresent: skipFetchIfPresent
        )

        let targetRev = (effectiveRev?.isEmpty == false) ? effectiveRev! : "HEAD"
        return try loadBareGit(
            bareRepoPath: bareDir.path,
            remoteURL: cloneURL,
            displayRepoName: displayName(forRemoteURL: cloneURL),
            revSpec: targetRev,
            customTitle: customTitle,
            sourceDescription: "\(cloneURL) (\(targetRev))",
            includeBranchContext: includeBranchContext
        )
    }

    static func bareCachePaths(forRemoteURL cloneURL: String) throws -> (cacheBase: URL, bareDir: URL) {
        let cacheBase = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("udiff/repos", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheBase, withIntermediateDirectories: true)

        let digest = UDiffPlatform.sha256(Data(cloneURL.utf8))
        let repoHash = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        let bareDir = cacheBase.appendingPathComponent("\(repoHash).git", isDirectory: true)
        return (cacheBase, bareDir)
    }

    static func loadSingleBareCommit(
        bareRepoPath: String,
        commitSHA: String,
        subtitle: String,
        customTitle: String?,
        sourceDescription: String,
        branchContext: BranchCommitContext?,
        fallbackCommitInfo: CommitInfo? = nil,
        credentialHelper: String? = nil
    ) throws -> DiffDocument {
        try validateRefToken(commitSHA)

        let parsed = try runGitShow(rev: commitSHA, cwd: bareRepoPath, credentialHelper: credentialHelper)
        let oldRef = parsed.parent
        let newRef = parsed.sha
        let shortSHA = String(parsed.sha.prefix(8))
        let displayTitle = "\(shortSHA) \(parsed.subject)".trimmingCharacters(in: .whitespaces)

        let patches = UnifiedDiffParser.parse(parsed.patchBody)
        let (textBlobSpecs, imageBlobSpecs) = collectBlobSpecs(
            patches: patches,
            oldRef: oldRef,
            newRef: newRef
        )
        let blobBatch = batchReadGitBlobs(
            textSpecs: textBlobSpecs,
            rawSpecs: imageBlobSpecs,
            cwd: bareRepoPath,
            credentialHelper: credentialHelper
        )

        let files = buildFileDiffs(
            patches: patches,
            oldRef: oldRef,
            newRef: newRef,
            blobCache: blobBatch.text,
            rawBlobCache: blobBatch.raw,
            workingTreeRoot: nil
        )

        return DiffDocument(
            title: customTitle ?? displayTitle,
            subtitle: subtitle,
            sourceDescription: sourceDescription,
            files: files,
            branchContext: branchContext,
            commitInfo: parsed.commitInfo ?? fallbackCommitInfo
        )
    }

    private static func isImmutableHexSHA(_ value: String) -> Bool {
        (value.count == 40 || value.count == 64) && value.utf8.allSatisfy { b in
            (b >= 48 && b <= 57) || (b >= 97 && b <= 102) || (b >= 65 && b <= 70)
        }
    }

    private static func ensureRemoteBareCache(
        cloneURL: String,
        bareDir: URL,
        cacheBase: URL,
        revSpec: String?,
        skipFetchIfPresent: Bool = false
    ) throws {
        remoteCacheLock.lock()
        defer { remoteCacheLock.unlock() }

        if !FileManager.default.fileExists(atPath: bareDir.path) {
            let tmpDir = cacheBase.appendingPathComponent("tmp-\(UUID().uuidString).git", isDirectory: true)
            do {
                _ = try runGit(
                    ["clone", "--bare", "--filter=blob:none", "--", cloneURL, tmpDir.path],
                    cwd: cacheBase.path
                )
                // Configure fetch refspec so subsequent `git fetch` updates branches & tags
                _ = try? runGit(
                    ["config", "remote.origin.fetch", "+refs/heads/*:refs/heads/*"],
                    cwd: tmpDir.path
                )
                try FileManager.default.moveItem(at: tmpDir, to: bareDir)
            } catch {
                try? FileManager.default.removeItem(at: tmpDir)
                throw error
            }
        } else {
            // Fast path: when switching commits in an already-loaded remote repo and the immutable
            // commit SHA is already in the local bare cache, skip network fetch!
            if skipFetchIfPresent,
               let spec = revSpec,
               isImmutableHexSHA(spec),
               (try? runGit(["cat-file", "-e", "--end-of-options", "\(spec)^{commit}"], cwd: bareDir.path)) != nil {
                return
            }

            // Ensure refspec is configured for caches created earlier
            _ = try? runGit(
                ["config", "remote.origin.fetch", "+refs/heads/*:refs/heads/*"],
                cwd: bareDir.path
            )
            _ = try? runGit(["fetch", "--prune", "--tags", "origin"], cwd: bareDir.path)
        }

        // Fetch specific refs/commits if not yet present locally (without --depth so history stays intact)
        if let spec = revSpec {
            let refsToFetch = extractRefs(from: spec)
            for ref in refsToFetch where !ref.isEmpty && ref != "HEAD" {
                try validateRefToken(ref)
                if (try? runGit(["cat-file", "-e", "--end-of-options", "\(ref)^{commit}"], cwd: bareDir.path)) == nil {
                    _ = try? runGit(["fetch", "origin", "--end-of-options", ref], cwd: bareDir.path)
                }
            }
        }
    }

    private static func loadBareGit(
        bareRepoPath: String,
        remoteURL: String,
        displayRepoName: String,
        revSpec: String,
        customTitle: String?,
        sourceDescription: String,
        includeBranchContext: Bool = true
    ) throws -> DiffDocument {
        try validateRevSpec(revSpec)

        let diffText: String
        let oldRef: String
        let newRef: String
        let displayTitle: String
        var resolvedSingleCommitSHA: String? = nil
        var resolvedCommitInfo: CommitInfo? = nil
        var preloadedBranchContext: BranchCommitContext? = nil

        if revSpec.contains("..") {
            let rangeCommits = try loadRangeCommits(revSpec: revSpec, cwd: bareRepoPath)
            guard let firstCommit = rangeCommits.first else {
                return DiffDocument(
                    title: customTitle ?? "\(displayRepoName) \(revSpec)",
                    subtitle: "\(displayRepoName) · \(revSpec)",
                    sourceDescription: sourceDescription,
                    files: [],
                    branchContext: nil
                )
            }

            let parsed = try runGitShow(rev: firstCommit.id, cwd: bareRepoPath)
            diffText = parsed.patchBody
            oldRef = parsed.parent
            newRef = parsed.sha
            resolvedSingleCommitSHA = parsed.sha
            resolvedCommitInfo = parsed.commitInfo ?? firstCommit
            let shortSHA = String(parsed.sha.prefix(8))
            displayTitle = "\(shortSHA) \(parsed.subject)".trimmingCharacters(in: .whitespaces)
            preloadedBranchContext = BranchCommitContext(
                repoLocation: .remote(url: remoteURL),
                branchName: revSpec,
                activeCommitSHA: parsed.sha,
                commits: rangeCommits
            )
        } else {
            let parsed = try runGitShow(rev: revSpec, cwd: bareRepoPath)
            diffText = parsed.patchBody
            oldRef = parsed.parent
            newRef = parsed.sha
            resolvedSingleCommitSHA = parsed.sha
            resolvedCommitInfo = parsed.commitInfo
            let shortSHA = String(parsed.sha.prefix(8))
            displayTitle = "\(shortSHA) \(parsed.subject)".trimmingCharacters(in: .whitespaces)
        }

        let patches = UnifiedDiffParser.parse(diffText)
        let (textBlobSpecs, imageBlobSpecs) = collectBlobSpecs(
            patches: patches,
            oldRef: oldRef,
            newRef: newRef
        )
        final class BareParallelBox: @unchecked Sendable {
            var blobs = GitBlobBatch()
            var branch: BranchCommitContext?
        }
        let parallelBox = BareParallelBox()
        let parallelGroup = DispatchGroup()

        parallelGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            parallelBox.blobs = batchReadGitBlobs(
                textSpecs: textBlobSpecs,
                rawSpecs: imageBlobSpecs,
                cwd: bareRepoPath
            )
            parallelGroup.leave()
        }

        if preloadedBranchContext == nil, includeBranchContext, let sha = resolvedSingleCommitSHA {
            parallelGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                parallelBox.branch = loadLinearBranchContext(
                    cwd: bareRepoPath,
                    activeCommitSHA: sha,
                    repoLocation: .remote(url: remoteURL)
                )
                parallelGroup.leave()
            }
        }

        parallelGroup.wait()
        let blobBatch = parallelBox.blobs
        let branchContext = preloadedBranchContext ?? parallelBox.branch

        let files = buildFileDiffs(
            patches: patches,
            oldRef: oldRef,
            newRef: newRef,
            blobCache: blobBatch.text,
            rawBlobCache: blobBatch.raw,
            workingTreeRoot: nil
        )

        return DiffDocument(
            title: customTitle ?? displayTitle,
            subtitle: "\(displayRepoName) · \(revSpec)",
            sourceDescription: sourceDescription,
            files: files,
            branchContext: branchContext,
            commitInfo: resolvedCommitInfo
        )
    }

    private static let gitShowFormat = "%H%x1f%h%x1f%P%x1f%s%x1f%an%x1f%ad%x1f%b%x00"

    private struct ParsedGitShow {
        let sha: String
        let parent: String
        let subject: String
        let commitInfo: CommitInfo?
        let patchBody: String
    }

    private static func runGitShow(rev: String, cwd: String, credentialHelper: String? = nil) throws -> ParsedGitShow {
        let showOut = try runGit(
            [
                "show", "--first-parent", "-m", "--root",
                "--no-color", "--no-ext-diff", "--no-textconv",
                "--src-prefix=a/", "--dst-prefix=b/", "--find-renames",
                "--date=short",
                "--format=\(gitShowFormat)",
                "--end-of-options", rev
            ],
            cwd: cwd,
            credentialHelper: credentialHelper
        )
        return parseGitShowOutput(showOut)
    }

    /// Lists individual commits in a commit range (`a..b` or `a...b`) along the first-parent line.
    private static func loadRangeCommits(revSpec: String, cwd: String) throws -> [CommitInfo] {
        let logRange: String
        if revSpec.contains("...") {
            let parts = revSpec.components(separatedBy: "...")
            let left = parts.first.flatMap { $0.isEmpty ? nil : $0 } ?? "HEAD"
            let right = parts.count > 1 && !parts[1].isEmpty ? parts[1] : "HEAD"
            try validateRefToken(left)
            try validateRefToken(right)
            let base = try runGit(["merge-base", "--end-of-options", left, right], cwd: cwd)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            logRange = "\(base)..\(right)"
        } else {
            let parts = revSpec.components(separatedBy: "..")
            let left = parts.first.flatMap { $0.isEmpty ? nil : $0 } ?? "HEAD"
            let right = parts.count > 1 && !parts[1].isEmpty ? parts[1] : "HEAD"
            try validateRefToken(left)
            try validateRefToken(right)
            logRange = "\(left)..\(right)"
        }

        let output = try runGit(
            ["log", "-z", "--first-parent", "--date=short", "--format=%H%x1f%h%x1f%s%x1f%an%x1f%ad%x1f%b", "--end-of-options", logRange],
            cwd: cwd
        )

        var commits: [CommitInfo] = []
        for rawRecord in output.split(separator: "\0", omittingEmptySubsequences: true) {
            let fields = String(rawRecord).components(separatedBy: "\u{1F}")
            guard fields.count >= 5 else { continue }
            let body = fields.count >= 6
                ? trimCommitBody(fields.dropFirst(5).joined(separator: "\u{1F}"))
                : ""
            commits.append(CommitInfo(
                id: fields[0],
                shortHash: fields[1],
                subject: fields[2],
                author: fields[3],
                body: body,
                date: fields[4]
            ))
        }
        return commits
    }

    private static func parseGitShowOutput(_ output: String) -> ParsedGitShow {
        if let sepIdx = output.firstIndex(of: "\0") {
            let header = String(output[..<sepIdx])
            let patchBody = String(output[output.index(after: sepIdx)...])
            let fields = header.components(separatedBy: "\u{1F}")
            let sha = fields.count > 0 ? fields[0].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            let shortHash = fields.count > 1 ? fields[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            let parents = fields.count > 2 ? fields[2].split(separator: " ").map(String.init) : []
            let parent = parents.first ?? emptyTreeSHA
            let subject = fields.count > 3 ? fields[3] : ""
            let author = fields.count > 4 ? fields[4] : ""
            let date = fields.count > 5 ? fields[5] : ""
            let body = fields.count > 6
                ? trimCommitBody(fields.dropFirst(6).joined(separator: "\u{1F}"))
                : ""
            let commitInfo: CommitInfo? = sha.isEmpty
                ? nil
                : CommitInfo(
                    id: sha,
                    shortHash: shortHash.isEmpty ? String(sha.prefix(8)) : shortHash,
                    subject: subject,
                    author: author,
                    body: body,
                    date: date
                )
            return ParsedGitShow(
                sha: sha,
                parent: parent,
                subject: subject,
                commitInfo: commitInfo,
                patchBody: patchBody
            )
        }
        return ParsedGitShow(sha: "", parent: emptyTreeSHA, subject: "", commitInfo: nil, patchBody: output)
    }

    static func trimCommitBody(_ raw: String) -> String {
        let withoutLeadingNewlines = raw.drop(while: { $0 == "\n" || $0 == "\r" })
        var end = withoutLeadingNewlines.endIndex
        while end > withoutLeadingNewlines.startIndex {
            let prev = withoutLeadingNewlines.index(before: end)
            if withoutLeadingNewlines[prev].isWhitespace {
                end = prev
            } else {
                break
            }
        }
        return String(withoutLeadingNewlines[..<end])
    }

    /// Loads the linear (`--first-parent`) commit list around `activeCommitSHA` in ONE `git log` call.
    public static func loadLinearBranchContext(
        cwd: String,
        activeCommitSHA: String,
        repoLocation: GitRepoLocation,
        limit: Int = 80
    ) -> BranchCommitContext? {
        // Single `git log` from HEAD (with %D decoration on the tip commit to extract branch name!)
        let (headCommits, headBranch) = parseLinearLogWithBranch(ref: "HEAD", cwd: cwd, limit: limit)
        if headCommits.contains(where: { $0.id == activeCommitSHA }) {
            return BranchCommitContext(
                repoLocation: repoLocation,
                branchName: headBranch,
                activeCommitSHA: activeCommitSHA,
                commits: headCommits
            )
        }

        let (commits, branchName) = parseLinearLogWithBranch(ref: activeCommitSHA, cwd: cwd, limit: limit)
        guard !commits.isEmpty else { return nil }
        return BranchCommitContext(
            repoLocation: repoLocation,
            branchName: branchName,
            activeCommitSHA: activeCommitSHA,
            commits: commits
        )
    }

    private static func parseLinearLogWithBranch(ref: String, cwd: String, limit: Int) -> ([CommitInfo], String?) {
        guard let output = try? runGit(
            ["log", "-z", "--first-parent", "-n", "\(limit)", "--date=short", "--format=%H%x1f%h%x1f%s%x1f%an%x1f%ad%x1f%D%x1f%b", "--end-of-options", ref],
            cwd: cwd
        ) else {
            return ([], nil)
        }

        var commits: [CommitInfo] = []
        var detectedBranch: String?
        for rawRecord in output.split(separator: "\0", omittingEmptySubsequences: true) {
            let fields = String(rawRecord).components(separatedBy: "\u{1F}")
            guard fields.count >= 5 else { continue }
            if detectedBranch == nil && fields.count >= 6 {
                let deco = fields[5]
                if let arrow = deco.range(of: "HEAD -> ") {
                    let after = deco[arrow.upperBound...]
                    let name = after.split(separator: ",").first.map { String($0).trimmingCharacters(in: .whitespaces) }
                    if let name, !name.isEmpty { detectedBranch = name }
                }
            }
            let body = fields.count >= 7
                ? trimCommitBody(fields.dropFirst(6).joined(separator: "\u{1F}"))
                : ""
            commits.append(CommitInfo(
                id: fields[0],
                shortHash: fields[1],
                subject: fields[2],
                author: fields[3],
                body: body,
                date: fields[4]
            ))
        }
        return (commits, detectedBranch)
    }

    public static func parseRemoteURL(_ rawURL: String, explicitRevSpec: String?) -> (cloneURL: String, revSpec: String?) {
        guard let url = URL(string: rawURL),
              let host = url.host?.lowercased(),
              (host == "github.com" || host == "gitlab.com") else {
            return (rawURL, explicitRevSpec)
        }

        let parts = url.pathComponents.filter { $0 != "/" }

        // GitLab uses `/group/.../repo/-/commit/<sha>` or `/-/compare/<range>`
        if let dashIdx = parts.firstIndex(of: "-"), dashIdx >= 2, dashIdx + 2 < parts.count {
            let repoSlug = parts[0..<dashIdx].joined(separator: "/")
            let kind = parts[dashIdx + 1]
            let clone = "https://\(host)/\(repoSlug).git"
            if kind == "commit" {
                return (clone, explicitRevSpec ?? parts[dashIdx + 2])
            }
            if kind == "compare" {
                let range = parts[(dashIdx + 2)...].joined(separator: "/")
                return (clone, explicitRevSpec ?? range)
            }
        }

        // GitHub uses `/owner/repo/commit/<sha>` or `/owner/repo/compare/<range>`
        if parts.count >= 4 {
            let owner = parts[0]
            let repo = parts[1]
            let kind = parts[2]
            let clone = "https://\(host)/\(owner)/\(repo).git"
            if kind == "commit" {
                return (clone, explicitRevSpec ?? parts[3])
            }
            if kind == "compare" {
                let range = parts.dropFirst(3).joined(separator: "/")
                return (clone, explicitRevSpec ?? range)
            }
        }

        return (rawURL, explicitRevSpec)
    }

    private static func extractRefs(from revSpec: String) -> [String] {
        if revSpec.contains("...") {
            return revSpec.components(separatedBy: "...")
        }
        if revSpec.contains("..") {
            return revSpec.components(separatedBy: "..")
        }
        return [revSpec]
    }

    private static func displayName(forRemoteURL rawURL: String) -> String {
        let cleaned = rawURL.hasSuffix(".git") ? String(rawURL.dropLast(4)) : rawURL
        let comps = cleaned.split(separator: "/")
        if comps.count >= 2 {
            return "\(comps[comps.count - 2])/\(comps[comps.count - 1])"
        }
        return cleaned
    }

    private static func fetchURLText(_ url: URL) throws -> String {
        let semaphore = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable {
            var data: Data?
            var response: URLResponse?
            var error: Error?
        }
        let box = Box()
        URLSession.shared.dataTask(with: url) { data, response, error in
            box.data = data
            box.response = response
            box.error = error
            semaphore.signal()
        }.resume()
        semaphore.wait()
        if let error = box.error {
            throw DiffLoadError.networkError(error.localizedDescription)
        }
        if let http = box.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw DiffLoadError.networkError("HTTP \(http.statusCode) while fetching \(url.absoluteString)")
        }
        guard let data = box.data else {
            throw DiffLoadError.networkError("No data received from \(url.absoluteString)")
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Lists untracked, non-ignored working-tree file paths relative to `cwd`.
    private static func listUntrackedFiles(cwd: String) -> [String] {
        guard let output = try? runGit(["ls-files", "--others", "--exclude-standard", "-z"], cwd: cwd) else {
            return []
        }
        return output
            .split(separator: "\0", omittingEmptySubsequences: true)
            .map(String.init)
    }

    private static let maxUntrackedTextFileBytes: UInt64 = 5 * 1024 * 1024

    /// Synthesizes a `ParsedFilePatch` (and decoded text lines or raw image bytes) for an untracked working-tree file.
    private static func buildUntrackedFilePatch(
        relPath: String,
        repoRoot: String
    ) -> (patch: ParsedFilePatch?, lines: [String]?, imageData: Data?) {
        let fullURL = URL(fileURLWithPath: repoRoot).appendingPathComponent(relPath)
        // Use attributesOfItem (lstat semantics) so we never dereference symlinks outside the repo.
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fullURL.path),
              let fileType = attrs[.type] as? FileAttributeType else {
            return (nil, nil, nil)
        }

        if fileType == .typeSymbolicLink {
            guard let rawTarget = try? FileManager.default.destinationOfSymbolicLink(atPath: fullURL.path) else {
                return (nil, nil, nil)
            }
            #if os(Windows)
            let target = rawTarget.replacingOccurrences(of: "\\", with: "/") // as git stores it
            #else
            let target = rawTarget
            #endif
            let lines = [target]
            let hunk = ParsedHunk(
                oldStart: 0,
                oldCount: 0,
                newStart: 1,
                newCount: 1,
                headerContext: "",
                lines: [ParsedPatchLine(kind: .added, text: target)]
            )
            let patch = ParsedFilePatch(oldPath: relPath, newPath: relPath, status: .added, hunks: [hunk])
            return (patch, lines, nil)
        }

        guard fileType == .typeRegular else {
            return (nil, nil, nil)
        }

        let isImage = ImageDiffEngine.isImagePath(relPath)
        let sizeLimit: UInt64 = isImage ? UInt64(ImageDiffEngine.maxImageBytes) : maxUntrackedTextFileBytes
        if let size = attrs[.size] as? UInt64, size > sizeLimit {
            let patch = ParsedFilePatch(
                oldPath: relPath,
                newPath: relPath,
                status: .binary,
                underlyingStatus: .added,
                hunks: []
            )
            return (patch, nil, nil)
        }

        guard let data = try? Data(contentsOf: fullURL) else {
            return (nil, nil, nil)
        }

        // Match git's `buffer_is_binary` heuristic: NUL byte within the first 8000 bytes.
        if data.prefix(8000).contains(0) {
            let patch = ParsedFilePatch(
                oldPath: relPath,
                newPath: relPath,
                status: .binary,
                underlyingStatus: .added,
                hunks: []
            )
            return (patch, nil, isImage ? data : nil)
        }

        let text = String(decoding: data, as: UTF8.self)
        let lines = splitLines(text)
        let hunks: [ParsedHunk]
        if lines.isEmpty {
            hunks = []
        } else {
            hunks = [
                ParsedHunk(
                    oldStart: 0,
                    oldCount: 0,
                    newStart: 1,
                    newCount: lines.count,
                    headerContext: "",
                    lines: lines.map { ParsedPatchLine(kind: .added, text: $0) }
                )
            ]
        }
        let patch = ParsedFilePatch(oldPath: relPath, newPath: relPath, status: .added, hunks: hunks)
        return (patch, lines, nil)
    }

    private struct GitBlobBatch: Sendable {
        var text: [String: [String]] = [:]
        var raw: [String: Data] = [:]
    }

    private static func isImageCandidate(_ patch: ParsedFilePatch) -> Bool {
        guard patch.status == .binary || patch.hunks.isEmpty else { return false }
        return ImageDiffEngine.isImagePath(patch.oldPath) || ImageDiffEngine.isImagePath(patch.newPath)
    }

    private static func collectBlobSpecs(
        patches: [ParsedFilePatch],
        oldRef: String?,
        newRef: String?
    ) -> (textSpecs: [String], imageSpecs: [String]) {
        var textSpecs: [String] = []
        var imageSpecs: [String] = []
        for patch in patches {
            if isImageCandidate(patch) {
                if patch.underlyingStatus != .added, let oldRef, oldRef != emptyTreeSHA {
                    imageSpecs.append("\(oldRef):\(patch.oldPath)")
                }
                if patch.underlyingStatus != .deleted, let newRef, newRef != emptyTreeSHA {
                    imageSpecs.append("\(newRef):\(patch.newPath)")
                }
            } else if patch.status != .binary {
                if patch.status != .added, let oldRef, oldRef != emptyTreeSHA {
                    textSpecs.append("\(oldRef):\(patch.oldPath)")
                }
                if patch.status != .deleted, let newRef, newRef != emptyTreeSHA {
                    textSpecs.append("\(newRef):\(patch.newPath)")
                }
            }
        }
        return (textSpecs, imageSpecs)
    }

    private final class ImageByteBudget: @unchecked Sendable {
        private let lock = NSLock()
        private var remaining: Int

        init(limit: Int = ImageDiffEngine.maxTotalDocumentImageBytes) {
            self.remaining = limit
        }

        func reserve(_ bytes: Int) -> Bool {
            guard bytes >= 0 else { return false }
            lock.lock()
            defer { lock.unlock() }
            guard bytes <= remaining else { return false }
            remaining -= bytes
            return true
        }
    }

    private static func readWorkingTreeImageData(
        relPath: String,
        workingTreeRoot: String,
        budget: ImageByteBudget
    ) -> Data? {
        let fullURL = URL(fileURLWithPath: workingTreeRoot).appendingPathComponent(relPath)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fullURL.path),
              let fileType = attrs[.type] as? FileAttributeType,
              fileType == .typeRegular else {
            return nil
        }
        if let size = attrs[.size] as? UInt64 {
            guard size <= UInt64(ImageDiffEngine.maxImageBytes),
                  budget.reserve(Int(size)) else {
                return nil
            }
        }
        return try? Data(contentsOf: fullURL)
    }

    /// Builds `FileDiff` objects from parsed patches, parallelizing across cores when there are multiple files.
    private static func buildFileDiffs(
        patches: [ParsedFilePatch],
        oldRef: String?,
        newRef: String?,
        blobCache: [String: [String]],
        rawBlobCache: [String: Data] = [:],
        workingTreeRoot: String?,
        preloadedNewLines: [String: [String]] = [:],
        preloadedNewImageData: [String: Data] = [:]
    ) -> [FileDiff] {
        guard !patches.isEmpty else { return [] }
        let preallocatedBytes = rawBlobCache.values.reduce(0) { $0 + $1.count }
            + preloadedNewImageData.values.reduce(0) { $0 + $1.count }
        let wtImageBudget = ImageByteBudget(
            limit: max(0, ImageDiffEngine.maxTotalDocumentImageBytes - preallocatedBytes)
        )

        @Sendable func buildOne(_ patch: ParsedFilePatch) -> FileDiff {
            if isImageCandidate(patch) {
                let expectsOld = patch.underlyingStatus != .added
                let expectsNew = patch.underlyingStatus != .deleted

                let oldData: Data?
                if !expectsOld {
                    oldData = nil
                } else if let oldRef, oldRef != emptyTreeSHA {
                    oldData = rawBlobCache["\(oldRef):\(patch.oldPath)"]
                } else {
                    oldData = nil
                }

                let newData: Data?
                if !expectsNew {
                    newData = nil
                } else if let preloaded = preloadedNewImageData[patch.newPath] {
                    newData = preloaded
                } else if let newRef, newRef != emptyTreeSHA {
                    newData = rawBlobCache["\(newRef):\(patch.newPath)"]
                } else if let workingTreeRoot {
                    newData = readWorkingTreeImageData(
                        relPath: patch.newPath,
                        workingTreeRoot: workingTreeRoot,
                        budget: wtImageBudget
                    )
                } else {
                    newData = nil
                }

                let oldSize = oldData.flatMap(ImageDiffEngine.pixelSize(of:)).flatMap {
                    ImageDiffEngine.isWithinPixelLimit($0) ? $0 : nil
                }
                let newSize = newData.flatMap(ImageDiffEngine.pixelSize(of:)).flatMap {
                    ImageDiffEngine.isWithinPixelLimit($0) ? $0 : nil
                }
                let oldOK = !expectsOld || oldSize != nil
                let newOK = !expectsNew || newSize != nil
                if oldOK && newOK && (oldSize != nil || newSize != nil) {
                    let imageDiff = ImageDiffData(
                        oldData: oldSize != nil ? oldData : nil,
                        newData: newSize != nil ? newData : nil,
                        oldPixelSize: oldSize,
                        newPixelSize: newSize
                    )
                    return SideBySideBuilder.buildFileDiff(
                        from: patch,
                        oldLines: nil,
                        newLines: nil,
                        imageDiff: imageDiff
                    )
                }
            }

            let oldLines: [String]?
            if patch.status == .added || patch.status == .binary {
                oldLines = nil
            } else if let oldRef, oldRef != emptyTreeSHA {
                oldLines = blobCache["\(oldRef):\(patch.oldPath)"]
            } else {
                oldLines = nil
            }

            let newLines: [String]?
            if patch.status == .deleted || patch.status == .binary {
                newLines = nil
            } else if let preloaded = preloadedNewLines[patch.newPath] {
                newLines = preloaded
            } else if let newRef, newRef != emptyTreeSHA {
                newLines = blobCache["\(newRef):\(patch.newPath)"]
            } else if let workingTreeRoot {
                let fullURL = URL(fileURLWithPath: workingTreeRoot).appendingPathComponent(patch.newPath)
                if let data = try? Data(contentsOf: fullURL) {
                    newLines = splitLines(String(decoding: data, as: UTF8.self))
                } else {
                    newLines = nil
                }
            } else {
                newLines = nil
            }

            return SideBySideBuilder.buildFileDiff(from: patch, oldLines: oldLines, newLines: newLines)
        }

        if patches.count <= 2 {
            return patches.map(buildOne)
        }

        let count = patches.count
        let storage = UnsafeMutablePointer<FileDiff>.allocate(capacity: count)
        defer {
            storage.deinitialize(count: count)
            storage.deallocate()
        }
        struct SendablePtr: @unchecked Sendable {
            let base: UnsafeMutablePointer<FileDiff>
        }
        let ptr = SendablePtr(base: storage)
        DispatchQueue.concurrentPerform(iterations: count) { idx in
            ptr.base.advanced(by: idx).initialize(to: buildOne(patches[idx]))
        }
        return Array(UnsafeBufferPointer(start: storage, count: count))
    }

    // MARK: - Git Subprocess Helpers

    /// Fetches all requested `<rev>:<path>` text and raw binary blobs in a single `git cat-file --batch` subprocess.
    private static func batchReadGitBlobs(
        textSpecs: [String],
        rawSpecs: [String] = [],
        cwd: String,
        credentialHelper: String? = nil
    ) -> GitBlobBatch {
        let allSpecs = textSpecs + rawSpecs
        guard !allSpecs.isEmpty else { return GitBlobBatch() }
        let rawSpecSet = Set(rawSpecs)
        let textSpecSet = Set(textSpecs)
        // Deduplicate while preserving order
        var seen = Set<String>()
        let uniqueSpecs = allSpecs.filter { seen.insert($0).inserted }

        let process = Process()
        process.executableURL = gitExecutableURL
        var args: [String] = []
        if let credentialHelper {
            args.append(contentsOf: ["-c", "credential.helper=", "-c", "credential.helper=\(credentialHelper)"])
        }
        args.append(contentsOf: [
            "-c", "core.quotePath=false",
            "-c", "core.fsmonitor=false",
            "cat-file", "--batch"
        ])
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = baseGitEnvironment

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            exitSemaphore.signal()
        }

        do {
            try process.run()
        } catch {
            return GitBlobBatch()
        }

        let inputData = Data((uniqueSpecs.joined(separator: "\n") + "\n").utf8)
        final class DataBox: @unchecked Sendable { var data = Data() }
        let outBox = DataBox()

        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            try? inPipe.fileHandleForWriting.write(contentsOf: inputData)
            try? inPipe.fileHandleForWriting.close()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            _ = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        group.wait()
        exitSemaphore.wait()

        // Parse git cat-file --batch output zero-copy to locate each blob slice:
        //   <oid> <type> <size>\n<contents>\n
        // or:
        //   <spec> missing\n
        let rawData = outBox.data
        var textSlices: [(spec: String, range: Range<Int>)] = []
        var rawBlobs: [String: Data] = [:]
        var totalRawImageBytes = 0
        textSlices.reserveCapacity(textSpecs.count)

        rawData.withUnsafeBytes { rawBuf in
            let bytes = rawBuf.bindMemory(to: UInt8.self)
            let count = bytes.count
            var cursor = 0
            for spec in uniqueSpecs {
                guard cursor < count else { break }
                var lineEnd = cursor
                while lineEnd < count && bytes[lineEnd] != 0x0A {
                    lineEnd += 1
                }
                let header = String(decoding: UnsafeBufferPointer(rebasing: bytes[cursor..<lineEnd]), as: UTF8.self)
                cursor = min(count, lineEnd + 1)

                if header.hasSuffix(" missing") || header.hasSuffix(" ambiguous") {
                    continue
                }
                let parts = header.split(separator: " ")
                guard parts.count >= 3, let size = Int(parts[2]), size >= 0 else {
                    break
                }
                let contentEnd = min(count, cursor + size)
                if parts[1] == "blob" {
                    let range = cursor..<contentEnd
                    if rawSpecSet.contains(spec)
                        && size <= ImageDiffEngine.maxImageBytes
                        && totalRawImageBytes + size <= ImageDiffEngine.maxTotalDocumentImageBytes {
                        rawBlobs[spec] = Data(bytes[range])
                        totalRawImageBytes += size
                    }
                    if textSpecSet.contains(spec) {
                        textSlices.append((spec: spec, range: range))
                    }
                }
                cursor = min(count, contentEnd + 1) // skip trailing \n
            }
        }

        if textSlices.isEmpty {
            return GitBlobBatch(text: [:], raw: rawBlobs)
        }

        // Decode UTF-8 & split lines in parallel when there are multiple text blobs
        if textSlices.count <= 2 {
            var textResult: [String: [String]] = [:]
            textResult.reserveCapacity(textSlices.count)
            rawData.withUnsafeBytes { rawBuf in
                let bytes = rawBuf.bindMemory(to: UInt8.self)
                for item in textSlices {
                    let text = String(decoding: UnsafeBufferPointer(rebasing: bytes[item.range]), as: UTF8.self)
                    textResult[item.spec] = splitLines(text)
                }
            }
            return GitBlobBatch(text: textResult, raw: rawBlobs)
        }

        let sliceCount = textSlices.count
        let storage = UnsafeMutablePointer<[String]>.allocate(capacity: sliceCount)
        defer {
            storage.deinitialize(count: sliceCount)
            storage.deallocate()
        }
        struct SendableLinesPtr: @unchecked Sendable {
            let base: UnsafeMutablePointer<[String]>
        }
        let ptr = SendableLinesPtr(base: storage)
        let slicesSnapshot = textSlices
        DispatchQueue.concurrentPerform(iterations: sliceCount) { idx in
            let range = slicesSnapshot[idx].range
            let text = String(decoding: rawData[range], as: UTF8.self)
            ptr.base.advanced(by: idx).initialize(to: splitLines(text))
        }

        var textResult: [String: [String]] = [:]
        textResult.reserveCapacity(sliceCount)
        for (idx, item) in textSlices.enumerated() {
            textResult[item.spec] = storage[idx]
        }
        return GitBlobBatch(text: textResult, raw: rawBlobs)
    }

    private static func splitLines(_ text: String) -> [String] {
        let normalized: String
        if text.utf8.contains(0x0D) {
            normalized = text
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
        } else {
            normalized = text
        }
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" {
            lines.removeLast()
        }
        return lines
    }

    public static func runGit(
        _ arguments: [String],
        cwd: String,
        credentialHelper: String? = nil
    ) throws -> String {
        let process = Process()
        process.executableURL = gitExecutableURL
        var fullArgs: [String] = []
        if let credentialHelper {
            fullArgs.append(contentsOf: ["-c", "credential.helper=", "-c", "credential.helper=\(credentialHelper)"])
        }
        fullArgs.append(contentsOf: [
            "-c", "core.quotePath=false",
            "-c", "core.fsmonitor=false",
            "-c", "log.showSignature=false"
        ])
        fullArgs.append(contentsOf: arguments)
        process.arguments = fullArgs
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.environment = baseGitEnvironment

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            exitSemaphore.signal()
        }

        try process.run()

        // Read both pipes concurrently to avoid deadlock on large diffs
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

        let stdout = String(decoding: outBox.data, as: UTF8.self)
        let stderr = String(decoding: errBox.data, as: UTF8.self)

        if process.terminationStatus != 0 {
            throw DiffLoadError.gitFailed(
                command: "git " + arguments.joined(separator: " "),
                stderr: stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return stdout
    }
}
