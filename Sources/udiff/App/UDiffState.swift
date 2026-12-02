import Foundation
import Observation
import UDiffCore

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
    @ObservationIgnored private var displayItemsCache: [String: (contextLines: Int, items: [DisplayItem])] = [:]
    @ObservationIgnored private var inFlightHighlightIDs: Set<String> = []
    private var completionHandler: (@Sendable (IPCResponse) -> Void)?
    private var hasSubmitted = false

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

    func replaceDocument(_ newDoc: DiffDocument) {
        self.document = newDoc
        self.selectedFileID = newDoc.files.first?.id
        self.expansionsByFile = [:]
        self.displayItemsCache = [:]
        self.activeCommentTarget = nil
        self.commentDraftText = ""
        self.editingCommentID = nil
        self.editingCommentDraftText = ""
        self.highlightCache = [:]
        self.inFlightHighlightIDs = []
        self.documentRevision += 1
        HoverWordBroadcaster.shared.setHoveredWord(nil)
        prehighlightAllFiles()
    }

    var selectedFile: FileDiff? {
        guard let selectedFileID else { return document.files.first }
        return document.files.first(where: { $0.id == selectedFileID }) ?? document.files.first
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
    }

    func expandAll(file: FileDiff, gapIndex: Int) {
        var fileExpansions = expansionsByFile[file.id] ?? [:]
        var gap = fileExpansions[gapIndex] ?? GapExpansion()
        gap.expandAll = true
        fileExpansions[gapIndex] = gap
        invalidateDisplayItems(forFileID: file.id)
        expansionsByFile[file.id] = fileExpansions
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
    }

    /// Pre-highlights all files in the document in parallel on background threads and applies
    /// the result in a single UI update so scrolling never stalls waiting for lazy highlighting.
    func prehighlightAllFiles() {
        let targets = document.files.filter {
            $0.language != .plainText
                && highlightCache[$0.id] == nil
                && !inFlightHighlightIDs.contains($0.id)
        }
        guard !targets.isEmpty else { return }
        for f in targets { inFlightHighlightIDs.insert(f.id) }

        let targetDocRevision = documentRevision
        DispatchQueue.global(qos: .userInitiated).async {
            final class ResultBox: @unchecked Sendable {
                let lock = NSLock()
                var map: [String: FileHighlightCache] = [:]
            }
            let box = ResultBox()

            DispatchQueue.concurrentPerform(iterations: targets.count) { idx in
                let file = targets[idx]
                let cache = Self.computeHighlights(for: file)
                box.lock.lock()
                box.map[file.id] = cache
                box.lock.unlock()
            }

            let finished = box.map
            let ids = targets.map(\.id)
            Task { @MainActor in
                for id in ids { self.inFlightHighlightIDs.remove(id) }
                guard self.documentRevision == targetDocRevision else { return }
                self.highlightCache.merge(finished) { _, new in new }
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
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Self.computeHighlights(for: file)
            Task { @MainActor in
                self.inFlightHighlightIDs.remove(fileID)
                self.highlightCache[fileID] = result
            }
        }
    }

    private nonisolated static func computeHighlights(for file: FileDiff) -> FileHighlightCache {
        let language = file.language
        var oldMap: [Int: [SyntaxToken]] = [:]
        var newMap: [Int: [SyntaxToken]] = [:]

        if let oldLines = file.oldLines {
            let highlighted = TreeSitterEngine.shared.highlightLines(oldLines, language: language)
            for (idx, tokens) in highlighted.enumerated() where !tokens.isEmpty {
                oldMap[idx + 1] = tokens
            }
        } else {
            let presentOld = file.rows.compactMap { row -> (Int, String)? in
                guard let ln = row.oldLineNumber, let text = row.oldText else { return nil }
                return (ln, text)
            }
            let highlighted = TreeSitterEngine.shared.highlightLines(presentOld.map(\.1), language: language)
            for (i, tokens) in highlighted.enumerated() where !tokens.isEmpty {
                oldMap[presentOld[i].0] = tokens
            }
        }

        if let newLines = file.newLines {
            let highlighted = TreeSitterEngine.shared.highlightLines(newLines, language: language)
            for (idx, tokens) in highlighted.enumerated() where !tokens.isEmpty {
                newMap[idx + 1] = tokens
            }
        } else {
            let presentNew = file.rows.compactMap { row -> (Int, String)? in
                guard let ln = row.newLineNumber, let text = row.newText else { return nil }
                return (ln, text)
            }
            let highlighted = TreeSitterEngine.shared.highlightLines(presentNew.map(\.1), language: language)
            for (i, tokens) in highlighted.enumerated() where !tokens.isEmpty {
                newMap[presentNew[i].0] = tokens
            }
        }

        return FileHighlightCache(oldLineTokens: oldMap, newLineTokens: newMap)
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
            DispatchQueue.global(qos: .utility).async {
                do {
                    try ReviewStore.shared.save(result)
                } catch {
                    fputs("μdiff: warning: failed to persist review \(result.id): \(error.localizedDescription)\n", stderr)
                }
            }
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
    var isLoading: Bool { inFlightOpens > 0 || inFlightCommitLoads > 0 }
    var errorMessage: String?
    var showOpenSheet: Bool = false
    /// Invoked when the last open session is submitted; closing the main window terminates the app.
    @ObservationIgnored var onRequestWindowClose: (() -> Void)?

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
        let clampedOverride = overrideContext.map { max(0, min(50, $0)) }
        inFlightOpens += 1
        errorMessage = nil

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let doc = try DiffLoader.load(source: source, customTitle: title)
                Task { @MainActor in
                    assert(self.inFlightOpens > 0)
                    self.inFlightOpens -= 1
                    let session = DiffSession(
                        id: requestID,
                        document: doc,
                        isReviewRequested: waitForReview,
                        contextLinesOverride: clampedOverride,
                        completionHandler: waitForReview ? completion : nil
                    )
                    self.sessions.append(session)
                    self.activeSessionID = session.id
                    session.prehighlightAllFiles()
                    if !waitForReview {
                        completion?(IPCResponse(ok: true))
                    }
                }
            } catch {
                Task { @MainActor in
                    assert(self.inFlightOpens > 0)
                    self.inFlightOpens -= 1
                    self.errorMessage = error.localizedDescription
                    completion?(IPCResponse(ok: false, error: error.localizedDescription))
                }
            }
        }
    }

    func selectCommit(in session: DiffSession, commitSHA: String) {
        guard let branch = session.document.branchContext,
              branch.activeCommitSHA != commitSHA else { return }

        let previousBranch = branch
        inFlightCommitLoads += 1
        errorMessage = nil

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let alreadyInBranch = previousBranch.commits.contains(where: { $0.id == commitSHA })
                var loaded: DiffDocument
                switch previousBranch.repoLocation {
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
                        includeBranchContext: !alreadyInBranch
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
                        repoLocation: previousBranch.repoLocation,
                        branchName: previousBranch.branchName,
                        activeCommitSHA: commitSHA,
                        commits: previousBranch.commits,
                        webContext: previousBranch.webContext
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
                let finalDoc = loaded
                Task { @MainActor in
                    assert(self.inFlightCommitLoads > 0)
                    self.inFlightCommitLoads -= 1
                    session.replaceDocument(finalDoc)
                }
            } catch {
                Task { @MainActor in
                    assert(self.inFlightCommitLoads > 0)
                    self.inFlightCommitLoads -= 1
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    func closeSession(_ session: DiffSession, status: String = "closed") {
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
            session.finishReview(status: "closed")
        }
    }
}
