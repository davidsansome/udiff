import Foundation
import Observation
import UDiffCore

/// Owns the app state for the Qt window: runs the IPC server, flattens the active session into rows
/// the window can draw, and tells it when to refresh.
@MainActor
final class BridgeController {
    static let shared = BridgeController()

    let state = UDiffAppState()
    private var callbacks = BridgeCallbacks()
    private var ipcServer: IPCServer?
    private var rows: [Row] = []

    private enum Row {
        case code(file: FileDiff, row: SideBySideRow)
        case divider(file: FileDiff, divider: CollapsedDivider)
        case other
    }

    /// Row type tags understood by the Qt side (`RowType` in windows/bridge.h).
    private enum Tag: Int32 {
        case spacer, header, image, binary, empty, code, divider, commentCard, commentEditor, composer, footer
    }

    var contextLines: Int { state.activeSession?.contextLinesOverride ?? state.contextLines }

    func file(_ index: Int32) -> FileDiff? {
        guard let files = state.activeSession?.document.files, files.indices.contains(Int(index)) else { return nil }
        return files[Int(index)]
    }

    // MARK: - Lifecycle

    func start(callbacks: BridgeCallbacks) -> Bool {
        self.callbacks = callbacks
        let appState = state
        let server = IPCServer { request, reply in
            UDiffAppState.openFromBackground(
                appState: appState,
                source: request.source,
                title: request.title,
                contextLines: request.contextLines,
                waitForReview: request.waitForReview,
                requestID: request.id,
                onActivate: { BridgeController.shared.activateWindow() },
                completion: reply
            )
        }
        do {
            try server.start()
            ipcServer = server
        } catch IPCError.alreadyRunning {
            return false
        } catch {
            // Still usable as a standalone viewer; only the CLI can't reach it.
            state.errorMessage = "The udiff command can't reach this window: \(error.localizedDescription)"
        }

        state.onRequestWindowClose = {
            DispatchQueue.main.async {
                let bridge = BridgeController.shared
                guard bridge.state.sessions.isEmpty, !bridge.state.hasInFlightOpens else { return }
                bridge.callbacks.closeWindow?(bridge.callbacks.context)
            }
        }
        observeState()

        DispatchQueue.global(qos: .background).asyncAfter(deadline: .now() + 0.6) {
            for language in DiffLanguage.allCases where language != .plainText {
                _ = TreeSitterEngine.shared.highlightQuery(for: language)
            }
        }
        return true
    }

    func shutdown() {
        callbacks = BridgeCallbacks()
        state.onRequestWindowClose = nil
        state.finishAllWaitingSessions()
        ipcServer?.stop()
        ipcServer = nil
    }

    private func activateWindow() {
        if ProcessInfo.processInfo.environment["UDIFF_BACKGROUND"] == "1" { return }
        callbacks.activate?(callbacks.context)
    }

    /// Reads everything the window draws, so any later change triggers one coalesced refresh.
    private func observeState() {
        withObservationTracking {
            _ = state.sessions.map { ($0.document.title, $0.comments.count) }
            _ = (state.activeSessionID, state.contextLines, state.fontSize, state.isLoading, state.errorMessage)
            if let session = state.activeSession {
                _ = (session.documentRevision, session.highlightRevision, session.expansionRevision)
                _ = (session.commentRevision, session.imageModeRevision, session.imageCompareRevision)
                _ = (session.contextLinesOverride, session.selectedFileID)
            }
        } onChange: {
            // Fires before the new value is stored; read it on the next turn of the main queue.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let bridge = BridgeController.shared
                    bridge.observeState()
                    bridge.callbacks.stateChanged?(bridge.callbacks.context)
                }
            }
        }
    }

    func selectSession(_ id: String) {
        guard state.sessions.contains(where: { $0.id == id }), state.activeSession?.id != id else { return }
        HoverWordBroadcaster.shared.clearAll()
        state.activeSessionID = id
    }

    // MARK: - JSON snapshots

    private func json(_ object: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    func stateJSON() -> String {
        var root: [String: Any] = [
            "loading": state.isLoading,
            "error": state.errorMessage ?? "",
            "contextLines": state.contextLines,
            "effectiveContext": contextLines,
            "fontSize": Double(state.fontSize),
            "sessions": state.sessions.map {
                ["id": $0.id, "title": $0.document.title, "review": $0.isReviewRequested] as [String: Any]
            }
        ]
        if let session = state.activeSession {
            let files = session.document.files
            root["active"] = session.id
            root["review"] = session.isReviewRequested
            root["commentTotal"] = session.comments.count
            root["commentCounts"] = files.map { session.commentCount(for: $0) }
            root["selectedFile"] = files.firstIndex { $0.id == session.selectedFileID } ?? -1
            root["imageModes"] = files.map { file in
                file.isImage ? ImageDiffMode.allCases.firstIndex(of: session.imageMode(for: file.id)) ?? 0 : 0
            }
            root["compareNew"] = files.map { $0.isImage && session.isCompareShowingNew(for: $0) }
            root["documentRevision"] = session.documentRevision
            root["highlightRevision"] = session.highlightRevision
            // Anything that changes which rows exist.
            root["layoutRevision"] = "\(session.expansionRevision)/\(session.commentRevision)/\(contextLines)"
        }
        return json(root)
    }

    func documentJSON() -> String {
        guard let session = state.activeSession else { return "{}" }
        let document = session.document
        var root: [String: Any] = [
            "title": document.title,
            "subtitle": document.subtitle ?? "",
            "added": document.totalAdded,
            "deleted": document.totalDeleted,
            "files": document.files.map(fileObject)
        ]
        let webContext = document.branchContext?.webContext
        if let commit = document.activeCommit {
            root["commit"] = commitObject(commit, webContext: webContext)
        }
        if let branch = document.branchContext, !branch.commits.isEmpty {
            root["branch"] = [
                "name": branch.branchName ?? "Commits",
                "url": branch.repoLocation.pullRequestWebURL?.absoluteString ?? "",
                "host": webContext?.displayHostName ?? "",
                "active": branch.activeCommitSHA,
                "expandCommits": branch.shouldExpandCommitsPaneOnLoad,
                "commits": branch.commits.map { commitObject($0, webContext: webContext) }
            ] as [String: Any]
        }
        return json(root)
    }

    private func fileObject(_ file: FileDiff) -> [String: Any] {
        let path = file.commentFilePath
        let slash = path.lastIndex(of: "/")
        var object: [String: Any] = [
            "status": file.status.rawValue,
            "path": file.displayPath,
            "name": slash.map { String(path[path.index(after: $0)...]) } ?? path,
            "dir": slash.map { String(path[..<$0]) } ?? "",
            "badge": file.typeBadgeLabel,
            "added": file.addedCount,
            "deleted": file.deletedCount,
            "expandable": file.hasFullSource || (file.status == .deleted && !file.rows.isEmpty)
        ]
        if let image = file.imageDiff {
            func side(_ size: ImagePixelSize?, _ data: Data?) -> [String: Any] {
                ["width": size?.width ?? 0, "height": size?.height ?? 0, "bytes": data?.count ?? -1]
            }
            object["image"] = [
                "old": side(image.oldPixelSize, image.oldData),
                "new": side(image.newPixelSize, image.newData)
            ]
        }
        return object
    }

    private func commitObject(_ commit: CommitInfo, webContext: RepoWebContext?) -> [String: Any] {
        [
            "sha": commit.id,
            "short": commit.shortHash,
            "subject": commit.subject,
            "author": commit.author,
            "date": commit.date,
            "subjectHTML": linkedHTML(commit.subject, webContext: webContext),
            "bodyHTML": linkedHTML(commit.formattedBody, webContext: webContext),
            "url": webContext?.commitURL(forSHA: commit.id)?.absoluteString ?? ""
        ]
    }

    private func linkedHTML(_ text: String, webContext: RepoWebContext?) -> String {
        func escape(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
                .replacingOccurrences(of: "\n", with: "<br>")
        }
        let source = text as NSString
        var html = ""
        var cursor = 0
        for link in CommitMessageLinkifier.detectLinks(in: text, webContext: webContext) {
            guard link.range.location >= cursor else { continue }
            html += escape(source.substring(with: NSRange(location: cursor, length: link.range.location - cursor)))
            html += "<a href=\"\(escape(link.url.absoluteString))\">\(escape(source.substring(with: link.range)))</a>"
            cursor = link.range.location + link.range.length
        }
        return html + escape(source.substring(from: cursor))
    }

    // MARK: - Rows

    /// Little-endian int32s and UTF-16 strings, decoded by `RowReader` in windows/bridge.cpp.
    private struct Writer {
        var bytes: [UInt8] = []

        mutating func int(_ value: Int) {
            withUnsafeBytes(of: Int32(truncatingIfNeeded: value).littleEndian) { bytes.append(contentsOf: $0) }
        }

        mutating func string(_ value: String?) {
            guard let value else { return int(-1) }
            let units = Array(value.utf16)
            int(units.count)
            units.withUnsafeBytes { bytes.append(contentsOf: $0) }
        }

        mutating func ranges(_ values: [CharacterRange], in original: String?) {
            int(values.count)
            for range in values {
                let start = TabExpansion.expandedOffset(forOriginalOffset: range.location, in: original ?? "")
                let end = TabExpansion.expandedOffset(forOriginalOffset: range.end, in: original ?? "")
                int(start)
                int(end - start)
            }
        }
    }

    /// Flattens the active session the same way as the macOS table (`rebuildFlatRows`).
    func rebuildRows() -> [UInt8] {
        rows = []
        var out = Writer()
        guard let session = state.activeSession else { return [] }

        func add(_ tag: Tag, file: Int, _ row: Row = .other) {
            out.int(Int(tag.rawValue))
            out.int(file)
            rows.append(row)
        }

        for (fileIndex, file) in session.document.files.enumerated() {
            add(.spacer, file: fileIndex)
            add(.header, file: fileIndex)

            if file.imageDiff != nil {
                add(.image, file: fileIndex)
            } else if file.status == .binary {
                add(.binary, file: fileIndex)
            } else if file.rows.isEmpty {
                add(.empty, file: fileIndex)
            } else {
                let path = file.commentFilePath
                let comments = session.comments.filter { $0.filePath == path }
                let target = session.activeCommentTarget.flatMap { $0.filePath == path ? $0 : nil }

                for item in session.displayItems(for: file, contextLines: contextLines) {
                    switch item {
                    case .row(let row):
                        add(.code, file: fileIndex, .code(file: file, row: row))
                        writeCode(row, to: &out)

                        func isOn(_ side: DiffSide, _ line: Int) -> Bool {
                            (side == .old ? row.oldLineNumber : row.newLineNumber) == line
                        }
                        for comment in comments where isOn(comment.side, comment.lineNumber) {
                            let editing = session.editingCommentID == comment.id
                            add(editing ? .commentEditor : .commentCard, file: fileIndex)
                            out.string(comment.id.uuidString)
                            out.int(comment.side == .old ? 0 : 1)
                            out.int(comment.lineNumber)
                            out.string(editing ? session.editingCommentDraftText : comment.body)
                        }
                        if let target, isOn(target.side, target.lineNumber) {
                            add(.composer, file: fileIndex)
                            out.string("")
                            out.int(target.side == .old ? 0 : 1)
                            out.int(target.lineNumber)
                            out.string(session.commentDraftText)
                        }

                    case .divider(let divider):
                        add(.divider, file: fileIndex, .divider(file: file, divider: divider))
                        out.int(divider.hiddenLineCount)
                        out.int((divider.canExpandDown ? 1 : 0) | (divider.canExpandUp ? 2 : 0)
                            | (divider.isUnloaded ? 4 : 0) | (divider.supportsBlockExpansion ? 8 : 0))
                    }
                }
            }
            add(.footer, file: fileIndex)
        }
        add(.spacer, file: -1)
        return out.bytes
    }

    private func writeCode(_ row: SideBySideRow, to out: inout Writer) {
        let kind: Int
        switch row.kind {
        case .unchanged, .unloadedGap: kind = 0
        case .added: kind = 1
        case .deleted: kind = 2
        case .modified: kind = 3
        }
        out.int(kind)
        out.int(row.oldLineNumber ?? -1)
        out.int(row.newLineNumber ?? -1)
        out.string(row.oldText.map { TabExpansion.expand($0) })
        out.string(row.newText.map { TabExpansion.expand($0) })
        out.ranges(row.oldHighlights, in: row.oldText)
        out.ranges(row.newHighlights, in: row.newText)
    }

    private func code(at index: Int) -> (file: FileDiff, row: SideBySideRow)? {
        guard rows.indices.contains(index), case .code(let file, let row) = rows[index] else { return nil }
        return (file, row)
    }

    func expandedText(row index: Int, side: DiffSide) -> String? {
        guard let row = code(at: index)?.row else { return nil }
        return (side == .old ? row.oldText : row.newText).map { TabExpansion.expand($0) }
    }

    func tokens(row index: Int, side: DiffSide) -> [Int32] {
        guard let (file, row) = code(at: index),
              let cache = state.activeSession?.highlightCache[file.id],
              let line = side == .old ? row.oldLineNumber : row.newLineNumber,
              let text = side == .old ? row.oldText : row.newText,
              let tokens = side == .old ? cache.oldLineTokens[line] : cache.newLineTokens[line] else { return [] }
        return tokens.flatMap { token -> [Int32] in
            let start = TabExpansion.expandedOffset(forOriginalOffset: token.range.location, in: text)
            let end = TabExpansion.expandedOffset(forOriginalOffset: token.range.end, in: text)
            return [Int32(start), Int32(end - start), Self.captureIndex(token.capture)]
        }
    }

    /// Index into the syntax palette in windows/theme.cpp.
    private static func captureIndex(_ capture: SyntaxCapture) -> Int32 {
        switch capture {
        case .keyword: return 0
        case .type: return 1
        case .function: return 2
        case .string: return 3
        case .number: return 4
        case .comment: return 5
        case .property: return 6
        case .attribute: return 7
        case .constant: return 8
        case .operator: return 9
        case .punctuation: return 10
        case .variable: return 11
        }
    }

    // MARK: - Find and selection

    func find(_ query: String, caseSensitive: Bool) -> [Int32] {
        let searchable = rows.enumerated().compactMap { index, entry -> DiffFindEngine.SearchableRow? in
            guard case .code(_, let row) = entry else { return nil }
            return .init(rowIndex: index, kind: row.kind, oldText: row.oldText, newText: row.newText)
        }
        let result = DiffFindEngine.search(query: query, caseSensitive: caseSensitive, in: searchable)
        func record(_ row: Int, _ side: DiffSide, _ range: CharacterRange, _ navigable: Bool) -> [Int32] {
            [Int32(row), side == .old ? 0 : 1, Int32(range.location), Int32(range.length), navigable ? 1 : 0]
        }
        // Navigable matches come first and in order; the rest are highlight-only twins on unchanged lines.
        let navigable = Set(result.matches)
        var values = result.matches.flatMap { record($0.rowIndex, $0.side, $0.range, true) }
        for (side, byRow) in [(DiffSide.old, result.oldMatchesByRow), (.new, result.newMatchesByRow)] {
            for (row, ranges) in byRow {
                for range in ranges where !navigable.contains(DiffFindMatch(rowIndex: row, side: side, range: range)) {
                    values += record(row, side, range, false)
                }
            }
        }
        return values
    }

    func selectionText(side: DiffSide, anchor: DiffTextPosition, head: DiffTextPosition) -> String {
        guard let fileID = code(at: anchor.rowIndex)?.file.id else { return "" }
        let selection = DiffTextSelection(fileID: fileID, side: side, anchor: anchor, head: head)
        let entries = selection.rowRange.compactMap { index in
            code(at: index).map { (rowIndex: index, fileID: $0.file.id, oldText: $0.row.oldText, newText: $0.row.newText) }
        }
        return selection.extractText(from: entries)
    }

    // MARK: - Actions

    func expand(row index: Int, action: Int32) {
        guard let session = state.activeSession, rows.indices.contains(index),
              case .divider(let file, let divider) = rows[index], !divider.isUnloaded else { return }
        switch action {
        case 0: session.expand10(file: file, gapIndex: divider.gapIndex, direction: .down)
        case 1: session.expandBlock(file: file, divider: divider, direction: .down)
        case 2: session.expandAll(file: file, gapIndex: divider.gapIndex)
        case 3: session.expandBlock(file: file, divider: divider, direction: .up)
        case 4: session.expand10(file: file, gapIndex: divider.gapIndex, direction: .up)
        default: break
        }
    }

    func beginComment(row index: Int, side: DiffSide) {
        guard let (file, row) = code(at: index),
              let line = side == .old ? row.oldLineNumber : row.newLineNumber else { return }
        state.activeSession?.beginComment(
            file: file,
            side: side,
            lineNumber: line,
            codeSnippet: (side == .old ? row.oldText : row.newText) ?? ""
        )
    }

    // MARK: - Images

    private static let imageQueue = DispatchQueue(label: "udiff.image.decode", qos: .userInitiated)

    func requestImage(file index: Int32, which: Int32, request: Int32) {
        let image = file(index)?.imageDiff
        Self.imageQueue.async {
            var pixels: [UInt8]?
            var (width, height, changed, total) = (0, 0, 0, 0)
            if which == 2 {
                if let result = ImageDiffEngine.computePixelDiff(oldData: image?.oldData, newData: image?.newData) {
                    (pixels, width, height) = (result.pixels, result.width, result.height)
                    (changed, total) = (result.changedPixelCount, result.totalPixelCount)
                }
            } else if let data = which == 0 ? image?.oldData : image?.newData,
                      let decoded = ImageDiffEngine.decodeImage(from: data) {
                (pixels, width, height) = (decoded.pixels, decoded.width, decoded.height)
            }
            let (finalPixels, w, h, c, t) = (pixels, width, height, changed, total)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let callbacks = BridgeController.shared.callbacks
                    if let finalPixels {
                        finalPixels.withUnsafeBufferPointer {
                            callbacks.imageReady?(callbacks.context, request, Int32(w), Int32(h), Int64(c), Int64(t), $0.baseAddress)
                        }
                    } else {
                        callbacks.imageReady?(callbacks.context, request, 0, 0, 0, 0, nil)
                    }
                }
            }
        }
    }
}
