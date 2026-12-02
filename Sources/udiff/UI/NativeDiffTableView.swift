import AppKit
import CoreText
import SwiftUI
import UDiffCore

// MARK: - Flattened Table Row Model

enum FlatDiffRow {
    case fileHeader(FileDiff)
    case binaryPlaceholder(FileDiff)
    case emptyPlaceholder(FileDiff)
    case codeRow(file: FileDiff, row: SideBySideRow)
    case divider(file: FileDiff, divider: CollapsedDivider)
    case commentCard(file: FileDiff, comment: ReviewComment)
    case commentEditor(file: FileDiff, comment: ReviewComment)
    case commentComposer(file: FileDiff, target: CommentTarget)
    case fileCardFooter
    case fileSpacer
}

private let kCardHorizontalInset: CGFloat = 10.0
private let kCardCornerRadius: CGFloat = 8.0
private let kCommentFormRowHeight: CGFloat = 148.0

// MARK: - SwiftUI Bridge for Native AppKit NSTableView

struct NativeDiffTableView: NSViewRepresentable {
    let session: DiffSession
    let contextLines: Int
    let fontSize: CGFloat
    let documentRevision: Int
    let highlightRevision: Int
    let expansionRevision: Int
    let commentRevision: Int
    @Binding var scrollToFileID: String?

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session, scrollToFileID: $scrollToFileID)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = UDiffTheme.canvasBg

        let tableView = NSTableView()
        tableView.headerView = nil
        tableView.rowSizeStyle = .custom
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.selectionHighlightStyle = .none
        tableView.backgroundColor = UDiffTheme.canvasBg
        tableView.usesAutomaticRowHeights = false
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("diffColumn"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)

        tableView.delegate = context.coordinator
        tableView.dataSource = context.coordinator

        scrollView.documentView = tableView
        context.coordinator.attach(scrollView: scrollView, tableView: tableView)
        context.coordinator.sync(
            session: session,
            contextLines: contextLines,
            fontSize: fontSize,
            documentRevision: documentRevision,
            highlightRevision: highlightRevision,
            expansionRevision: expansionRevision,
            commentRevision: commentRevision
        )
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.scrollToFileIDBinding = $scrollToFileID
        let didChangeDoc = context.coordinator.sync(
            session: session,
            contextLines: contextLines,
            fontSize: fontSize,
            documentRevision: documentRevision,
            highlightRevision: highlightRevision,
            expansionRevision: expansionRevision,
            commentRevision: commentRevision
        )
        if didChangeDoc {
            if scrollToFileID != nil {
                DispatchQueue.main.async {
                    scrollToFileID = nil
                }
            }
        } else if let targetID = scrollToFileID {
            context.coordinator.scrollToFile(id: targetID)
        }
    }

    // MARK: - Coordinator (NSTableViewDataSource + Delegate)

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private var session: DiffSession
        var scrollToFileIDBinding: Binding<String?>

        private weak var scrollView: NSScrollView?
        private weak var tableView: NSTableView?

        private var flatRows: [FlatDiffRow] = []
        private var fileStartRowIndex: [String: Int] = [:]
        private var fileYRange: [(fileID: String, minY: CGFloat, maxY: CGFloat)] = []
        private var fontSize: CGFloat = 11.0
        private var contextLines: Int = 6

        private var lastDocID: String = ""
        private var lastContextLines: Int = -1
        private var lastFontSize: CGFloat = -1
        private var lastHighlightRevision: Int = -1
        private var lastExpansionRevision: Int = -1
        private var lastCommentRevision: Int = -1

        private var isProgrammaticScroll = false
        private var scrollAnimationGeneration: Int = 0
        private var lastFocusCheckTime: CFAbsoluteTime = 0
        nonisolated(unsafe) private var scrollObserver: NSObjectProtocol?

        init(session: DiffSession, scrollToFileID: Binding<String?>) {
            self.session = session
            self.scrollToFileIDBinding = scrollToFileID
            super.init()
        }

        deinit {
            if let scrollObserver {
                NotificationCenter.default.removeObserver(scrollObserver)
            }
        }

        func attach(scrollView: NSScrollView, tableView: NSTableView) {
            self.scrollView = scrollView
            self.tableView = tableView

            scrollView.contentView.postsBoundsChangedNotifications = true
            scrollObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleScrollBoundsChanged()
                }
            }
        }

        @discardableResult
        func sync(
            session: DiffSession,
            contextLines: Int,
            fontSize: CGFloat,
            documentRevision: Int,
            highlightRevision: Int,
            expansionRevision: Int,
            commentRevision: Int
        ) -> Bool {
            let docKey = "\(session.id)|\(documentRevision)"
            let docChanged = docKey != lastDocID
            let structureChanged = docChanged
                || contextLines != lastContextLines
                || expansionRevision != lastExpansionRevision
                || commentRevision != lastCommentRevision
            let fontChanged = fontSize != lastFontSize
            let highlightsChanged = highlightRevision != lastHighlightRevision

            self.session = session
            self.contextLines = contextLines
            self.fontSize = fontSize

            guard structureChanged || fontChanged || highlightsChanged else { return false }

            lastDocID = docKey
            lastContextLines = contextLines
            lastFontSize = fontSize
            lastHighlightRevision = highlightRevision
            lastExpansionRevision = expansionRevision
            lastCommentRevision = commentRevision

            if structureChanged || fontChanged {
                if docChanged {
                    scrollAnimationGeneration += 1
                    isProgrammaticScroll = true
                    defer { isProgrammaticScroll = false }

                    // Cancel any in-flight scroll animation and scroll to top before reloadData
                    // so NSTableView populates rows starting at 0, then lay out and pin to top again.
                    scrollToTop()
                    rebuildFlatRows()
                    tableView?.reloadData()
                    tableView?.layoutSubtreeIfNeeded()
                    scrollToTop()
                } else {
                    rebuildFlatRows()
                    tableView?.reloadData()
                    tableView?.layoutSubtreeIfNeeded()
                    if let scrollView {
                        let clipView = scrollView.contentView
                        let clampedOrigin = clipView.constrainBoundsRect(clipView.bounds).origin
                        if clampedOrigin != clipView.bounds.origin {
                            clipView.scroll(to: clampedOrigin)
                            scrollView.reflectScrolledClipView(clipView)
                        }
                    }
                }
            } else if highlightsChanged {
                // Only repaint visible code rows in-place — zero reloadData, zero scroll jump!
                refreshVisibleCodeCells()
            }
            return docChanged
        }

        private func scrollToTop() {
            guard let scrollView else { return }
            let clipView = scrollView.contentView
            let topOrigin = NSPoint(x: 0, y: -scrollView.contentInsets.top)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0
                clipView.animator().setBoundsOrigin(topOrigin)
            }
            clipView.scroll(to: topOrigin)
            scrollView.reflectScrolledClipView(clipView)
        }

        private func refreshVisibleCodeCells() {
            guard let tableView else { return }
            let visibleRange = tableView.rows(in: tableView.visibleRect)
            guard visibleRange.location != NSNotFound, visibleRange.length > 0 else { return }
            for rowIdx in visibleRange.location..<(visibleRange.location + visibleRange.length) {
                guard rowIdx < flatRows.count,
                      case .codeRow(let file, let row) = flatRows[rowIdx],
                      let cell = tableView.view(atColumn: 0, row: rowIdx, makeIfNecessary: false) as? CodeRowCellView else {
                    continue
                }
                let cache = session.highlightCache[file.id]
                let oldTokens = row.oldLineNumber.flatMap { cache?.oldLineTokens[$0] } ?? []
                let newTokens = row.newLineNumber.flatMap { cache?.newLineTokens[$0] } ?? []
                cell.updateTokens(oldTokens: oldTokens, newTokens: newTokens)
            }
        }

        private func rebuildFlatRows() {
            var rows: [FlatDiffRow] = []
            var startMap: [String: Int] = [:]
            var ranges: [(String, CGFloat, CGFloat)] = []

            let codeRowH = ceil(fontSize * 1.55)
            var currentY: CGFloat = 0

            // Top canvas margin
            rows.append(.fileSpacer)
            currentY += 12

            for (fileIndex, file) in session.document.files.enumerated() {
                if fileIndex > 0 {
                    rows.append(.fileSpacer)
                    currentY += 14
                }

                let fileStartY = currentY
                startMap[file.id] = rows.count
                rows.append(.fileHeader(file))
                currentY += 36

                if file.status == .binary {
                    rows.append(.binaryPlaceholder(file))
                    currentY += 44
                } else if file.rows.isEmpty {
                    rows.append(.emptyPlaceholder(file))
                    currentY += 40
                } else {
                    let items = session.displayItems(for: file, contextLines: contextLines)
                    let fileComments = session.comments.filter { $0.filePath == file.commentFilePath }
                    let activeTarget = session.activeCommentTarget

                    for item in items {
                        switch item {
                        case .row(let sbsRow):
                            rows.append(.codeRow(file: file, row: sbsRow))
                            currentY += codeRowH

                            if !fileComments.isEmpty {
                                for c in fileComments {
                                    let matches = (c.side == .old && sbsRow.oldLineNumber == c.lineNumber)
                                        || (c.side == .new && sbsRow.newLineNumber == c.lineNumber)
                                    if matches {
                                        if session.editingCommentID == c.id {
                                            rows.append(.commentEditor(file: file, comment: c))
                                            currentY += kCommentFormRowHeight
                                        } else {
                                            rows.append(.commentCard(file: file, comment: c))
                                            currentY += estimatedCommentHeight(c.body)
                                        }
                                    }
                                }
                            }

                            if let target = activeTarget, target.filePath == file.commentFilePath {
                                let matches = (target.side == .old && sbsRow.oldLineNumber == target.lineNumber)
                                    || (target.side == .new && sbsRow.newLineNumber == target.lineNumber)
                                if matches {
                                    rows.append(.commentComposer(file: file, target: target))
                                    currentY += kCommentFormRowHeight
                                }
                            }

                        case .divider(let divider):
                            rows.append(.divider(file: file, divider: divider))
                            currentY += 30
                        }
                    }
                }

                // Rounded bottom cap for the file card
                rows.append(.fileCardFooter)
                currentY += 8

                ranges.append((file.id, fileStartY, currentY))
            }

            // Bottom canvas margin
            rows.append(.fileSpacer)
            self.flatRows = rows
            self.fileStartRowIndex = startMap
            self.fileYRange = ranges
        }

        private func estimatedCommentHeight(_ body: String) -> CGFloat {
            let lineCount = max(1, body.components(separatedBy: "\n").count + body.count / 90)
            return CGFloat(44 + lineCount * 17)
        }

        func scrollToFile(id: String) {
            guard let rowIdx = fileStartRowIndex[id],
                  let tableView,
                  let scrollView else {
                scrollToFileIDBinding.wrappedValue = nil
                return
            }
            scrollAnimationGeneration += 1
            let generation = scrollAnimationGeneration
            isProgrammaticScroll = true
            let rect = tableView.rect(ofRow: rowIdx)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.20
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                scrollView.contentView.animator().setBoundsOrigin(NSPoint(x: 0, y: rect.minY))
            } completionHandler: {
                Task { @MainActor in
                    guard self.scrollAnimationGeneration == generation else { return }
                    self.isProgrammaticScroll = false
                    if self.scrollToFileIDBinding.wrappedValue == id {
                        self.scrollToFileIDBinding.wrappedValue = nil
                    }
                }
            }
        }

        private func handleScrollBoundsChanged() {
            guard !isProgrammaticScroll, let scrollView else { return }
            let now = CFAbsoluteTimeGetCurrent()
            guard now - lastFocusCheckTime >= 0.08 else { return }
            lastFocusCheckTime = now

            let visRect = scrollView.contentView.bounds
            let visTop = visRect.minY
            let visBot = visRect.maxY

            var bestID: String?
            var bestOverlap: CGFloat = 0
            for entry in fileYRange {
                let overlap = max(0, min(visBot, entry.maxY) - max(visTop, entry.minY))
                if overlap > bestOverlap {
                    bestOverlap = overlap
                    bestID = entry.fileID
                }
            }

            if let bestID, session.selectedFileID != bestID {
                ScrollProfiler.shared.recordFocusChange(bestID)
                session.selectedFileID = bestID
            }
        }

        // MARK: - NSTableViewDataSource & Delegate

        func numberOfRows(in tableView: NSTableView) -> Int {
            flatRows.count
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            guard row < flatRows.count else { return 18 }
            switch flatRows[row] {
            case .fileHeader: return 36
            case .binaryPlaceholder: return 44
            case .emptyPlaceholder: return 40
            case .codeRow: return ceil(fontSize * 1.55)
            case .divider: return 30
            case .commentCard(_, let c): return estimatedCommentHeight(c.body)
            case .commentEditor: return kCommentFormRowHeight
            case .commentComposer: return kCommentFormRowHeight
            case .fileCardFooter: return 8
            case .fileSpacer: return 14
            }
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard row < flatRows.count else { return nil }
            switch flatRows[row] {
            case .codeRow(let file, let sbsRow):
                let id = NSUserInterfaceItemIdentifier("CodeRowCell")
                let cell: CodeRowCellView
                if let reused = tableView.makeView(withIdentifier: id, owner: self) as? CodeRowCellView {
                    cell = reused
                } else {
                    let t0 = CFAbsoluteTimeGetCurrent()
                    cell = CodeRowCellView()
                    cell.identifier = id
                    ScrollProfiler.shared.recordMakeNSView((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                }
                let cache = session.highlightCache[file.id]
                let oldTokens = sbsRow.oldLineNumber.flatMap { cache?.oldLineTokens[$0] } ?? []
                let newTokens = sbsRow.newLineNumber.flatMap { cache?.newLineTokens[$0] } ?? []
                let t0 = CFAbsoluteTimeGetCurrent()
                cell.configure(
                    row: sbsRow,
                    oldTokens: oldTokens,
                    newTokens: newTokens,
                    fontSize: fontSize,
                    onAddComment: { [weak self] side, lineNumber, snippet in
                        self?.session.beginComment(
                            file: file,
                            side: side,
                            lineNumber: lineNumber,
                            codeSnippet: snippet
                        )
                    }
                )
                ScrollProfiler.shared.recordUpdateNSView((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                return cell

            case .fileHeader(let file):
                let id = NSUserInterfaceItemIdentifier("FileHeaderCell")
                let view = FileHeaderRowView(
                    file: file,
                    onExpandAll: { [weak self] in
                        guard let self else { return }
                        self.session.expandAllInFile(file, contextLines: self.contextLines)
                    },
                    onCollapseAll: { [weak self] in
                        self?.session.collapseAllInFile(file)
                    }
                )
                if let reused = tableView.makeView(withIdentifier: id, owner: self) as? NSHostingView<FileHeaderRowView> {
                    reused.rootView = view
                    return reused
                }
                let host = NSHostingView(rootView: view)
                host.identifier = id
                return host

            case .divider(let file, let divider):
                let id = NSUserInterfaceItemIdentifier("DividerCell")
                let view = CollapsedDividerRowView(
                    divider: divider,
                    onExpandDown10: { [weak self] in self?.session.expand10(file: file, gapIndex: divider.gapIndex, direction: .down) },
                    onExpandDownBlock: { [weak self] in self?.session.expandBlock(file: file, divider: divider, direction: .down) },
                    onExpandAll: { [weak self] in self?.session.expandAll(file: file, gapIndex: divider.gapIndex) },
                    onExpandUp10: { [weak self] in self?.session.expand10(file: file, gapIndex: divider.gapIndex, direction: .up) },
                    onExpandUpBlock: { [weak self] in self?.session.expandBlock(file: file, divider: divider, direction: .up) }
                )
                if let reused = tableView.makeView(withIdentifier: id, owner: self) as? NSHostingView<CollapsedDividerRowView> {
                    reused.rootView = view
                    return reused
                }
                let host = NSHostingView(rootView: view)
                host.identifier = id
                return host

            case .binaryPlaceholder(let file):
                return makePlaceholderCell(tableView: tableView, text: "Binary file (\(file.displayPath)) — cannot be shown as a text diff.")

            case .emptyPlaceholder:
                return makePlaceholderCell(tableView: tableView, text: "No line edits (file renamed or mode changed).")

            case .commentCard(_, let comment):
                let host = NSHostingView(rootView: InlineCommentCardView(
                    comment: comment,
                    onEdit: { [weak self] in
                        self?.session.beginEditingComment(id: comment.id)
                    },
                    onDelete: { [weak self] in
                        self?.session.deleteComment(id: comment.id)
                    }
                ))
                return host

            case .commentEditor(_, let comment):
                let host = NSHostingView(rootView: InlineCommentEditorView(
                    comment: comment,
                    session: session
                ))
                return host

            case .commentComposer(_, let target):
                let host = NSHostingView(rootView: InlineCommentComposerView(
                    target: target,
                    session: session
                ))
                return host

            case .fileCardFooter:
                let id = NSUserInterfaceItemIdentifier("CardFooterCell")
                if let reused = tableView.makeView(withIdentifier: id, owner: self) {
                    return reused
                }
                let v = CardFooterCellView()
                v.identifier = id
                return v

            case .fileSpacer:
                let id = NSUserInterfaceItemIdentifier("SpacerCell")
                if let reused = tableView.makeView(withIdentifier: id, owner: self) {
                    return reused
                }
                let v = SpacerCellView()
                v.identifier = id
                return v
            }
        }

        private func makePlaceholderCell(tableView: NSTableView, text: String) -> NSView {
            let id = NSUserInterfaceItemIdentifier("PlaceholderCell")
            let tf = (tableView.makeView(withIdentifier: id, owner: self) as? NSTextField) ?? {
                let t = NSTextField(labelWithString: "")
                t.identifier = id
                t.alignment = .center
                t.textColor = .secondaryLabelColor
                t.font = .systemFont(ofSize: 12)
                return t
            }()
            tf.stringValue = text
            return tf
        }
    }
}

// MARK: - Spacer & Rounded Card Footer Cells

private final class SpacerCellView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        UDiffTheme.canvasBg.setFill()
        dirtyRect.fill()
    }
}

private final class CardFooterCellView: NSView {
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setFillColor(UDiffTheme.canvasBg.cgColor)
        ctx.fill(bounds)

        let cardRect = CGRect(
            x: kCardHorizontalInset,
            y: 0,
            width: max(0, bounds.width - kCardHorizontalInset * 2),
            height: bounds.height
        )
        let r = min(kCardCornerRadius, cardRect.height)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: cardRect.minX, y: cardRect.minY))
        path.addLine(to: CGPoint(x: cardRect.minX, y: cardRect.maxY - r))
        path.addQuadCurve(to: CGPoint(x: cardRect.minX + r, y: cardRect.maxY), control: CGPoint(x: cardRect.minX, y: cardRect.maxY))
        path.addLine(to: CGPoint(x: cardRect.maxX - r, y: cardRect.maxY))
        path.addQuadCurve(to: CGPoint(x: cardRect.maxX, y: cardRect.maxY - r), control: CGPoint(x: cardRect.maxX, y: cardRect.maxY))
        path.addLine(to: CGPoint(x: cardRect.maxX, y: cardRect.minY))
        path.closeSubpath()

        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(NSColor.textBackgroundColor.cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        // Left, bottom, right 1px card border
        let strokePath = CGMutablePath()
        strokePath.move(to: CGPoint(x: cardRect.minX + 0.5, y: cardRect.minY))
        strokePath.addLine(to: CGPoint(x: cardRect.minX + 0.5, y: cardRect.maxY - r))
        strokePath.addQuadCurve(to: CGPoint(x: cardRect.minX + r, y: cardRect.maxY - 0.5), control: CGPoint(x: cardRect.minX + 0.5, y: cardRect.maxY - 0.5))
        strokePath.addLine(to: CGPoint(x: cardRect.maxX - r, y: cardRect.maxY - 0.5))
        strokePath.addQuadCurve(to: CGPoint(x: cardRect.maxX - 0.5, y: cardRect.maxY - r), control: CGPoint(x: cardRect.maxX - 0.5, y: cardRect.maxY - 0.5))
        strokePath.addLine(to: CGPoint(x: cardRect.maxX - 0.5, y: cardRect.minY))

        ctx.addPath(strokePath)
        ctx.setStrokeColor(UDiffTheme.cardBorder.cgColor)
        ctx.setLineWidth(1.0)
        ctx.strokePath()
    }
}

// MARK: - Native AppKit Dual-Pane Code Row Cell (120fps CoreText + Recycled!)

final class CodeRowCellView: NSView {
    private var row: SideBySideRow?
    private var oldExpanded: String = ""
    private var newExpanded: String = ""
    private var oldHasTabs = false
    private var newHasTabs = false
    private var oldTokens: [SyntaxToken] = []
    private var newTokens: [SyntaxToken] = []
    private var fontSize: CGFloat = 11.0
    private var onAddComment: ((DiffSide, Int, String) -> Void)?

    private var cachedOldCTLine: CTLine?
    private var cachedNewCTLine: CTLine?
    private var cachedAppearanceName: NSAppearance.Name?

    private var hoveredWord: String?
    private var oldHoverMatches: [CharacterRange] = []
    private var newHoverMatches: [CharacterRange] = []

    private let gutterWidth: CGFloat = 48.0
    private let textLeftPadding: CGFloat = 4.0

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            HoverWordBroadcaster.shared.registerRow(self)
            let cur = HoverWordBroadcaster.shared.currentWord
            if hoveredWord != cur {
                applyHoveredWord(cur)
            }
        } else {
            HoverWordBroadcaster.shared.unregisterRow(self)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        cachedOldCTLine = nil
        cachedNewCTLine = nil
        needsDisplay = true
    }

    func configure(
        row: SideBySideRow,
        oldTokens: [SyntaxToken],
        newTokens: [SyntaxToken],
        fontSize: CGFloat,
        onAddComment: @escaping (DiffSide, Int, String) -> Void
    ) {
        self.onAddComment = onAddComment

        let rowChanged = self.row != row
        let fontChanged = self.fontSize != fontSize
        let tokensChanged = self.oldTokens != oldTokens || self.newTokens != newTokens

        if rowChanged {
            self.row = row
            let oText = row.oldText ?? ""
            let nText = row.newText ?? ""
            self.oldHasTabs = oText.contains("\t")
            self.newHasTabs = nText.contains("\t")
            self.oldExpanded = oldHasTabs ? oText.replacingOccurrences(of: "\t", with: "    ") : oText
            self.newExpanded = newHasTabs ? nText.replacingOccurrences(of: "\t", with: "    ") : nText
            recomputeHoverMatches()
        }
        self.oldTokens = oldTokens
        self.newTokens = newTokens
        self.fontSize = fontSize

        if rowChanged || fontChanged || tokensChanged {
            cachedOldCTLine = nil
            cachedNewCTLine = nil
            needsDisplay = true
        }
    }

    func updateTokens(oldTokens: [SyntaxToken], newTokens: [SyntaxToken]) {
        guard self.oldTokens != oldTokens || self.newTokens != newTokens else { return }
        self.oldTokens = oldTokens
        self.newTokens = newTokens
        cachedOldCTLine = nil
        cachedNewCTLine = nil
        needsDisplay = true
    }

    func applyHoveredWord(_ word: String?) {
        self.hoveredWord = word
        let hadAny = !oldHoverMatches.isEmpty || !newHoverMatches.isEmpty
        recomputeHoverMatches()
        if hadAny || !oldHoverMatches.isEmpty || !newHoverMatches.isEmpty {
            needsDisplay = true
        }
    }

    private func recomputeHoverMatches() {
        guard let word = hoveredWord, !word.isEmpty else {
            oldHoverMatches = []
            newHoverMatches = []
            return
        }
        oldHoverMatches = oldExpanded.contains(word) ? WordMatcher.occurrences(of: word, in: oldExpanded) : []
        newHoverMatches = newExpanded.contains(word) ? WordMatcher.occurrences(of: word, in: newExpanded) : []
    }

    func wordAtWindowPoint(_ windowPoint: NSPoint) -> String? {
        let p = convert(windowPoint, from: nil)
        let cardLeft = kCardHorizontalInset
        let cardWidth = max(0, bounds.width - kCardHorizontalInset * 2)
        guard p.x >= cardLeft && p.x <= cardLeft + cardWidth else { return nil }
        let localX = p.x - cardLeft
        let halfW = floor(cardWidth / 2.0)
        let advance = FontMetricsCache.metrics(for: fontSize).advance
        guard advance > 0 else { return nil }

        if localX < halfW {
            let x = localX - gutterWidth - textLeftPadding
            guard x >= 0 else { return nil }
            let col = Int(floor(x / advance))
            return WordMatcher.word(atUTF16Offset: col, in: oldExpanded)
        } else {
            let x = (localX - halfW - 1.0) - gutterWidth - textLeftPadding
            guard x >= 0 else { return nil }
            let col = Int(floor(x / advance))
            return WordMatcher.word(atUTF16Offset: col, in: newExpanded)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let row else { super.mouseDown(with: event); return }
        let p = convert(event.locationInWindow, from: nil)
        let cardLeft = kCardHorizontalInset
        let cardWidth = max(0, bounds.width - kCardHorizontalInset * 2)
        let localX = p.x - cardLeft
        let halfW = floor(cardWidth / 2.0)

        // Clicking in either line-number gutter opens the inline comment composer on that line
        if localX >= 0 && localX < gutterWidth, let ln = row.oldLineNumber {
            onAddComment?(.old, ln, row.oldText ?? "")
            return
        }
        if localX > halfW && localX < halfW + 1 + gutterWidth, let ln = row.newLineNumber {
            onAddComment?(.new, ln, row.newText ?? "")
            return
        }
        super.mouseDown(with: event)
    }

    private func expandedOffset(for originalOffset: Int, original: String, hasTabs: Bool) -> Int {
        guard hasTabs else { return originalOffset }
        let units = Array(original.utf16)
        let clamped = max(0, min(originalOffset, units.count))
        var extra = 0
        for i in 0..<clamped where units[i] == 9 { extra += 3 }
        return clamped + extra
    }

    private func buildCTLine(expanded: String, original: String, hasTabs: Bool, tokens: [SyntaxToken]) -> CTLine {
        let t0 = CFAbsoluteTimeGetCurrent()
        let font = FontMetricsCache.metrics(for: fontSize).font
        let attributed = NSMutableAttributedString(
            string: expanded,
            attributes: [.font: font, .foregroundColor: UDiffTheme.codeText]
        )
        let maxLen = (expanded as NSString).length
        for token in tokens {
            let start = expandedOffset(for: token.range.location, original: original, hasTabs: hasTabs)
            let end = expandedOffset(for: token.range.end, original: original, hasTabs: hasTabs)
            let s = max(0, min(start, maxLen))
            let e = max(s, min(end, maxLen))
            if e > s {
                attributed.addAttribute(
                    .foregroundColor,
                    value: UDiffTheme.syntaxColor(for: token.capture),
                    range: NSRange(location: s, length: e - s)
                )
            }
        }
        let line = CTLineCreateWithAttributedString(attributed)
        ScrollProfiler.shared.recordCTLine((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        return line
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let row, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let t0 = CFAbsoluteTimeGetCurrent()

        let h = bounds.height
        let cardLeft = kCardHorizontalInset
        let cardWidth = max(0, bounds.width - kCardHorizontalInset * 2)
        let halfW = floor(cardWidth / 2.0)
        let m = FontMetricsCache.metrics(for: fontSize)

        let currentApp = effectiveAppearance.name
        if cachedAppearanceName != currentApp {
            cachedOldCTLine = nil
            cachedNewCTLine = nil
            cachedAppearanceName = currentApp
        }

        // Uniform light/dark canvas background on outer margins
        ctx.setFillColor(UDiffTheme.canvasBg.cgColor)
        ctx.fill(bounds)

        // Card interior background
        let cardRect = CGRect(x: cardLeft, y: 0, width: cardWidth, height: h)
        ctx.setFillColor(NSColor.textBackgroundColor.cgColor)
        ctx.fill(cardRect)

        // Pane backgrounds
        let oldBg: NSColor? = {
            switch row.kind {
            case .deleted, .modified: return UDiffTheme.deletedLineBg
            case .added: return UDiffTheme.emptyPaneBg
            default: return nil
            }
        }()
        let newBg: NSColor? = {
            switch row.kind {
            case .added, .modified: return UDiffTheme.addedLineBg
            case .deleted: return UDiffTheme.emptyPaneBg
            default: return nil
            }
        }()

        if let oldBg {
            ctx.setFillColor(oldBg.cgColor)
            ctx.fill(CGRect(x: cardLeft, y: 0, width: halfW, height: h))
        }
        if let newBg {
            ctx.setFillColor(newBg.cgColor)
            ctx.fill(CGRect(x: cardLeft + halfW + 1, y: 0, width: cardWidth - halfW - 1, height: h))
        }

        // Gutter backgrounds
        let gutterBg = NSColor.controlBackgroundColor.withAlphaComponent(0.35).cgColor
        ctx.setFillColor(gutterBg)
        ctx.fill(CGRect(x: cardLeft, y: 0, width: gutterWidth, height: h))
        ctx.fill(CGRect(x: cardLeft + halfW + 1, y: 0, width: gutterWidth, height: h))

        // Center divider
        ctx.setFillColor(NSColor.separatorColor.withAlphaComponent(0.6).cgColor)
        ctx.fill(CGRect(x: cardLeft + halfW, y: 0, width: 1, height: h))

        // Draw LEFT (old) pane
        drawPane(
            ctx: ctx,
            originX: cardLeft,
            paneWidth: halfW,
            height: h,
            lineNumber: row.oldLineNumber,
            originalText: row.oldText,
            expandedText: oldExpanded,
            hasTabs: oldHasTabs,
            intraline: row.oldHighlights,
            intralineColor: UDiffTheme.deletedIntralineBg,
            hoverMatches: oldHoverMatches,
            ctLine: {
                if let cached = self.cachedOldCTLine { return cached }
                let built = self.buildCTLine(expanded: self.oldExpanded, original: row.oldText ?? "", hasTabs: self.oldHasTabs, tokens: self.oldTokens)
                self.cachedOldCTLine = built
                return built
            },
            metrics: m
        )

        // Draw RIGHT (new) pane
        drawPane(
            ctx: ctx,
            originX: cardLeft + halfW + 1,
            paneWidth: cardWidth - halfW - 1,
            height: h,
            lineNumber: row.newLineNumber,
            originalText: row.newText,
            expandedText: newExpanded,
            hasTabs: newHasTabs,
            intraline: row.newHighlights,
            intralineColor: UDiffTheme.addedIntralineBg,
            hoverMatches: newHoverMatches,
            ctLine: {
                if let cached = self.cachedNewCTLine { return cached }
                let built = self.buildCTLine(expanded: self.newExpanded, original: row.newText ?? "", hasTabs: self.newHasTabs, tokens: self.newTokens)
                self.cachedNewCTLine = built
                return built
            },
            metrics: m
        )

        // Left & right 1px card side borders
        ctx.setFillColor(UDiffTheme.cardBorder.cgColor)
        ctx.fill(CGRect(x: cardLeft, y: 0, width: 1, height: h))
        ctx.fill(CGRect(x: cardLeft + cardWidth - 1, y: 0, width: 1, height: h))

        ScrollProfiler.shared.recordDraw((CFAbsoluteTimeGetCurrent() - t0) * 1000)
    }

    private func drawPane(
        ctx: CGContext,
        originX: CGFloat,
        paneWidth: CGFloat,
        height: CGFloat,
        lineNumber: Int?,
        originalText: String?,
        expandedText: String,
        hasTabs: Bool,
        intraline: [CharacterRange],
        intralineColor: NSColor,
        hoverMatches: [CharacterRange],
        ctLine: () -> CTLine,
        metrics: FontMetricsCache.Metrics
    ) {
        // Line number + subtle '+' indicator in gutter
        if let ln = lineNumber {
            let numStr = String(ln) as NSString
            let numAttrs: [NSAttributedString.Key: Any] = [
                .font: metrics.gutterFont,
                .foregroundColor: NSColor.tertiaryLabelColor
            ]
            let numSize = numStr.size(withAttributes: numAttrs)
            let numX = originX + gutterWidth - 6 - numSize.width
            let numY = floor((height - numSize.height) / 2.0)
            numStr.draw(at: NSPoint(x: numX, y: numY), withAttributes: numAttrs)
        }

        guard let originalText, !expandedText.isEmpty else { return }

        let codeOriginX = originX + gutterWidth + textLeftPadding
        let codeClipRect = CGRect(x: originX + gutterWidth, y: 0, width: max(0, paneWidth - gutterWidth), height: height)

        ctx.saveGState()
        ctx.clip(to: codeClipRect)

        // Intra-line highlights
        if !intraline.isEmpty {
            ctx.setFillColor(intralineColor.cgColor)
            for range in intraline {
                let s = expandedOffset(for: range.location, original: originalText, hasTabs: hasTabs)
                let e = expandedOffset(for: range.end, original: originalText, hasTabs: hasTabs)
                let x = codeOriginX + CGFloat(s) * metrics.advance
                let rw = CGFloat(max(0, e - s)) * metrics.advance
                if rw > 0 {
                    let rect = CGRect(x: x, y: 1, width: rw, height: max(1, height - 2))
                    ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 2, cornerHeight: 2, transform: nil))
                    ctx.fillPath()
                }
            }
        }

        // Hovered word pills
        if !hoverMatches.isEmpty {
            ctx.setFillColor(UDiffTheme.hoveredWordBg.cgColor)
            ctx.setStrokeColor(UDiffTheme.hoveredWordBorder.cgColor)
            ctx.setLineWidth(0.75)
            for match in hoverMatches {
                let x = codeOriginX + CGFloat(match.location) * metrics.advance
                let rw = CGFloat(match.length) * metrics.advance
                let rect = CGRect(x: x - 1, y: 1, width: rw + 2, height: max(1, height - 2))
                ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 3, cornerHeight: 3, transform: nil))
                ctx.drawPath(using: .fillStroke)
            }
        }

        // CoreText line
        let line = ctLine()
        ctx.textMatrix = CGAffineTransform(scaleX: 1.0, y: -1.0)
        ctx.textPosition = CGPoint(x: codeOriginX, y: metrics.baselineOffset)
        CTLineDraw(line, ctx)

        ctx.restoreGState()
    }
}

// MARK: - SwiftUI File Header & Collapsed Divider Views (Recycled inside NSTableView)

private struct FileHeaderRowView: View {
    let file: FileDiff
    let onExpandAll: () -> Void
    let onCollapseAll: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            StatusBadge(status: file.status)

            Text(file.displayPath)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)

            Text(file.language.displayName)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.secondary.opacity(0.12), in: Capsule())

            Spacer()

            HStack(spacing: 6) {
                Text("+\(file.addedCount)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.green)
                Text("-\(file.deletedCount)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.red)
            }

            if file.hasFullSource {
                Divider().frame(height: 13)
                Button("Expand All", action: onExpandAll)
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))

                Button("Collapse", action: onCollapseAll)
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(
            UnevenRoundedRectangle(
                topLeadingRadius: kCardCornerRadius,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: 0,
                topTrailingRadius: kCardCornerRadius,
                style: .continuous
            )
        )
        .overlay(
            UnevenRoundedRectangle(
                topLeadingRadius: kCardCornerRadius,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: 0,
                topTrailingRadius: kCardCornerRadius,
                style: .continuous
            )
            .stroke(Color(nsColor: UDiffTheme.cardBorder), lineWidth: 1)
        )
        .padding(.horizontal, kCardHorizontalInset)
        .background(Color(nsColor: UDiffTheme.canvasBg))
    }
}

private struct CollapsedDividerRowView: View {
    let divider: CollapsedDivider
    let onExpandDown10: () -> Void
    let onExpandDownBlock: () -> Void
    let onExpandAll: () -> Void
    let onExpandUp10: () -> Void
    let onExpandUpBlock: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if divider.isUnloaded {
                Spacer()
                Label(
                    "\(divider.hiddenLineCount) unchanged line\(divider.hiddenLineCount == 1 ? "" : "s") omitted in patch",
                    systemImage: "ellipsis"
                )
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                Spacer()
            } else {
                HStack(spacing: 5) {
                    if divider.canExpandDown {
                        TableDividerButton(icon: "chevron.down", label: "+10", help: "Expand 10 lines downward", action: onExpandDown10)
                        if divider.supportsBlockExpansion {
                            TableDividerButton(icon: "curlybraces", label: "+block", help: "Expand next code block downward", action: onExpandDownBlock)
                        }
                    }
                }
                .frame(minWidth: 136, alignment: .leading)

                Spacer()

                HStack(spacing: 8) {
                    Text("\(divider.hiddenLineCount) hidden line\(divider.hiddenLineCount == 1 ? "" : "s")")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)

                    TableDividerButton(icon: "arrow.up.and.down", label: "+all", help: "Expand entire unchanged section", action: onExpandAll)
                }

                Spacer()

                HStack(spacing: 5) {
                    if divider.canExpandUp {
                        if divider.supportsBlockExpansion {
                            TableDividerButton(icon: "curlybraces", label: "+block", help: "Expand enclosing code block upward", action: onExpandUpBlock)
                        }
                        TableDividerButton(icon: "chevron.up", label: "+10", help: "Expand 10 lines upward", action: onExpandUp10)
                    }
                }
                .frame(minWidth: 136, alignment: .trailing)
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            ZStack {
                Color(nsColor: .textBackgroundColor)
                LinearGradient(
                    colors: [
                        Color.accentColor.opacity(0.055),
                        Color.accentColor.opacity(0.03),
                        Color.accentColor.opacity(0.055)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            }
        )
        .overlay(alignment: .top) {
            Rectangle().fill(Color.accentColor.opacity(0.14)).frame(height: 1)
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.accentColor.opacity(0.14)).frame(height: 1)
        }
        .overlay(alignment: .leading) {
            Rectangle().fill(Color(nsColor: UDiffTheme.cardBorder)).frame(width: 1)
        }
        .overlay(alignment: .trailing) {
            Rectangle().fill(Color(nsColor: UDiffTheme.cardBorder)).frame(width: 1)
        }
        .padding(.horizontal, kCardHorizontalInset)
        .background(Color(nsColor: UDiffTheme.canvasBg))
    }
}

private struct TableDividerButton: View {
    let icon: String
    let label: String
    let help: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 8.5, weight: .semibold))
                Text(label)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .foregroundStyle(isHovered ? Color.white : Color.accentColor)
            .background(
                isHovered ? Color.accentColor : Color.accentColor.opacity(0.10),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .stroke(Color.accentColor.opacity(isHovered ? 0.0 : 0.22), lineWidth: 0.75)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
        .help(help)
    }
}

// MARK: - Inline Comment SwiftUI Subviews (mounted only on commented lines)

private struct InlineCommentCardView: View {
    let comment: ReviewComment
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "text.bubble.fill")
                .font(.system(size: 12))
                .foregroundStyle(Color.accentColor)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text("\(comment.side == .old ? "Old" : "New") line \(comment.lineNumber)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(action: onEdit) {
                        Image(systemName: "pencil")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("Edit comment")

                    Button(role: .destructive, action: onDelete) {
                        Image(systemName: "trash")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.borderless)
                    .help("Delete comment")
                }

                Text(comment.body)
                    .font(.system(size: 12))
                    .textSelection(.enabled)
            }
        }
        .padding(10)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.accentColor.opacity(0.35), lineWidth: 1)
        )
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
    }
}

private struct InlineCommentFormView: View {
    let headerText: String
    let saveButtonTitle: String
    @Binding var text: String
    let onCancel: () -> Void
    let onSave: () -> Void

    @FocusState private var isEditorFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(headerText)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("⌘↩ to save")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }

            TextEditor(text: $text)
                .focused($isEditorFocused)
                .font(.system(size: 12))
                .frame(minHeight: 54, maxHeight: 80)
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                )

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.escape, modifiers: [])
                Button(saveButtonTitle, action: onSave)
                    .buttonStyle(.borderedProminent)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(10)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.accentColor.opacity(0.5), lineWidth: 1)
        )
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
        .onAppear {
            isEditorFocused = true
        }
    }
}

private struct InlineCommentComposerView: View {
    let target: CommentTarget
    @Bindable var session: DiffSession

    var body: some View {
        InlineCommentFormView(
            headerText: "Add review comment on \(target.side == .old ? "old" : "new") line \(target.lineNumber)",
            saveButtonTitle: "Add Comment",
            text: $session.commentDraftText,
            onCancel: { session.cancelDraftComment() },
            onSave: { session.saveDraftComment() }
        )
    }
}

private struct InlineCommentEditorView: View {
    let comment: ReviewComment
    @Bindable var session: DiffSession

    var body: some View {
        InlineCommentFormView(
            headerText: "Edit review comment on \(comment.side == .old ? "old" : "new") line \(comment.lineNumber)",
            saveButtonTitle: "Save",
            text: $session.editingCommentDraftText,
            onCancel: { session.cancelEditingComment() },
            onSave: { session.saveEditedComment() }
        )
    }
}
