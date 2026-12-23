import Foundation
import Observation
import UDiffCore
#if os(Windows)
import ucrt
#endif

struct CommentTarget: Equatable, Hashable {
    let filePath: String
    let side: DiffSide
    let lineNumber: Int
    let codeSnippet: String
}

struct FileHighlightCache: Sendable {
    let oldLineTokens: [Int: [SyntaxToken]] // 1-based line number -> tokens
    let newLineTokens: [Int: [SyntaxToken]] // 1-based line number -> tokens
}

@MainActor
@Observable
final class DiffSession: Identifiable {
    let id: String
    var document: DiffDocument
    let isReviewRequested: Bool
    var contextLinesOverride: Int?
    var selectedFileID: String?
    var expansionsByFile: [String: [Int: GapExpansion]] = [:]
    var imageModeByFile: [String: ImageDiffMode] = [:]
    var imageCompareShowNewByFile: [String: Bool] = [:]
    var comments: [ReviewComment] = []
    var activeCommentTarget: CommentTarget?
    var commentDraftText: String = ""
    var editingCommentID: UUID?
    var editingCommentDraftText: String = ""
    var highlightCache: [String: FileHighlightCache] = [:]
    var documentRevision: Int = 0
    var highlightRevision: Int = 0
    var expansionRevision: Int = 0
    var commentRevision: Int = 0
    var imageModeRevision: Int = 0
    var imageCompareRevision: Int = 0
    @ObservationIgnored private var displayItemsCache: [String: (contextLines: Int, items: [DisplayItem])] = [:]
    @ObservationIgnored private var inFlightHighlightIDs: Set<String> = []
    @ObservationIgnored private var fullHighlightedFileIDs: Set<String> = []
    @ObservationIgnored private var inFlightFullHighlightIDs: Set<String> = []
    @ObservationIgnored private var commitCache: [String: CachedCommitState] = [:]
    @ObservationIgnored private var commitCacheOrder: [String] = []
    @ObservationIgnored private var commitCacheTotalLines: Int = 0
    @ObservationIgnored private var previousActiveCommitSHA: String?
    @ObservationIgnored var commitSelectionGeneration: Int = 0
    @ObservationIgnored var appliedCommitsPaneLoadKey: String?
    @ObservationIgnored var savedSidebarSplitTopHeight: CGFloat?
    @ObservationIgnored private let activeDocRevisionCounter = LockedInt(0)
    @ObservationIgnored private let preloadGeneration = LockedInt(0)
    @ObservationIgnored private let preloadQueue = DispatchQueue(label: "udiff.commit.preload", qos: .utility)
    private static let preloadRadius = 3
    private static let maxCachedCommits = 15
    private nonisolated static let maxCachedLinesPerCommit = 50_000
    private static let maxTotalCachedLines = 150_000
    private var completionHandler: (@Sendable (IPCResponse) -> Void)?
    private var hasSubmitted = false

    private struct CachedCommitState {
        let document: DiffDocument
        let highlightCache: [String: FileHighlightCache]
        let fullHighlightedFileIDs: Set<String>
        let lineCount: Int
    }

    init(
        id: String = UUID().uuidString,
        document: DiffDocument,
        isReviewRequested: Bool = false,
        contextLinesOverride: Int? = nil,
        completionHandler: (@Sendable (IPCResponse) -> Void)? = nil
    ) {
        self.id = id
        self.document = document
        self.isReviewRequested = isReviewRequested
        self.contextLinesOverride = contextLinesOverride
        self.selectedFileID = document.files.first?.id
        self.completionHandler = completionHandler
    }

    private nonisolated static func totalLineCount(of doc: DiffDocument) -> Int {
        doc.files.reduce(0) { sum, f in
            let imageEquivalentLines = (f.imageDiff?.totalByteCount ?? 0) / 512
            return sum + (f.oldLines?.count ?? 0) + (f.newLines?.count ?? 0) + f.rows.count + imageEquivalentLines
        }
    }

    private func storeInCommitCache(
        sha: String,
        document: DiffDocument,
        highlightCache: [String: FileHighlightCache],
        fullHighlightedFileIDs: Set<String>,
        protectedSHAs: Set<String> = [],
        insertAtLRUFront: Bool = false
    ) {
        let lineCount = Self.totalLineCount(of: document)
        guard lineCount <= Self.maxCachedLinesPerCommit else { return }

        // If inserting a preload would force evicting a protected (closer or previous) commit,
        // skip storing this farther preload instead of displacing higher-priority entries.
        let existingLines = commitCache[sha]?.lineCount ?? 0
        let evictableSHAs = commitCacheOrder.filter { $0 != sha && !protectedSHAs.contains($0) }
        let projectedCount = commitCacheOrder.count + (commitCache[sha] == nil ? 1 : 0)
        let projectedLines = commitCacheTotalLines - existingLines + lineCount

        if insertAtLRUFront {
            let maxEvictableLines = evictableSHAs.reduce(0) { $0 + (commitCache[$1]?.lineCount ?? 0) }
            let neededCountEvictions = max(0, projectedCount - Self.maxCachedCommits)
            let neededLineReduction = max(0, projectedLines - Self.maxTotalCachedLines)
            if neededCountEvictions > evictableSHAs.count || neededLineReduction > maxEvictableLines {
                return
            }
        }

        if let existing = commitCache[sha] {
            commitCacheTotalLines -= existing.lineCount
        }
        commitCache[sha] = CachedCommitState(
            document: document,
            highlightCache: highlightCache,
            fullHighlightedFileIDs: fullHighlightedFileIDs,
            lineCount: lineCount
        )
        commitCacheTotalLines += lineCount
        commitCacheOrder.removeAll { $0 == sha }
        if insertAtLRUFront {
            // Place preloads ahead of MRU entries so user-visited and closer commits outrank them
            commitCacheOrder.insert(sha, at: 0)
        } else {
            commitCacheOrder.append(sha)
        }
        while commitCacheOrder.count > Self.maxCachedCommits || commitCacheTotalLines > Self.maxTotalCachedLines {
            guard !commitCacheOrder.isEmpty else { break }
            // Evict the oldest non-protected entry first; fall back to oldest entry only for non-preload writes
            if let victimIdx = commitCacheOrder.firstIndex(where: { $0 != sha && !protectedSHAs.contains($0) }) {
                let evicted = commitCacheOrder.remove(at: victimIdx)
                if let removed = commitCache.removeValue(forKey: evicted) {
                    commitCacheTotalLines -= removed.lineCount
                }
            } else if !insertAtLRUFront, let victimIdx = commitCacheOrder.firstIndex(where: { $0 != sha }) {
                let evicted = commitCacheOrder.remove(at: victimIdx)
                if let removed = commitCache.removeValue(forKey: evicted) {
                    commitCacheTotalLines -= removed.lineCount
                }
            } else {
                break
            }
        }
    }

    func cacheCurrentCommitIfApplicable() {
        guard let activeSHA = document.branchContext?.activeCommitSHA, !activeSHA.isEmpty else { return }
        previousActiveCommitSHA = activeSHA
        storeInCommitCache(
            sha: activeSHA,
            document: document,
            highlightCache: highlightCache,
            fullHighlightedFileIDs: fullHighlightedFileIDs
        )
    }

    func cancelPreloads() {
        _ = preloadGeneration.incrementAndGet()
    }

    /// Quietly preloads up to 3 commits on either side of the active commit (interleaved by distance:
    /// ±1, ±2, ±3) along with their visible-range syntax highlights so clicking adjacent commits in a
    /// branch or PR opens them instantly.
    func preloadAdjacentCommits(contextLines: Int = 6) {
        let gen = preloadGeneration.incrementAndGet()
        guard let branch = document.branchContext, branch.commits.count > 1 else { return }

        let effectiveContext = contextLinesOverride ?? contextLines
        let allNeighbors = branch.adjacentCommitSHAs(radius: Self.preloadRadius)
        guard !allNeighbors.isEmpty else { return }

        // Refresh already-cached neighbors in reverse distance order so nearer neighbors stay most recent
        for sha in allNeighbors.reversed() where commitCache[sha] != nil {
            commitCacheOrder.removeAll { $0 == sha }
            commitCacheOrder.append(sha)
        }

        let targets = allNeighbors.filter { commitCache[$0] == nil }
        guard !targets.isEmpty else { return }

        let genCounter = preloadGeneration
        let allNeighborsSnapshot = allNeighbors
        preloadQueue.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            for sha in targets {
                guard genCounter.get() == gen else { return }
                guard let loaded = try? Self.loadCommitDocument(branch: branch, commitSHA: sha) else {
                    continue
                }
                guard genCounter.get() == gen else { return }
                guard Self.totalLineCount(of: loaded) <= Self.maxCachedLinesPerCommit else {
                    continue
                }
                let codeFiles = loaded.files.filter { $0.language != .plainText }
                let hlMap: [String: FileHighlightCache]
                let fullIDs: Set<String>
                if !codeFiles.isEmpty {
                    let batch = Self.computeVisibleBatch(files: codeFiles, contextLines: effectiveContext)
                    hlMap = batch.map
                    fullIDs = batch.fullIDs
                } else {
                    hlMap = [:]
                    fullIDs = []
                }
                guard genCounter.get() == gen else { return }

                // Protect all strictly closer neighbors so farther preloads never evict nearer ones
                let shaRank = allNeighborsSnapshot.firstIndex(of: sha) ?? allNeighborsSnapshot.count
                let closerNeighbors = Set(allNeighborsSnapshot.prefix(shaRank))

                Task { @MainActor [weak self] in
                    guard let self, self.preloadGeneration.get() == gen else { return }
                    guard self.document.branchContext?.activeCommitSHA != sha,
                          self.commitCache[sha] == nil else { return }
                    var protected = closerNeighbors
                    if let prev = self.previousActiveCommitSHA {
                        protected.insert(prev)
                    }
                    self.storeInCommitCache(
                        sha: sha,
                        document: loaded,
                        highlightCache: hlMap,
                        fullHighlightedFileIDs: fullIDs,
                        protectedSHAs: protected,
                        insertAtLRUFront: true
                    )
                }
            }
        }
    }

    nonisolated static func loadCommitDocument(
        branch: BranchCommitContext,
        commitSHA: String
    ) throws -> DiffDocument {
        let alreadyInBranch = branch.commits.contains(where: { $0.id == commitSHA })
        var loaded: DiffDocument
        switch branch.repoLocation {
        case .local(let repoRoot):
            loaded = try DiffLoader.load(
                source: .gitLocal(repoPath: repoRoot, revSpec: commitSHA),
                customTitle: nil,
                includeBranchContext: !alreadyInBranch
            )
        case .remote(let url):
            loaded = try DiffLoader.load(
                source: .gitRemote(url: url, revSpec: commitSHA),
                customTitle: nil,
                includeBranchContext: !alreadyInBranch,
                skipRemoteFetchIfPresent: true
            )
        case .githubPR(let remoteURL, let host, let owner, let repo, let number, let prTitle):
            loaded = try GitHubPRLoader.loadCommit(
                remoteURL: remoteURL,
                host: host,
                owner: owner,
                repo: repo,
                number: number,
                prTitle: prTitle,
                commitSHA: commitSHA
            )
        }
        // Preserve the full linear branch list if the newly loaded commit is already in it
        if alreadyInBranch {
            let preserved = BranchCommitContext(
                repoLocation: branch.repoLocation,
                branchName: branch.branchName,
                activeCommitSHA: commitSHA,
                commits: branch.commits,
                webContext: branch.webContext
            )
            loaded = DiffDocument(
                title: loaded.title,
                subtitle: loaded.subtitle,
                sourceDescription: loaded.sourceDescription,
                files: loaded.files,
                branchContext: preserved,
                commitInfo: loaded.commitInfo
            )
        }
        return loaded
    }

    func restoreCachedCommit(sha: String, contextLines: Int) -> Bool {
        guard let cached = commitCache.removeValue(forKey: sha) else { return false }
        commitCacheTotalLines = max(0, commitCacheTotalLines - cached.lineCount)
        commitCacheOrder.removeAll { $0 == sha }

        cacheCurrentCommitIfApplicable()
        self.document = cached.document
        self.selectedFileID = cached.document.files.first?.id
        self.expansionsByFile = [:]
        self.imageModeByFile = [:]
        self.imageCompareShowNewByFile = [:]
        self.displayItemsCache = [:]
        self.activeCommentTarget = nil
        self.commentDraftText = ""
        self.editingCommentID = nil
        self.editingCommentDraftText = ""
        self.highlightCache = cached.highlightCache
        self.fullHighlightedFileIDs = cached.fullHighlightedFileIDs
        self.inFlightHighlightIDs = []
        self.inFlightFullHighlightIDs = []
        self.documentRevision += 1
        self.activeDocRevisionCounter.set(self.documentRevision)
        self.highlightRevision += 1
        HoverWordBroadcaster.shared.clearAll()
        // Finish any unhighlighted or partially highlighted files
        prehighlightAllFiles(contextLines: contextLines)
        ensureAllFilesFullHighlighted(qos: .utility)
        preloadAdjacentCommits(contextLines: contextLines)
        return true
    }

    func replaceDocument(_ newDoc: DiffDocument, contextLines: Int = 6) {
        cacheCurrentCommitIfApplicable()
        self.document = newDoc
        self.selectedFileID = newDoc.files.first?.id
        self.expansionsByFile = [:]
        self.imageModeByFile = [:]
        self.imageCompareShowNewByFile = [:]
        self.displayItemsCache = [:]
        self.activeCommentTarget = nil
        self.commentDraftText = ""
        self.editingCommentID = nil
        self.editingCommentDraftText = ""
        self.highlightCache = [:]
        self.fullHighlightedFileIDs = []
        self.inFlightHighlightIDs = []
        self.inFlightFullHighlightIDs = []
        self.documentRevision += 1
        self.activeDocRevisionCounter.set(self.documentRevision)
        HoverWordBroadcaster.shared.clearAll()
        prehighlightAllFiles(contextLines: contextLines)
        preloadAdjacentCommits(contextLines: contextLines)
    }

    var selectedFile: FileDiff? {
        guard let selectedFileID else { return document.files.first }
        return document.files.first(where: { $0.id == selectedFileID }) ?? document.files.first
    }

    func imageMode(for fileID: String) -> ImageDiffMode {
        imageModeByFile[fileID] ?? .sideBySide
    }

    func setImageMode(_ mode: ImageDiffMode, for fileID: String) {
        guard imageMode(for: fileID) != mode else { return }
        imageModeByFile[fileID] = mode
        imageModeRevision += 1
    }

    func isCompareShowingNew(for file: FileDiff) -> Bool {
        imageCompareShowNewByFile[file.id] ?? (file.imageDiff?.newData != nil)
    }

    func setCompareShowingNew(_ showNew: Bool, for fileID: String) {
        guard imageCompareShowNewByFile[fileID] != showNew else { return }
        imageCompareShowNewByFile[fileID] = showNew
        imageCompareRevision += 1
    }

    func displayItems(for file: FileDiff, contextLines: Int) -> [DisplayItem] {
        // Touch expansionsByFile[file.id] so @Observable tracks expansion mutations
        let expansions = expansionsByFile[file.id] ?? [:]
        if let cached = displayItemsCache[file.id], cached.contextLines == contextLines {
            return cached.items
        }
        let built = SideBySideBuilder.buildDisplayItems(
            for: file,
            contextLines: contextLines,
            expansions: expansions
        )
        displayItemsCache[file.id] = (contextLines, built)
        return built
    }

    func invalidateDisplayItems(forFileID fileID: String? = nil) {
        if let fileID {
            displayItemsCache.removeValue(forKey: fileID)
        } else {
            displayItemsCache.removeAll()
        }
        expansionRevision += 1
    }

    func expand10(file: FileDiff, gapIndex: Int, direction: BlockExpansionDirection) {
        var fileExpansions = expansionsByFile[file.id] ?? [:]
        var gap = fileExpansions[gapIndex] ?? GapExpansion()
        switch direction {
        case .down:
            gap.fromTop += 10
        case .up:
            gap.fromBottom += 10
        }
        fileExpansions[gapIndex] = gap
        invalidateDisplayItems(forFileID: file.id)
        expansionsByFile[file.id] = fileExpansions
        ensureFullHighlighted(for: file)
    }

    func expandAll(file: FileDiff, gapIndex: Int) {
        var fileExpansions = expansionsByFile[file.id] ?? [:]
        var gap = fileExpansions[gapIndex] ?? GapExpansion()
        gap.expandAll = true
        fileExpansions[gapIndex] = gap
        invalidateDisplayItems(forFileID: file.id)
        expansionsByFile[file.id] = fileExpansions
        ensureFullHighlighted(for: file)
    }

    func expandAllInFile(_ file: FileDiff, contextLines: Int) {
        let items = displayItems(for: file, contextLines: contextLines)
        var fileExpansions = expansionsByFile[file.id] ?? [:]
        for item in items {
            if case .divider(let div) = item, !div.isUnloaded {
                var gap = fileExpansions[div.gapIndex] ?? GapExpansion()
                gap.expandAll = true
                fileExpansions[div.gapIndex] = gap
            }
        }
        invalidateDisplayItems(forFileID: file.id)
        expansionsByFile[file.id] = fileExpansions
        ensureFullHighlighted(for: file)
    }

    func collapseAllInFile(_ file: FileDiff) {
        invalidateDisplayItems(forFileID: file.id)
        expansionsByFile[file.id] = [:]
    }

    func expandBlock(file: FileDiff, divider: CollapsedDivider, direction: BlockExpansionDirection) {
        guard !divider.isUnloaded else { return }

        // Determine the 0-based file line range for the hidden rows using newLines (or oldLines for deleted files)
        let useNew = file.newLines != nil
        let sourceLines = (useNew ? file.newLines : file.oldLines) ?? []
        guard !sourceLines.isEmpty else {
            expand10(file: file, gapIndex: divider.gapIndex, direction: direction)
            return
        }

        let firstRow = file.rows[divider.rowRange.lowerBound]
        let lastRow = file.rows[divider.rowRange.upperBound - 1]
        let startLine1 = useNew ? firstRow.newLineNumber : firstRow.oldLineNumber
        let endLine1 = useNew ? lastRow.newLineNumber : lastRow.oldLineNumber

        guard let s1 = startLine1, let e1 = endLine1 else {
            expand10(file: file, gapIndex: divider.gapIndex, direction: direction)
            return
        }

        let count = TreeSitterEngine.shared.computeBlockExpansion(
            lines: sourceLines,
            language: file.language,
            hiddenStartLine: max(0, s1 - 1),
            hiddenEndLine: min(sourceLines.count - 1, e1 - 1),
            direction: direction
        )

        var fileExpansions = expansionsByFile[file.id] ?? [:]
        var gap = fileExpansions[divider.gapIndex] ?? GapExpansion()
        switch direction {
        case .down:
            gap.fromTop += max(1, count)
        case .up:
            gap.fromBottom += max(1, count)
        }
        fileExpansions[divider.gapIndex] = gap
        invalidateDisplayItems(forFileID: file.id)
        expansionsByFile[file.id] = fileExpansions
        ensureFullHighlighted(for: file)
    }

    /// Two-phase progressive syntax highlighting:
    /// 1. Immediately highlights visible lines of the first files (and then remaining files' visible lines)
    ///    using Tree-sitter point ranges so the initial viewport renders with full syntax highlighting in milliseconds.
    /// 2. Quietly backfills full-file highlights in the background so expanding collapsed gaps is also instant.
    func prehighlightAllFiles(contextLines: Int = 6) {
        let effectiveContext = contextLinesOverride ?? contextLines
        let targets = document.files.filter {
            $0.language != .plainText
                && highlightCache[$0.id] == nil
                && !inFlightHighlightIDs.contains($0.id)
        }
        guard !targets.isEmpty else { return }
        for f in targets { inFlightHighlightIDs.insert(f.id) }

        // Split into priority (first files visible on initial open) and remaining files
        let priorityCount = min(4, targets.count)
        let priorityFiles = Array(targets[..<priorityCount])
        let remainingFiles = Array(targets[priorityCount...])
        let targetDocRevision = documentRevision
        let revCounter = activeDocRevisionCounter

        DispatchQueue.global(qos: .userInitiated).async {
            guard revCounter.get() == targetDocRevision else { return }
            // Phase 1a: Visible lines of the first files -> publish immediately!
            let (priorityMap, priorityFullIDs) = Self.computeVisibleBatch(
                files: priorityFiles,
                contextLines: effectiveContext
            )
            let priorityIDs = priorityFiles.map(\.id)
            Task { @MainActor in
                for id in priorityIDs { self.inFlightHighlightIDs.remove(id) }
                guard self.documentRevision == targetDocRevision else { return }
                for (id, cache) in priorityMap where !self.fullHighlightedFileIDs.contains(id) {
                    self.highlightCache[id] = cache
                }
                self.fullHighlightedFileIDs.formUnion(priorityFullIDs)
                self.highlightRevision += 1
            }

            // Phase 1b: Visible lines of remaining files (in batches so large diffs paint progressively)
            var needsFullBackfill: [FileDiff] = priorityFiles.filter { !priorityFullIDs.contains($0.id) }
            if !remainingFiles.isEmpty {
                let batchSize = 8
                var offset = 0
                while offset < remainingFiles.count {
                    guard revCounter.get() == targetDocRevision else { return }
                    let end = min(offset + batchSize, remainingFiles.count)
                    let batch = Array(remainingFiles[offset..<end])
                    let (batchMap, batchFullIDs) = Self.computeVisibleBatch(
                        files: batch,
                        contextLines: effectiveContext
                    )
                    let batchIDs = batch.map(\.id)
                    needsFullBackfill.append(contentsOf: batch.filter { !batchFullIDs.contains($0.id) })
                    Task { @MainActor in
                        for id in batchIDs { self.inFlightHighlightIDs.remove(id) }
                        guard self.documentRevision == targetDocRevision else { return }
                        for (id, cache) in batchMap where !self.fullHighlightedFileIDs.contains(id) {
                            self.highlightCache[id] = cache
                        }
                        self.fullHighlightedFileIDs.formUnion(batchFullIDs)
                        self.highlightRevision += 1
                    }
                    offset = end
                }
            }

            // Phase 2: Quietly backfill full-file highlights at low priority for instant gap expansion
            if !needsFullBackfill.isEmpty, revCounter.get() == targetDocRevision {
                Task { @MainActor in
                    guard self.documentRevision == targetDocRevision else { return }
                    self.ensureAllFilesFullHighlighted(qos: .utility)
                }
            }
        }
    }

    func ensureAllFilesFullHighlighted(qos: DispatchQoS.QoSClass = .userInitiated) {
        let targets = document.files.filter {
            $0.language != .plainText
                && !fullHighlightedFileIDs.contains($0.id)
                && !inFlightFullHighlightIDs.contains($0.id)
        }
        guard !targets.isEmpty else { return }
        for f in targets { inFlightFullHighlightIDs.insert(f.id) }
        let targetDocRevision = documentRevision
        let revCounter = activeDocRevisionCounter
        DispatchQueue.global(qos: qos).async {
            final class FullBox: @unchecked Sendable {
                let lock = NSLock()
                var map: [String: FileHighlightCache] = [:]
            }
            let box = FullBox()
            DispatchQueue.concurrentPerform(iterations: targets.count) { idx in
                guard revCounter.get() == targetDocRevision else { return }
                let file = targets[idx]
                let cache = Self.computeHighlights(for: file, visibleContextLines: nil)
                box.lock.lock()
                box.map[file.id] = cache
                box.lock.unlock()
            }
            let finished = box.map
            let ids = targets.map(\.id)
            Task { @MainActor in
                for id in ids { self.inFlightFullHighlightIDs.remove(id) }
                guard self.documentRevision == targetDocRevision else { return }
                self.highlightCache.merge(finished) { _, new in new }
                self.fullHighlightedFileIDs.formUnion(finished.keys)
                self.highlightRevision += 1
            }
        }
    }

    func ensureFullHighlighted(for file: FileDiff) {
        guard file.language != .plainText,
              !fullHighlightedFileIDs.contains(file.id),
              !inFlightFullHighlightIDs.contains(file.id) else { return }
        inFlightFullHighlightIDs.insert(file.id)
        let fileID = file.id
        let targetDocRevision = documentRevision
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Self.computeHighlights(for: file, visibleContextLines: nil)
            Task { @MainActor in
                self.inFlightFullHighlightIDs.remove(fileID)
                guard self.documentRevision == targetDocRevision else { return }
                self.highlightCache[fileID] = result
                self.fullHighlightedFileIDs.insert(fileID)
                self.highlightRevision += 1
            }
        }
    }

    func ensureHighlighted(for file: FileDiff) {
        guard highlightCache[file.id] == nil,
              !inFlightHighlightIDs.contains(file.id),
              file.language != .plainText else { return }
        inFlightHighlightIDs.insert(file.id)

        let fileID = file.id
        let targetDocRevision = documentRevision
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Self.computeHighlights(for: file, visibleContextLines: nil)
            Task { @MainActor in
                self.inFlightHighlightIDs.remove(fileID)
                guard self.documentRevision == targetDocRevision else { return }
                self.highlightCache[fileID] = result
                self.fullHighlightedFileIDs.insert(fileID)
                self.highlightRevision += 1
            }
        }
    }

    private nonisolated static func computeVisibleBatch(
        files: [FileDiff],
        contextLines: Int
    ) -> (map: [String: FileHighlightCache], fullIDs: Set<String>) {
        final class BatchBox: @unchecked Sendable {
            let lock = NSLock()
            var map: [String: FileHighlightCache] = [:]
            var fullIDs: Set<String> = []
        }
        let box = BatchBox()
        DispatchQueue.concurrentPerform(iterations: files.count) { idx in
            let file = files[idx]
            let (cache, isFull) = computeHighlightsWithCoverage(for: file, visibleContextLines: contextLines)
            box.lock.lock()
            box.map[file.id] = cache
            if isFull { box.fullIDs.insert(file.id) }
            box.lock.unlock()
        }
        return (box.map, box.fullIDs)
    }

    private nonisolated static func computeHighlights(
        for file: FileDiff,
        visibleContextLines: Int?
    ) -> FileHighlightCache {
        computeHighlightsWithCoverage(for: file, visibleContextLines: visibleContextLines).cache
    }

    private nonisolated static func visibleLineRanges(
        for file: FileDiff,
        contextLines: Int
    ) -> (oldRanges: [Range<Int>], newRanges: [Range<Int>], hasHiddenLines: Bool) {
        let items = SideBySideBuilder.buildDisplayItems(for: file, contextLines: contextLines)
        var oldRanges: [Range<Int>] = []
        var newRanges: [Range<Int>] = []
        var hasHidden = false

        var curOldStart: Int? = nil
        var curOldEnd: Int = 0
        var curNewStart: Int? = nil
        var curNewEnd: Int = 0

        func flushOld() {
            if let s = curOldStart {
                oldRanges.append(s..<curOldEnd)
                curOldStart = nil
            }
        }
        func flushNew() {
            if let s = curNewStart {
                newRanges.append(s..<curNewEnd)
                curNewStart = nil
            }
        }

        for item in items {
            switch item {
            case .divider(let div):
                if !div.isUnloaded { hasHidden = true }
                flushOld()
                flushNew()
            case .row(let row):
                if let o = row.oldLineNumber {
                    let idx = o - 1
                    if let _ = curOldStart, idx <= curOldEnd {
                        curOldEnd = max(curOldEnd, idx + 1)
                    } else {
                        flushOld()
                        curOldStart = idx
                        curOldEnd = idx + 1
                    }
                }
                if let n = row.newLineNumber {
                    let idx = n - 1
                    if let _ = curNewStart, idx <= curNewEnd {
                        curNewEnd = max(curNewEnd, idx + 1)
                    } else {
                        flushNew()
                        curNewStart = idx
                        curNewEnd = idx + 1
                    }
                }
            }
        }
        flushOld()
        flushNew()
        return (oldRanges, newRanges, hasHidden)
    }

    private nonisolated static func computeHighlightsWithCoverage(
        for file: FileDiff,
        visibleContextLines: Int?
    ) -> (cache: FileHighlightCache, isFull: Bool) {
        let language = file.language

        let oldRanges: [Range<Int>]?
        let newRanges: [Range<Int>]?
        let isFull: Bool
        if let ctx = visibleContextLines, (file.oldLines != nil || file.newLines != nil) {
            let vis = visibleLineRanges(for: file, contextLines: ctx)
            if vis.hasHiddenLines {
                oldRanges = vis.oldRanges
                newRanges = vis.newRanges
                isFull = false
            } else {
                oldRanges = nil
                newRanges = nil
                isFull = true
            }
        } else {
            oldRanges = nil
            newRanges = nil
            isFull = true
        }

        final class SideBox: @unchecked Sendable {
            var oldMap: [Int: [SyntaxToken]] = [:]
            var newMap: [Int: [SyntaxToken]] = [:]
        }
        let sideBox = SideBox()

        @Sendable func highlightOld() {
            var map: [Int: [SyntaxToken]] = [:]
            if let oldLines = file.oldLines {
                let highlighted = TreeSitterEngine.shared.highlightLines(oldLines, language: language, lineRanges: oldRanges)
                for (idx, tokens) in highlighted.enumerated() where !tokens.isEmpty {
                    map[idx + 1] = tokens
                }
            } else {
                let presentOld = file.rows.compactMap { row -> (Int, String)? in
                    guard let ln = row.oldLineNumber, let text = row.oldText else { return nil }
                    return (ln, text)
                }
                let highlighted = TreeSitterEngine.shared.highlightLines(presentOld.map(\.1), language: language)
                for (i, tokens) in highlighted.enumerated() where !tokens.isEmpty {
                    map[presentOld[i].0] = tokens
                }
            }
            sideBox.oldMap = map
        }

        @Sendable func highlightNew() {
            var map: [Int: [SyntaxToken]] = [:]
            if let newLines = file.newLines {
                let highlighted = TreeSitterEngine.shared.highlightLines(newLines, language: language, lineRanges: newRanges)
                for (idx, tokens) in highlighted.enumerated() where !tokens.isEmpty {
                    map[idx + 1] = tokens
                }
            } else {
                let presentNew = file.rows.compactMap { row -> (Int, String)? in
                    guard let ln = row.newLineNumber, let text = row.newText else { return nil }
                    return (ln, text)
                }
                let highlighted = TreeSitterEngine.shared.highlightLines(presentNew.map(\.1), language: language)
                for (i, tokens) in highlighted.enumerated() where !tokens.isEmpty {
                    map[presentNew[i].0] = tokens
                }
            }
            sideBox.newMap = map
        }

        // Highlight old and new sides concurrently using concurrentPerform (inline-safe, zero pool starvation)
        DispatchQueue.concurrentPerform(iterations: 2) { side in
            if side == 0 {
                highlightOld()
            } else {
                highlightNew()
            }
        }

        return (FileHighlightCache(oldLineTokens: sideBox.oldMap, newLineTokens: sideBox.newMap), isFull)
    }

    // MARK: - Inline Review Comments

    func beginComment(file: FileDiff, side: DiffSide, lineNumber: Int, codeSnippet: String) {
        editingCommentID = nil
        editingCommentDraftText = ""
        activeCommentTarget = CommentTarget(
            filePath: file.commentFilePath,
            side: side,
            lineNumber: lineNumber,
            codeSnippet: codeSnippet
        )
        commentDraftText = ""
        commentRevision += 1
    }

    func saveDraftComment() {
        guard let target = activeCommentTarget else { return }
        let trimmed = commentDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let comment = ReviewComment(
            filePath: target.filePath,
            side: target.side,
            lineNumber: target.lineNumber,
            codeSnippet: target.codeSnippet,
            body: trimmed
        )
        comments.append(comment)
        activeCommentTarget = nil
        commentDraftText = ""
        commentRevision += 1
    }

    func cancelDraftComment() {
        activeCommentTarget = nil
        commentDraftText = ""
        commentRevision += 1
    }

    func beginEditingComment(id: UUID) {
        guard let comment = comments.first(where: { $0.id == id }) else { return }
        activeCommentTarget = nil
        commentDraftText = ""
        editingCommentID = id
        editingCommentDraftText = comment.body
        commentRevision += 1
    }

    func saveEditedComment() {
        guard let id = editingCommentID,
              let index = comments.firstIndex(where: { $0.id == id }) else {
            cancelEditingComment()
            return
        }
        let trimmed = editingCommentDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        comments[index].body = trimmed
        editingCommentID = nil
        editingCommentDraftText = ""
        commentRevision += 1
    }

    func cancelEditingComment() {
        editingCommentID = nil
        editingCommentDraftText = ""
        commentRevision += 1
    }

    func deleteComment(id: UUID) {
        comments.removeAll { $0.id == id }
        if editingCommentID == id {
            editingCommentID = nil
            editingCommentDraftText = ""
        }
        commentRevision += 1
    }

    func commentsForRow(filePath: String, oldLine: Int?, newLine: Int?) -> [ReviewComment] {
        comments.filter { comment in
            guard comment.filePath == filePath else { return false }
            switch comment.side {
            case .old: return oldLine != nil && comment.lineNumber == oldLine
            case .new: return newLine != nil && comment.lineNumber == newLine
            }
        }
    }

    func commentCount(for file: FileDiff) -> Int {
        comments.filter { $0.filePath == file.commentFilePath }.count
    }

    func buildReviewResult(status: String) -> ReviewSessionResult {
        ReviewSessionResult(
            id: id,
            title: document.title,
            source: document.sourceDescription,
            status: status,
            comments: comments
        )
    }

    func finishReview(status: String) {
        guard !hasSubmitted else { return }
        if status == "submitted", editingCommentID != nil {
            saveEditedComment()
        }
        hasSubmitted = true
        let result = buildReviewResult(status: status)
        if status == "submitted" || isReviewRequested || !comments.isEmpty {
            let save: @Sendable () -> Void = {
                do {
                    try ReviewStore.shared.save(result)
                } catch {
                    fputs("μdiff: warning: failed to persist review \(result.id): \(error.localizedDescription)\n", stderr)
                }
            }
            #if os(Windows)
            // Submitting the last review exits the process straight away, so finish writing first.
            save()
            #else
            DispatchQueue.global(qos: .utility).async(execute: save)
            #endif
        }
        completionHandler?(IPCResponse(ok: true, review: result))
        completionHandler = nil
    }
}

@MainActor
@Observable
final class UDiffAppState {
    var sessions: [DiffSession] = []
    var activeSessionID: String?
    var contextLines: Int {
        didSet {
            UserDefaults.standard.set(contextLines, forKey: "udiff.contextLines")
            // Reset per-gap expansions and session overrides when the user changes context lines
            for session in sessions {
                session.contextLinesOverride = nil
                session.invalidateDisplayItems()
                session.expansionsByFile = [:]
                session.ensureAllFilesFullHighlighted()
            }
        }
    }
    var fontSize: CGFloat {
        didSet {
            UserDefaults.standard.set(Double(fontSize), forKey: "udiff.fontSize.v2")
        }
    }
    private var inFlightOpens: Int = 0
    private var inFlightCommitLoads: Int = 0
    var hasInFlightOpens: Bool { inFlightOpens > 0 }
    var isLoading: Bool = false
    var errorMessage: String?
    var showOpenSheet: Bool = false
    let findController = DiffFindController()
    /// Invoked when the last open session is submitted; closing the main window terminates the app.
    @ObservationIgnored var onRequestWindowClose: (() -> Void)?
    @ObservationIgnored private var loadingSpinnerWorkItem: DispatchWorkItem?

    private var activeLoadsCount: Int { inFlightOpens + inFlightCommitLoads }

    private func beginLoading(isOpen: Bool) {
        if isOpen {
            inFlightOpens += 1
        } else {
            inFlightCommitLoads += 1
        }
        errorMessage = nil
        guard !isLoading, loadingSpinnerWorkItem == nil else { return }
        // Delay showing the loading overlay by 120ms so fast local diffs never flash a spinner
        // or trigger an unnecessary SwiftUI view-tree rebuild.
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.activeLoadsCount > 0 else { return }
            self.isLoading = true
        }
        loadingSpinnerWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    private func endLoading(isOpen: Bool) {
        if isOpen {
            inFlightOpens = max(0, inFlightOpens - 1)
        } else {
            inFlightCommitLoads = max(0, inFlightCommitLoads - 1)
        }
        if activeLoadsCount == 0 {
            loadingSpinnerWorkItem?.cancel()
            loadingSpinnerWorkItem = nil
            if isLoading {
                isLoading = false
            }
        }
    }

    /// Starts `DiffLoader.load` immediately on the calling background thread (e.g. IPC server thread)
    /// without waiting for a `@MainActor` hop first, overlapping git work with UI activation.
    nonisolated static func openFromBackground(
        appState: UDiffAppState,
        source: DiffSourceSpec,
        title: String? = nil,
        contextLines overrideContext: Int? = nil,
        waitForReview: Bool = false,
        requestID: String = UUID().uuidString,
        onActivate: (@MainActor @Sendable () -> Void)? = nil,
        completion: (@Sendable (IPCResponse) -> Void)? = nil
    ) {
        let clampedOverride = overrideContext.map { max(0, min(50, $0)) }
        let loadToken = LoadPairToken()
        Task { @MainActor in
            onActivate?()
            if loadToken.tryBegin() {
                appState.beginLoading(isOpen: true)
            }
        }

        do {
            let doc = try DiffLoader.load(source: source, customTitle: title)
            Task { @MainActor in
                if loadToken.markEndedAndWasBegun() {
                    appState.endLoading(isOpen: true)
                }
                let session = DiffSession(
                    id: requestID,
                    document: doc,
                    isReviewRequested: waitForReview,
                    contextLinesOverride: clampedOverride,
                    completionHandler: waitForReview ? completion : nil
                )
                appState.sessions.append(session)
                appState.activeSessionID = session.id
                let effectiveContext = clampedOverride ?? appState.contextLines
                session.prehighlightAllFiles(contextLines: effectiveContext)
                session.preloadAdjacentCommits(contextLines: effectiveContext)
                onActivate?()
                if !waitForReview {
                    completion?(IPCResponse(ok: true))
                }
            }
        } catch {
            Task { @MainActor in
                if loadToken.markEndedAndWasBegun() {
                    appState.endLoading(isOpen: true)
                }
                appState.errorMessage = error.localizedDescription
                completion?(IPCResponse(ok: false, error: error.localizedDescription))
            }
        }
    }

    init() {
        let savedContext = UserDefaults.standard.object(forKey: "udiff.contextLines") as? Int
        self.contextLines = savedContext ?? 6
        let savedFont = UserDefaults.standard.object(forKey: "udiff.fontSize.v2") as? Double
        self.fontSize = CGFloat(savedFont ?? 11.0)
    }

    var activeSession: DiffSession? {
        guard let activeSessionID else { return sessions.first }
        return sessions.first(where: { $0.id == activeSessionID }) ?? sessions.first
    }

    func open(
        source: DiffSourceSpec,
        title: String? = nil,
        contextLines overrideContext: Int? = nil,
        waitForReview: Bool = false,
        requestID: String = UUID().uuidString,
        completion: (@Sendable (IPCResponse) -> Void)? = nil
    ) {
        let appState = self
        DispatchQueue.global(qos: .userInitiated).async {
            Self.openFromBackground(
                appState: appState,
                source: source,
                title: title,
                contextLines: overrideContext,
                waitForReview: waitForReview,
                requestID: requestID,
                completion: completion
            )
        }
    }

    func selectCommit(in session: DiffSession, commitSHA: String) {
        guard let branch = session.document.branchContext else { return }

        // Always bump generation first so re-selecting the active commit cancels any in-flight load
        session.commitSelectionGeneration += 1
        let generation = session.commitSelectionGeneration
        guard branch.activeCommitSHA != commitSHA else { return }

        let effectiveContext = session.contextLinesOverride ?? contextLines
        // Instant path: restore previously viewed commit (including syntax highlights) from memory
        if session.restoreCachedCommit(sha: commitSHA, contextLines: effectiveContext) {
            return
        }

        let previousBranch = branch
        session.cancelPreloads()
        beginLoading(isOpen: false)

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let finalDoc = try DiffSession.loadCommitDocument(branch: previousBranch, commitSHA: commitSHA)
                Task { @MainActor in
                    self.endLoading(isOpen: false)
                    guard session.commitSelectionGeneration == generation else { return }
                    session.replaceDocument(finalDoc, contextLines: effectiveContext)
                }
            } catch {
                Task { @MainActor in
                    self.endLoading(isOpen: false)
                    guard session.commitSelectionGeneration == generation else { return }
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    func closeSession(_ session: DiffSession, status: String = "closed") {
        session.cancelPreloads()
        session.finishReview(status: status)
        sessions.removeAll { $0.id == session.id }
        if activeSessionID == session.id {
            activeSessionID = sessions.last?.id
        }
    }

    func submitReview(for session: DiffSession) {
        session.finishReview(status: "submitted")
        // Keep session open or close if it was an agent review? Closing cleanly signals completion!
        if session.isReviewRequested {
            session.cancelPreloads()
            sessions.removeAll { $0.id == session.id }
            if activeSessionID == session.id {
                activeSessionID = sessions.last?.id
            }
            if sessions.isEmpty {
                onRequestWindowClose?()
            }
        }
    }

    func finishAllWaitingSessions() {
        for session in sessions {
            session.cancelPreloads()
            session.finishReview(status: "closed")
        }
    }
}

private final class LockedInt: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int
    init(_ initial: Int) { self.value = initial }
    func get() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
    func set(_ newValue: Int) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
    @discardableResult
    func incrementAndGet() -> Int {
        lock.lock()
        value += 1
        let next = value
        lock.unlock()
        return next
    }
}

/// Ensures `beginLoading` and `endLoading` stay balanced even when `DiffLoader.load`
/// finishes before the initial `@MainActor` `beginLoading` task executes.
private final class LoadPairToken: @unchecked Sendable {
    private let lock = NSLock()
    private var begun = false
    private var ended = false

    func tryBegin() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if ended { return false }
        begun = true
        return true
    }

    func markEndedAndWasBegun() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        ended = true
        return begun
    }
}
