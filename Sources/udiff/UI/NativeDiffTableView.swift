import AppKit
import CoreText
import SwiftUI
import UDiffCore

// MARK: - Flattened Table Row Model

enum FlatDiffRow {
    case fileHeader(FileDiff)
    case imageDiff(FileDiff)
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
private let kFileHeaderHeight: CGFloat = 36.0
private let kStickyShadowHeight: CGFloat = 8.0
private let kCommentFormRowHeight: CGFloat = 176.0
private let kCodeGutterWidth: CGFloat = 48.0
private let kCodeTextLeftPadding: CGFloat = 4.0
private let kCodeTextRightPadding: CGFloat = 20.0

private func codeRowHeight(for fontSize: CGFloat) -> CGFloat {
    ceil(fontSize * 1.55)
}

// MARK: - Custom Scroll View & Container for Synchronized Dual-Pane Horizontal Scrolling

private final class OverlayAwareScroller: NSScroller {
    weak var targetScrollView: NSScrollView?
    var onPointerEntered: (() -> Void)?
    var onPointerExited: (() -> Void)?
    private var trackingArea: NSTrackingArea?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue >= 0.05 else { return nil }
        return super.hitTest(point)
    }

    override func scrollWheel(with event: NSEvent) {
        if let targetScrollView {
            targetScrollView.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onPointerEntered?()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onPointerExited?()
    }
}

private final class DiffScrollView: NSScrollView {
    private enum ScrollAxisLock {
        case unlocked
        case horizontal
        case vertical
    }

    /// Called with AppKit's `scrollingDeltaX` (or Shift+wheel `scrollingDeltaY`) and `hasPreciseScrollingDeltas`.
    /// Returns `true` if horizontal scrolling is active (content wider than pane viewport).
    var onHorizontalScroll: ((_ deltaX: CGFloat, _ isPrecise: Bool) -> Bool)?

    private var axisLock: ScrollAxisLock = .unlocked

    override func scrollWheel(with event: NSEvent) {
        let isPrecise = event.hasPreciseScrollingDeltas
        let rawDeltaX = event.scrollingDeltaX
        let rawDeltaY = event.scrollingDeltaY
        let phase = event.phase
        let momentum = event.momentumPhase

        if isPrecise && (phase != [] || momentum != []) {
            if phase == .began || phase == .mayBegin {
                axisLock = .unlocked
            }

            if axisLock == .unlocked && (rawDeltaX != 0 || rawDeltaY != 0) {
                axisLock = abs(rawDeltaX) > abs(rawDeltaY) ? .horizontal : .vertical
            }

            defer {
                if phase == .cancelled || momentum == .ended || momentum == .cancelled {
                    axisLock = .unlocked
                }
            }

            if axisLock == .horizontal {
                if rawDeltaX != 0 {
                    let handled = onHorizontalScroll?(rawDeltaX, true) ?? false
                    if !handled {
                        super.scrollWheel(with: event)
                    }
                } else if rawDeltaY == 0 && (phase == .ended || phase == .cancelled || momentum == .ended || momentum == .cancelled) {
                    // Keep NSScrollView's gesture phase balanced if .mayBegin/.began was forwarded earlier
                    super.scrollWheel(with: event)
                }
                return
            }

            super.scrollWheel(with: event)
            return
        }

        // Phase-less precise events (e.g. smooth-scrolling mouse drivers) or non-precise mouse wheel
        axisLock = .unlocked

        // Handle Shift + vertical mouse wheel when macOS hasn't already translated it to deltaX
        if !isPrecise && rawDeltaX == 0 && rawDeltaY != 0 && event.modifierFlags.contains(.shift) {
            if onHorizontalScroll?(rawDeltaY, false) == true {
                return
            }
        }

        if rawDeltaX != 0 && (!isPrecise || abs(rawDeltaX) > abs(rawDeltaY)) {
            let handled = onHorizontalScroll?(rawDeltaX, isPrecise) ?? false
            if handled && (isPrecise || rawDeltaY == 0) {
                return
            }
        }

        super.scrollWheel(with: event)
    }
}

private final class StickyHeaderShadowView: NSView {
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, bounds.height > 0, bounds.width > 0 else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.clip(to: bounds)
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let topAlpha: CGFloat = isDark ? 0.30 : 0.11
        let colors = [
            NSColor.black.withAlphaComponent(topAlpha).cgColor,
            NSColor.black.withAlphaComponent(0.0).cgColor
        ] as CFArray
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors,
            locations: [0.0, 1.0]
        ) else { return }
        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: 0, y: 0),
            end: CGPoint(x: 0, y: bounds.height),
            options: []
        )
    }
}

private final class StickyFileHeaderOverlayView: NSView {
    override var isFlipped: Bool { true }

    weak var targetScrollView: NSScrollView?
    private var headerHostingView: NSHostingView<FileHeaderRowView>?
    private let shadowView = StickyHeaderShadowView()
    private var currentHeaderHeight: CGFloat = kFileHeaderHeight
    private var currentYOffset: CGFloat = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        isHidden = true
        shadowView.clipsToBounds = true
        shadowView.isHidden = true
        addSubview(shadowView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, let headerHostingView, !headerHostingView.isHidden else { return nil }
        let localPoint = convert(point, from: superview)
        guard bounds.contains(localPoint), headerHostingView.frame.contains(localPoint) else { return nil }
        return super.hitTest(point)
    }

    override func scrollWheel(with event: NSEvent) {
        if let targetScrollView {
            targetScrollView.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }

    override func layout() {
        super.layout()
        layoutSubviewsForCurrentState()
    }

    func apply(state: StickyFileHeaderState?, makeRootView: (() -> FileHeaderRowView)?) {
        guard let state else {
            isHidden = true
            shadowView.isHidden = true
            return
        }

        if let makeRootView {
            let rootView = makeRootView()
            if let existing = headerHostingView {
                existing.rootView = rootView
            } else {
                let host = NSHostingView(rootView: rootView)
                addSubview(host, positioned: .above, relativeTo: shadowView)
                headerHostingView = host
            }
        }

        currentHeaderHeight = state.headerHeight
        currentYOffset = state.yOffset
        isHidden = false
        shadowView.alphaValue = state.shadowProgress
        shadowView.isHidden = state.shadowProgress <= 0.001
        layoutSubviewsForCurrentState()
    }

    private func layoutSubviewsForCurrentState() {
        let width = bounds.width
        headerHostingView?.frame = NSRect(
            x: 0,
            y: currentYOffset,
            width: width,
            height: currentHeaderHeight
        )
        shadowView.frame = NSRect(
            x: kCardHorizontalInset,
            y: currentYOffset + currentHeaderHeight,
            width: max(0, width - kCardHorizontalInset * 2),
            height: kStickyShadowHeight
        )
    }
}

final class DiffScrollContainerView: NSView {
    fileprivate let scrollView: DiffScrollView
    fileprivate let horizontalScroller: OverlayAwareScroller
    fileprivate let stickyHeaderOverlay: StickyFileHeaderOverlayView

    private var isPointerOverScroller = false
    private var lastVerticalScrollerHidden: Bool?
    private var fadeOutTask: Task<Void, Never>?
    nonisolated(unsafe) private var scrollerStyleObserver: NSObjectProtocol?

    override init(frame frameRect: NSRect) {
        self.scrollView = DiffScrollView()
        // Initialize with width > height so AppKit configures NSScroller as horizontal
        self.horizontalScroller = OverlayAwareScroller(frame: NSRect(x: 0, y: 0, width: 200, height: 15))
        self.stickyHeaderOverlay = StickyFileHeaderOverlayView()
        super.init(frame: frameRect)

        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.horizontalScrollElasticity = .none
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = UDiffTheme.canvasBg

        horizontalScroller.targetScrollView = scrollView
        horizontalScroller.controlSize = .regular
        horizontalScroller.scrollerStyle = NSScroller.preferredScrollerStyle
        horizontalScroller.isEnabled = true
        horizontalScroller.isHidden = true
        horizontalScroller.alphaValue = NSScroller.preferredScrollerStyle == .legacy ? 1.0 : 0.0
        horizontalScroller.onPointerEntered = { [weak self] in
            self?.isPointerOverScroller = true
            self?.revealOverlayScroller(scheduleFade: false)
        }
        horizontalScroller.onPointerExited = { [weak self] in
            self?.isPointerOverScroller = false
            self?.scheduleOverlayScrollerFade(delay: 0.8)
        }

        stickyHeaderOverlay.targetScrollView = scrollView

        addSubview(scrollView)
        addSubview(stickyHeaderOverlay)
        addSubview(horizontalScroller)

        scrollerStyleObserver = NotificationCenter.default.addObserver(
            forName: NSScroller.preferredScrollerStyleDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let style = NSScroller.preferredScrollerStyle
                self.horizontalScroller.scrollerStyle = style
                if style == .legacy {
                    self.fadeOutTask?.cancel()
                    self.horizontalScroller.alphaValue = 1.0
                } else if !self.horizontalScroller.isHidden {
                    self.scheduleOverlayScrollerFade(delay: 1.2)
                }
                self.needsLayout = true
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        fadeOutTask?.cancel()
        if let scrollerStyleObserver {
            NotificationCenter.default.removeObserver(scrollerStyleObserver)
        }
    }

    override func layout() {
        super.layout()

        let style = NSScroller.preferredScrollerStyle
        horizontalScroller.scrollerStyle = style
        let scrollerHeight = NSScroller.scrollerWidth(for: .regular, scrollerStyle: style)
        let showScroller = !horizontalScroller.isHidden

        if showScroller && style == .legacy {
            horizontalScroller.frame = NSRect(x: 0, y: 0, width: bounds.width, height: scrollerHeight)
            scrollView.frame = NSRect(
                x: 0,
                y: scrollerHeight,
                width: bounds.width,
                height: max(0, bounds.height - scrollerHeight)
            )
        } else {
            scrollView.frame = bounds
            let rightInset: CGFloat = (scrollView.verticalScroller?.isHidden == false) ? scrollerHeight : 0
            horizontalScroller.frame = NSRect(
                x: 0,
                y: 0,
                width: max(0, bounds.width - rightInset),
                height: scrollerHeight
            )
        }
        updateStickyHeaderOverlayFrame()
    }

    func updateStickyHeaderOverlayFrame() {
        let contentFrameInContainer = convert(scrollView.contentView.frame, from: scrollView)
        let topInset = scrollView.contentInsets.top
        let availableHeight = max(0, contentFrameInContainer.height - topInset)
        let overlayHeight = min(kFileHeaderHeight + kStickyShadowHeight, availableHeight)
        let topY = contentFrameInContainer.maxY - topInset

        // Match the horizontal span of column 0's cells (including NSTableView's
        // `.inset` style margins on macOS) so the sticky header aligns identically
        // with inline file headers and file cards.
        var overlayMinX = contentFrameInContainer.minX
        var overlayWidth = contentFrameInContainer.width
        if let tableView = scrollView.documentView as? NSTableView,
           tableView.numberOfColumns > 0,
           tableView.numberOfRows > 0 {
            let cellRect = tableView.frameOfCell(atColumn: 0, row: 0)
            if cellRect.width > 0 {
                let cellFrameInContainer = convert(cellRect, from: tableView)
                let clampedMinX = max(contentFrameInContainer.minX, cellFrameInContainer.minX)
                let clampedMaxX = min(contentFrameInContainer.maxX, cellFrameInContainer.maxX)
                let clampedWidth = max(0, clampedMaxX - clampedMinX)
                if clampedWidth > 0 {
                    overlayMinX = clampedMinX
                    overlayWidth = clampedWidth
                }
            }
        }

        let targetFrame = NSRect(
            x: overlayMinX,
            y: topY - overlayHeight,
            width: overlayWidth,
            height: overlayHeight
        )
        if stickyHeaderOverlay.frame != targetFrame {
            stickyHeaderOverlay.frame = targetFrame
        }
    }

    func updateHorizontalScroller(
        offset: CGFloat,
        maxOffset: CGFloat,
        viewportWidth: CGFloat,
        contentWidth: CGFloat,
        revealOverlay: Bool = false
    ) {
        let shouldHide = maxOffset <= 0.5
        let visibilityChanged = horizontalScroller.isHidden != shouldHide
        horizontalScroller.isHidden = shouldHide

        if shouldHide {
            fadeOutTask?.cancel()
            horizontalScroller.alphaValue = 0.0
        } else {
            horizontalScroller.knobProportion = HorizontalScrollMetrics.knobProportion(
                viewportWidth: viewportWidth,
                contentWidth: contentWidth
            )
            horizontalScroller.doubleValue = HorizontalScrollMetrics.scrollerValue(
                offset: offset,
                maxOffset: maxOffset
            )
            if NSScroller.preferredScrollerStyle == .legacy {
                fadeOutTask?.cancel()
                horizontalScroller.alphaValue = 1.0
            } else if revealOverlay || visibilityChanged {
                revealOverlayScroller(scheduleFade: !isPointerOverScroller)
            }
        }

        let verticalHidden = scrollView.verticalScroller?.isHidden ?? true
        let verticalVisibilityChanged = lastVerticalScrollerHidden != verticalHidden
        lastVerticalScrollerHidden = verticalHidden

        if visibilityChanged || verticalVisibilityChanged {
            needsLayout = true
        }
    }

    private func revealOverlayScroller(scheduleFade: Bool) {
        guard !horizontalScroller.isHidden, NSScroller.preferredScrollerStyle == .overlay else { return }
        fadeOutTask?.cancel()
        if horizontalScroller.alphaValue < 1.0 {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                horizontalScroller.animator().alphaValue = 1.0
            }
        }
        if scheduleFade {
            scheduleOverlayScrollerFade(delay: 1.2)
        }
    }

    private func scheduleOverlayScrollerFade(delay: TimeInterval) {
        guard NSScroller.preferredScrollerStyle == .overlay else { return }
        fadeOutTask?.cancel()
        fadeOutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.fadeOutOverlayScroller()
        }
    }

    private func fadeOutOverlayScroller() {
        guard !isPointerOverScroller, NSScroller.preferredScrollerStyle == .overlay else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.25
            horizontalScroller.animator().alphaValue = 0.0
        }
    }
}

// MARK: - SwiftUI Bridge for Native AppKit NSTableView

struct NativeDiffTableView: NSViewRepresentable {
    let session: DiffSession
    let contextLines: Int
    let fontSize: CGFloat
    let documentRevision: Int
    let highlightRevision: Int
    let expansionRevision: Int
    let commentRevision: Int
    let imageModeRevision: Int
    let imageCompareRevision: Int
    let findController: DiffFindController
    let isFindPresented: Bool
    let findQuery: String
    let findCaseSensitive: Bool
    @Binding var scrollToFileID: String?

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session, findController: findController, scrollToFileID: $scrollToFileID)
    }

    func makeNSView(context: Context) -> DiffScrollContainerView {
        let containerView = DiffScrollContainerView()
        let scrollView = containerView.scrollView

        let tableView = DiffNSTableView()
        tableView.headerView = nil
        tableView.rowSizeStyle = .custom
        tableView.rowHeight = codeRowHeight(for: fontSize)
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.selectionHighlightStyle = .none
        tableView.backgroundColor = UDiffTheme.canvasBg
        tableView.usesAutomaticRowHeights = false
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.selectionDelegate = context.coordinator

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("diffColumn"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)

        tableView.delegate = context.coordinator
        tableView.dataSource = context.coordinator

        scrollView.documentView = tableView
        context.coordinator.attach(containerView: containerView, scrollView: scrollView, tableView: tableView)
        context.coordinator.sync(
            session: session,
            contextLines: contextLines,
            fontSize: fontSize,
            documentRevision: documentRevision,
            highlightRevision: highlightRevision,
            expansionRevision: expansionRevision,
            commentRevision: commentRevision,
            imageModeRevision: imageModeRevision,
            imageCompareRevision: imageCompareRevision,
            findController: findController,
            isFindPresented: isFindPresented,
            findQuery: findQuery,
            findCaseSensitive: findCaseSensitive
        )
        return containerView
    }

    func updateNSView(_ containerView: DiffScrollContainerView, context: Context) {
        context.coordinator.scrollToFileIDBinding = $scrollToFileID
        let didChangeDoc = context.coordinator.sync(
            session: session,
            contextLines: contextLines,
            fontSize: fontSize,
            documentRevision: documentRevision,
            highlightRevision: highlightRevision,
            expansionRevision: expansionRevision,
            commentRevision: commentRevision,
            imageModeRevision: imageModeRevision,
            imageCompareRevision: imageCompareRevision,
            findController: findController,
            isFindPresented: isFindPresented,
            findQuery: findQuery,
            findCaseSensitive: findCaseSensitive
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
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, DiffTableSelectionDelegate {
        private enum DragMode {
            case character
            case word(anchorRow: Int, anchorRange: CharacterRange)
            case line(anchorRow: Int)
        }

        private var session: DiffSession
        private var findController: DiffFindController
        var scrollToFileIDBinding: Binding<String?>

        private weak var containerView: DiffScrollContainerView?
        private weak var scrollView: DiffScrollView?
        private weak var tableView: DiffNSTableView?

        private var flatRows: [FlatDiffRow] = []
        private var commentCardRowIndices = IndexSet()
        private var imageDiffRowIndices = IndexSet()
        private var lastMeasuredImageCardWidth: Int = 0
        private var commentHeightsPending = false
        private var imageHeightsPending = false
        private struct CachedCommentHeight {
            let body: String
            let paneWidthBucket: Int
            let height: CGFloat
        }
        private var commentHeightCache: [UUID: CachedCommentHeight] = [:]
        private var lastMeasuredCommentPaneWidth: Int = 0
        private var fileStartRowIndex: [String: Int] = [:]
        private var fileCodeRowRange: [String: ClosedRange<Int>] = [:]
        private var fileYRange: [(fileID: String, minY: CGFloat, maxY: CGFloat)] = []
        private var fileRowSpans: [(file: FileDiff, headerRow: Int, footerRow: Int)] = []
        private var fileByID: [String: FileDiff] = [:]
        private var currentStickyState: StickyFileHeaderState?
        private var currentStickyFileID: String?
        private var fontSize: CGFloat = 11.0
        private var contextLines: Int = 6

        private var horizontalScrollOffset: CGFloat = 0
        private var maxExpandedUTF16Length: Int = 0
        private var nonASCIICandidateLines: [String] = []
        private var maxCodeContentWidth: CGFloat = 0
        private var codeViewportWidth: CGFloat = 0
        private var maxHorizontalScrollOffset: CGFloat = 0

        private var lastDocID: String = ""
        private var lastContextLines: Int = -1
        private var lastFontSize: CGFloat = -1
        private var lastHighlightRevision: Int = -1
        private var lastExpansionRevision: Int = -1
        private var lastCommentRevision: Int = -1
        private var lastImageModeRevision: Int = -1
        private var lastImageCompareRevision: Int = -1
        private var lastFindPresented: Bool = false
        private var lastFindQuery: String = ""
        private var lastFindCaseSensitive: Bool = false

        private var selection: DiffTextSelection?
        private var isDraggingSelection = false
        private var dragMode: DragMode = .character
        private var lastDragWindowPoint: NSPoint = .zero
        nonisolated(unsafe) private var autoscrollTimer: Timer?

        private var findResult: DiffFindResult = .empty
        private var activeFindMatchIndex: Int? = nil
        private var findGeneration: Int = 0
        private var isFindPending: Bool = false
        nonisolated(unsafe) private var findDebounceWorkItem: DispatchWorkItem?

        private var isProgrammaticScroll = false
        private var scrollAnimationGeneration: Int = 0
        private var lastFocusCheckTime: CFAbsoluteTime = 0
        nonisolated(unsafe) private var scrollObserver: NSObjectProtocol?
        nonisolated(unsafe) private var frameObserver: NSObjectProtocol?
        nonisolated(unsafe) private var windowKeyObserver: NSObjectProtocol?
        nonisolated(unsafe) private var windowResignObserver: NSObjectProtocol?

        init(session: DiffSession, findController: DiffFindController, scrollToFileID: Binding<String?>) {
            self.session = session
            self.findController = findController
            self.scrollToFileIDBinding = scrollToFileID
            super.init()
            wireFindController(findController)
        }

        deinit {
            autoscrollTimer?.invalidate()
            findDebounceWorkItem?.cancel()
            if let scrollObserver {
                NotificationCenter.default.removeObserver(scrollObserver)
            }
            if let frameObserver {
                NotificationCenter.default.removeObserver(frameObserver)
            }
            if let windowKeyObserver {
                NotificationCenter.default.removeObserver(windowKeyObserver)
            }
            if let windowResignObserver {
                NotificationCenter.default.removeObserver(windowResignObserver)
            }
        }

        private func wireFindController(_ controller: DiffFindController) {
            controller.onNext = { [weak self] in
                self?.stepFind(forward: true)
            }
            controller.onPrevious = { [weak self] in
                self?.stepFind(forward: false)
            }
            controller.onClose = { [weak self] in
                self?.clearFindHighlights()
                if let tv = self?.tableView {
                    tv.window?.makeFirstResponder(tv)
                }
            }
            controller.selectedSingleLineTextProvider = { [weak self] in
                self?.selectedSingleLineText()
            }
        }

        fileprivate func attach(containerView: DiffScrollContainerView, scrollView: DiffScrollView, tableView: DiffNSTableView) {
            self.containerView = containerView
            self.scrollView = scrollView
            self.tableView = tableView

            scrollView.onHorizontalScroll = { [weak self] deltaX, isPrecise in
                guard let self else { return false }
                return self.handleHorizontalScrollWheel(deltaX: deltaX, isPrecise: isPrecise)
            }

            containerView.horizontalScroller.target = self
            containerView.horizontalScroller.action = #selector(handleHorizontalScrollerAction(_:))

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
            scrollView.contentView.postsFrameChangedNotifications = true
            frameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateHorizontalMetrics()
                    self?.updateStickyHeader(forceContentRefresh: false)
                }
            }
            windowKeyObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshVisibleSelectionState()
                }
            }
            windowResignObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshVisibleSelectionState()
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
            commentRevision: Int,
            imageModeRevision: Int,
            imageCompareRevision: Int,
            findController: DiffFindController,
            isFindPresented: Bool,
            findQuery: String,
            findCaseSensitive: Bool
        ) -> Bool {
            if self.findController !== findController {
                self.findController = findController
                wireFindController(findController)
            }

            let docKey = "\(session.id)|\(documentRevision)"
            let docChanged = docKey != lastDocID
            let structureChanged = docChanged
                || contextLines != lastContextLines
                || expansionRevision != lastExpansionRevision
                || commentRevision != lastCommentRevision
            let fontChanged = fontSize != lastFontSize
            let highlightsChanged = highlightRevision != lastHighlightRevision
            let imageModeChanged = imageModeRevision != lastImageModeRevision
            let imageCompareChanged = imageCompareRevision != lastImageCompareRevision
            let findChanged = isFindPresented != lastFindPresented
                || findQuery != lastFindQuery
                || findCaseSensitive != lastFindCaseSensitive

            self.session = session
            self.contextLines = contextLines
            self.fontSize = fontSize

            guard structureChanged || fontChanged || highlightsChanged || imageModeChanged || imageCompareChanged || findChanged else { return false }

            lastDocID = docKey
            lastContextLines = contextLines
            lastFontSize = fontSize
            lastHighlightRevision = highlightRevision
            lastExpansionRevision = expansionRevision
            lastCommentRevision = commentRevision
            lastImageModeRevision = imageModeRevision
            lastImageCompareRevision = imageCompareRevision
            lastFindPresented = isFindPresented
            lastFindQuery = findQuery
            lastFindCaseSensitive = findCaseSensitive

            if structureChanged || fontChanged {
                if fontChanged {
                    tableView?.rowHeight = codeRowHeight(for: fontSize)
                }
                if structureChanged {
                    stopAutoscroll()
                    isDraggingSelection = false
                    selection = nil
                    findResult = .empty
                    activeFindMatchIndex = nil
                }
                if docChanged {
                    scrollAnimationGeneration += 1
                    isProgrammaticScroll = true
                    defer { isProgrammaticScroll = false }

                    horizontalScrollOffset = 0
                    // Cancel any in-flight scroll animation and scroll to top before reloadData
                    // so NSTableView populates rows starting at 0, then lay out and pin to top again.
                    scrollToTop()
                    rebuildFlatRows()
                    recomputeMaxCodeContentWidth()
                    if isFindPresented {
                        recomputeFind(scrollToMatch: false, deferControllerUpdate: true)
                    } else {
                        clearFindHighlights(deferControllerUpdate: true)
                    }
                    reloadTableAndLayout()
                    updateHorizontalMetrics()
                    scrollToTop()
                    updateStickyHeader(forceContentRefresh: true)
                } else {
                    rebuildFlatRows()
                    recomputeMaxCodeContentWidth()
                    if isFindPresented {
                        recomputeFind(scrollToMatch: false, deferControllerUpdate: true)
                    } else {
                        clearFindHighlights(deferControllerUpdate: true)
                    }
                    reloadTableAndLayout()
                    updateHorizontalMetrics()
                    if let scrollView {
                        let clipView = scrollView.contentView
                        let clampedOrigin = clipView.constrainBoundsRect(clipView.bounds).origin
                        if clampedOrigin != clipView.bounds.origin {
                            clipView.scroll(to: clampedOrigin)
                            scrollView.reflectScrolledClipView(clipView)
                        }
                    }
                    updateStickyHeader(forceContentRefresh: true)
                }
            } else {
                if highlightsChanged {
                    // Only repaint built code rows in-place — zero reloadData, zero scroll jump!
                    refreshVisibleCodeCells()
                }
                if imageModeChanged {
                    refreshImageDiffRows(recomputeHeights: true)
                } else if imageCompareChanged {
                    refreshImageDiffRows(recomputeHeights: false)
                }
                if findChanged {
                    if isFindPresented {
                        recomputeFind(scrollToMatch: true, deferControllerUpdate: true)
                    } else {
                        clearFindHighlights(deferControllerUpdate: true)
                    }
                }
            }
            return docChanged
        }

        // MARK: - Synchronized Dual-Pane Horizontal Scrolling

        private func recomputeMaxCodeContentWidth() {
            let metrics = FontMetricsCache.metrics(for: fontSize)
            var maxTextWidth = CGFloat(maxExpandedUTF16Length) * metrics.advance
            for candidate in nonASCIICandidateLines {
                let expanded = candidate.contains("\t")
                    ? candidate.replacingOccurrences(of: "\t", with: "    ")
                    : candidate
                let measured = (expanded as NSString).size(withAttributes: [.font: metrics.font]).width
                if measured > maxTextWidth {
                    maxTextWidth = measured
                }
            }
            maxCodeContentWidth = maxTextWidth > 0
                ? (kCodeTextLeftPadding + maxTextWidth + kCodeTextRightPadding)
                : 0
        }

        private func updateHorizontalMetrics() {
            let containerWidth = scrollView?.contentView.bounds.width ?? 0
            codeViewportWidth = HorizontalScrollMetrics.codeViewportWidth(
                containerWidth: containerWidth,
                cardHorizontalInset: kCardHorizontalInset,
                gutterWidth: kCodeGutterWidth
            )
            maxHorizontalScrollOffset = HorizontalScrollMetrics.maxOffset(
                contentWidth: maxCodeContentWidth,
                viewportWidth: codeViewportWidth
            )
            let clamped = HorizontalScrollMetrics.clampedOffset(
                horizontalScrollOffset,
                maxOffset: maxHorizontalScrollOffset
            )
            if abs(clamped - horizontalScrollOffset) > 0.01 || (clamped == 0 && horizontalScrollOffset != 0) {
                horizontalScrollOffset = clamped
                applyHorizontalScrollOffsetToVisibleCells()
            }
            containerView?.updateHorizontalScroller(
                offset: horizontalScrollOffset,
                maxOffset: maxHorizontalScrollOffset,
                viewportWidth: codeViewportWidth,
                contentWidth: maxCodeContentWidth
            )
        }

        private func setHorizontalScrollOffset(_ newOffset: CGFloat, revealOverlay: Bool = true) {
            let clamped = HorizontalScrollMetrics.clampedOffset(
                newOffset,
                maxOffset: maxHorizontalScrollOffset
            )
            guard abs(clamped - horizontalScrollOffset) > 0.01 || (clamped == 0 && horizontalScrollOffset != 0) else {
                if revealOverlay {
                    containerView?.updateHorizontalScroller(
                        offset: horizontalScrollOffset,
                        maxOffset: maxHorizontalScrollOffset,
                        viewportWidth: codeViewportWidth,
                        contentWidth: maxCodeContentWidth,
                        revealOverlay: true
                    )
                }
                return
            }
            horizontalScrollOffset = clamped
            applyHorizontalScrollOffsetToVisibleCells()
            HoverWordBroadcaster.shared.refreshHoveredWord(in: tableView?.window)
            containerView?.updateHorizontalScroller(
                offset: horizontalScrollOffset,
                maxOffset: maxHorizontalScrollOffset,
                viewportWidth: codeViewportWidth,
                contentWidth: maxCodeContentWidth,
                revealOverlay: revealOverlay
            )
        }

        private func applyHorizontalScrollOffsetToVisibleCells() {
            guard let tableView else { return }
            let offset = horizontalScrollOffset
            tableView.enumerateAvailableRowViews { rowView, _ in
                if rowView.numberOfColumns > 0,
                   let cell = rowView.view(atColumn: 0) as? CodeRowCellView {
                    cell.setHorizontalScrollOffset(offset)
                }
            }
        }

        private func handleHorizontalScrollWheel(deltaX: CGFloat, isPrecise: Bool) -> Bool {
            guard maxHorizontalScrollOffset > 0.5 else { return false }
            let stepWidth = FontMetricsCache.metrics(for: fontSize).advance * 3.0
            let nextOffset = HorizontalScrollMetrics.updatedOffset(
                current: horizontalScrollOffset,
                deltaX: deltaX,
                isPrecise: isPrecise,
                stepWidth: stepWidth,
                maxOffset: maxHorizontalScrollOffset
            )
            setHorizontalScrollOffset(nextOffset)
            return true
        }

        @objc private func handleHorizontalScrollerAction(_ sender: NSScroller) {
            guard maxHorizontalScrollOffset > 0.5 else { return }
            let pageStep = max(codeViewportWidth * 0.85, 40.0)
            let lineStep = max(FontMetricsCache.metrics(for: fontSize).advance * 4.0, 28.0)

            switch sender.hitPart {
            case .knob, .knobSlot:
                let nextOffset = HorizontalScrollMetrics.offset(
                    forScrollerValue: sender.doubleValue,
                    maxOffset: maxHorizontalScrollOffset
                )
                setHorizontalScrollOffset(nextOffset)
            case .decrementPage:
                setHorizontalScrollOffset(horizontalScrollOffset - pageStep)
            case .incrementPage:
                setHorizontalScrollOffset(horizontalScrollOffset + pageStep)
            case .decrementLine:
                setHorizontalScrollOffset(horizontalScrollOffset - lineStep)
            case .incrementLine:
                setHorizontalScrollOffset(horizontalScrollOffset + lineStep)
            default:
                break
            }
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
            tableView.enumerateAvailableRowViews { [weak self] rowView, rowIdx in
                guard let self,
                      rowIdx < self.flatRows.count,
                      case .codeRow(let file, let row) = self.flatRows[rowIdx],
                      let cell = rowView.view(atColumn: 0) as? CodeRowCellView else {
                    return
                }
                let cache = self.session.highlightCache[file.id]
                let oldTokens = row.oldLineNumber.flatMap { cache?.oldLineTokens[$0] } ?? []
                let newTokens = row.newLineNumber.flatMap { cache?.newLineTokens[$0] } ?? []
                cell.updateTokens(oldTokens: oldTokens, newTokens: newTokens)
            }
        }

        private func rebuildFlatRows() {
            var rows: [FlatDiffRow] = []
            var commentIndices = IndexSet()
            var imageIndices = IndexSet()
            var startMap: [String: Int] = [:]
            var codeRangeMap: [String: ClosedRange<Int>] = [:]
            var ranges: [(String, CGFloat, CGFloat)] = []
            var spans: [(file: FileDiff, headerRow: Int, footerRow: Int)] = []
            var filesByID: [String: FileDiff] = [:]
            var maxExpandedLen = 0
            var maxNonASCIIEstCols = 0
            var nonASCIICandidates: [String] = []

            func recordLineWidth(_ text: String?) {
                guard let text, !text.isEmpty else { return }
                let len = HorizontalScrollMetrics.expandedUTF16Length(of: text)
                if len > maxExpandedLen {
                    maxExpandedLen = len
                }
                if !text.utf8.allSatisfy({ $0 < 128 }) {
                    // Estimate visual columns counting wide glyphs (CJK / emoji, U+1100+) as 2 columns
                    var estCols = 0
                    for scalar in text.unicodeScalars {
                        if scalar.value == 9 {
                            estCols += 4
                        } else if scalar.value >= 0x1100 {
                            estCols += 2
                        } else {
                            estCols += 1
                        }
                    }
                    if estCols > maxNonASCIIEstCols {
                        maxNonASCIIEstCols = estCols
                        nonASCIICandidates = [text]
                    } else if estCols == maxNonASCIIEstCols && nonASCIICandidates.count < 8 {
                        nonASCIICandidates.append(text)
                    }
                }
            }

            let codeRowH = codeRowHeight(for: fontSize)
            var currentY: CGFloat = 0

            // Top canvas margin
            rows.append(.fileSpacer)
            currentY += 14

            for (fileIndex, file) in session.document.files.enumerated() {
                if fileIndex > 0 {
                    rows.append(.fileSpacer)
                    currentY += 14
                }

                let fileStartY = currentY
                let headerRowIdx = rows.count
                startMap[file.id] = headerRowIdx
                filesByID[file.id] = file
                rows.append(.fileHeader(file))
                currentY += kFileHeaderHeight

                var firstCodeRow: Int?
                var lastCodeRow: Int?

                if file.imageDiff != nil {
                    imageIndices.insert(rows.count)
                    rows.append(.imageDiff(file))
                    currentY += measuredImageHeight(for: file)
                } else if file.status == .binary {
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
                            let rowIdx = rows.count
                            if firstCodeRow == nil { firstCodeRow = rowIdx }
                            lastCodeRow = rowIdx
                            rows.append(.codeRow(file: file, row: sbsRow))
                            recordLineWidth(sbsRow.oldText)
                            recordLineWidth(sbsRow.newText)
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
                                            commentIndices.insert(rows.count)
                                            rows.append(.commentCard(file: file, comment: c))
                                            currentY += measuredCommentHeight(for: c)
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

                if let firstCodeRow, let lastCodeRow {
                    codeRangeMap[file.id] = firstCodeRow...lastCodeRow
                }

                // Rounded bottom cap for the file card
                let footerRowIdx = rows.count
                rows.append(.fileCardFooter)
                currentY += 8

                spans.append((file: file, headerRow: headerRowIdx, footerRow: footerRowIdx))
                ranges.append((file.id, fileStartY, currentY))
            }

            // Bottom canvas margin
            rows.append(.fileSpacer)
            self.flatRows = rows
            self.commentCardRowIndices = commentIndices
            self.imageDiffRowIndices = imageIndices
            self.fileStartRowIndex = startMap
            self.fileCodeRowRange = codeRangeMap
            self.fileYRange = ranges
            self.fileRowSpans = spans
            self.fileByID = filesByID
            self.maxExpandedUTF16Length = maxExpandedLen
            self.nonASCIICandidateLines = nonASCIICandidates
        }

        private func reloadTableAndLayout() {
            HoverWordBroadcaster.shared.clearHoveredGutter()
            tableView?.reloadData()
            // Resolve file section row rects before laying out visible row views so
            // NSTableView does not place row views at stale estimated Y-offsets.
            if let tableView {
                let rowCount = min(flatRows.count, tableView.numberOfRows)
                for span in fileRowSpans where span.headerRow < rowCount && span.footerRow < rowCount {
                    _ = tableView.rect(ofRow: span.headerRow)
                    _ = tableView.rect(ofRow: span.footerRow)
                }
            }
            tableView?.layoutSubtreeIfNeeded()
        }

        /// Queries `NSTableView.rect(ofRow:)` live for the active file section at `scrollTopY`.
        /// NSTableView lazily refines estimated row Y-offsets as rows are scrolled into view,
        /// so caching section rects at `reloadData()` time drifts from the actual rendered rows.
        private func liveStickyFileSection(forScrollTopY scrollTopY: CGFloat) -> StickyFileSection? {
            guard let tableView, !fileRowSpans.isEmpty else { return nil }
            let rowCount = min(flatRows.count, tableView.numberOfRows)
            guard rowCount > 0 else { return nil }

            var lo = 0
            var hi = fileRowSpans.count
            while lo < hi {
                let mid = (lo + hi) / 2
                let headerRow = fileRowSpans[mid].headerRow
                guard headerRow < rowCount else {
                    hi = mid
                    continue
                }
                if tableView.rect(ofRow: headerRow).minY < scrollTopY {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            let candidateIndex = lo - 1
            guard candidateIndex >= 0 else { return nil }

            let span = fileRowSpans[candidateIndex]
            guard span.headerRow < rowCount, span.footerRow < rowCount else { return nil }
            let headerRect = tableView.rect(ofRow: span.headerRow)
            let footerRect = tableView.rect(ofRow: span.footerRow)
            return StickyFileSection(
                fileID: span.file.id,
                headerMinY: headerRect.minY,
                headerHeight: headerRect.height,
                stickyEndY: footerRect.minY
            )
        }

        private func updateStickyHeader(forceContentRefresh: Bool) {
            guard let scrollView, let containerView else { return }
            containerView.updateStickyHeaderOverlayFrame()

            let scrollTopY = scrollView.contentView.bounds.minY + scrollView.contentInsets.top
            let state = liveStickyFileSection(forScrollTopY: scrollTopY).flatMap { section in
                StickyFileHeaderLayout.state(
                    forScrollTopY: scrollTopY,
                    section: section
                )
            }
            currentStickyState = state

            guard let state, let file = fileByID[state.fileID] else {
                currentStickyFileID = nil
                containerView.stickyHeaderOverlay.apply(state: nil, makeRootView: nil)
                return
            }

            let needsContentRefresh = forceContentRefresh || currentStickyFileID != state.fileID
            currentStickyFileID = state.fileID
            let makeRootView: (() -> FileHeaderRowView)? = needsContentRefresh ? { [weak self] in
                guard let self else {
                    return FileHeaderRowView(
                        file: file,
                        imageMode: .sideBySide,
                        onSelectImageMode: { _ in },
                        onExpandAll: {},
                        onCollapseAll: {}
                    )
                }
                return self.makeFileHeaderView(for: file)
            } : nil
            containerView.stickyHeaderOverlay.apply(state: state, makeRootView: makeRootView)
        }

        // MARK: - Find in Diff

        private func publishFindStateToController(deferUpdate: Bool) {
            if deferUpdate {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    let count = self.findResult.matches.count
                    let active = self.activeFindMatchIndex
                    if self.findController.matchCount != count { self.findController.matchCount = count }
                    if self.findController.activeMatchIndex != active { self.findController.activeMatchIndex = active }
                }
            } else {
                let count = findResult.matches.count
                let active = activeFindMatchIndex
                if findController.matchCount != count { findController.matchCount = count }
                if findController.activeMatchIndex != active { findController.activeMatchIndex = active }
            }
        }

        private func recomputeFind(scrollToMatch: Bool, deferControllerUpdate: Bool = false) {
            findDebounceWorkItem?.cancel()
            findDebounceWorkItem = nil
            findGeneration += 1
            let generation = findGeneration

            let query = findController.query
            let caseSensitive = findController.caseSensitive
            guard findController.isPresented, !query.isEmpty else {
                findResult = .empty
                activeFindMatchIndex = nil
                publishFindStateToController(deferUpdate: deferControllerUpdate)
                refreshVisibleFindState()
                return
            }

            var searchable: [DiffFindEngine.SearchableRow] = []
            searchable.reserveCapacity(flatRows.count)
            for (idx, flatRow) in flatRows.enumerated() {
                if case .codeRow(_, let sbsRow) = flatRow {
                    searchable.append(DiffFindEngine.SearchableRow(
                        rowIndex: idx,
                        kind: sbsRow.kind,
                        oldText: sbsRow.oldText,
                        newText: sbsRow.newText
                    ))
                }
            }

            // Fast synchronous path for normal diffs; debounced background search for very large diffs
            if searchable.count <= 1500 {
                isFindPending = false
                let result = DiffFindEngine.search(query: query, caseSensitive: caseSensitive, in: searchable)
                applyFindResult(result, scrollToMatch: scrollToMatch, deferControllerUpdate: deferControllerUpdate)
            } else {
                isFindPending = true
                let rowsSnapshot = searchable
                let work = DispatchWorkItem { [weak self] in
                    guard let coordinator = self else { return }
                    DispatchQueue.global(qos: .userInitiated).async { [weak coordinator] in
                        let result = DiffFindEngine.search(query: query, caseSensitive: caseSensitive, in: rowsSnapshot)
                        Task { @MainActor [weak coordinator] in
                            guard let coordinator, coordinator.findGeneration == generation, coordinator.findController.isPresented else { return }
                            coordinator.applyFindResult(result, scrollToMatch: scrollToMatch, deferControllerUpdate: false)
                        }
                    }
                }
                findDebounceWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
            }
        }

        private func applyFindResult(_ result: DiffFindResult, scrollToMatch: Bool, deferControllerUpdate: Bool) {
            isFindPending = false
            findResult = result
            if findResult.matches.isEmpty {
                activeFindMatchIndex = nil
                publishFindStateToController(deferUpdate: deferControllerUpdate)
                refreshVisibleFindState()
                return
            }

            let targetIndex: Int?
            if scrollToMatch {
                let topRow = topVisibleRowIndex()
                targetIndex = findResult.firstMatchIndex(atOrAfterRow: topRow)
            } else if let existing = activeFindMatchIndex, existing < findResult.matches.count {
                targetIndex = existing
            } else {
                let topRow = topVisibleRowIndex()
                targetIndex = findResult.firstMatchIndex(atOrAfterRow: topRow)
            }

            activeFindMatchIndex = targetIndex
            publishFindStateToController(deferUpdate: deferControllerUpdate)
            refreshVisibleFindState()
            if scrollToMatch, let idx = targetIndex {
                scrollToRowCentered(findResult.matches[idx].rowIndex)
            }
        }

        private func stepFind(forward: Bool) {
            guard !isFindPending else { return }
            guard !findResult.matches.isEmpty else {
                recomputeFind(scrollToMatch: true)
                return
            }
            let nextIdx = forward
                ? findResult.nextMatchIndex(after: activeFindMatchIndex)
                : findResult.previousMatchIndex(before: activeFindMatchIndex)
            activeFindMatchIndex = nextIdx
            publishFindStateToController(deferUpdate: false)
            refreshVisibleFindState()
            if let nextIdx {
                scrollToRowCentered(findResult.matches[nextIdx].rowIndex)
            }
        }

        private func clearFindHighlights(deferControllerUpdate: Bool = false) {
            findDebounceWorkItem?.cancel()
            findDebounceWorkItem = nil
            isFindPending = false
            findGeneration += 1
            findResult = .empty
            activeFindMatchIndex = nil
            publishFindStateToController(deferUpdate: deferControllerUpdate)
            refreshVisibleFindState()
        }

        private func refreshVisibleFindState() {
            guard let tableView else { return }
            let activeIdx = activeFindMatchIndex
            tableView.enumerateAvailableRowViews { [weak self] rowView, rowIdx in
                guard let self,
                      rowIdx < self.flatRows.count,
                      case .codeRow(_, let sbsRow) = self.flatRows[rowIdx],
                      let cell = rowView.view(atColumn: 0) as? CodeRowCellView else {
                    return
                }
                cell.updateFindMatches(
                    oldMatches: self.findResult.oldMatchesByRow[rowIdx] ?? [],
                    newMatches: self.findResult.newMatchesByRow[rowIdx] ?? [],
                    activeOld: self.findResult.activeRange(forRow: rowIdx, side: .old, rowKind: sbsRow.kind, activeMatchIndex: activeIdx),
                    activeNew: self.findResult.activeRange(forRow: rowIdx, side: .new, rowKind: sbsRow.kind, activeMatchIndex: activeIdx)
                )
            }
        }

        private func topVisibleRowIndex() -> Int {
            guard let tableView else { return 0 }
            var visible = tableView.visibleRect
            let stickyInset = currentStickyState?.visibleHeight ?? 0
            if stickyInset > 0, visible.height > stickyInset {
                visible.origin.y += stickyInset
                visible.size.height -= stickyInset
            }
            let range = tableView.rows(in: visible)
            return range.location == NSNotFound ? 0 : range.location
        }

        private func scrollToRowCentered(_ rowIdx: Int) {
            guard let tableView, let scrollView, rowIdx >= 0, rowIdx < flatRows.count else { return }
            let rowRect = tableView.rect(ofRow: rowIdx)
            let clipView = scrollView.contentView
            let visRect = clipView.bounds

            guard let targetY = StickyFileHeaderLayout.centeredScrollY(
                forRowMinY: rowRect.minY,
                rowMaxY: rowRect.maxY,
                visibleMinY: visRect.minY,
                visibleHeight: visRect.height,
                stickyHeaderHeight: kFileHeaderHeight
            ) else {
                return
            }

            let constrained = clipView.constrainBoundsRect(NSRect(origin: NSPoint(x: 0, y: targetY), size: visRect.size)).origin

            scrollAnimationGeneration += 1
            let generation = scrollAnimationGeneration
            isProgrammaticScroll = true
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                clipView.animator().setBoundsOrigin(constrained)
            } completionHandler: {
                Task { @MainActor in
                    guard self.scrollAnimationGeneration == generation else { return }
                    self.isProgrammaticScroll = false
                    self.updateStickyHeader(forceContentRefresh: false)
                }
            }
        }

        // MARK: - Text Selection (Single-line & Multiline)

        private var isSelectionEmphasized: Bool {
            guard let tableView, let window = tableView.window else { return false }
            return window.isKeyWindow && window.firstResponder === tableView
        }

        var hasSelection: Bool {
            guard let selection, !selection.isEmpty else { return false }
            let s = max(0, selection.start.rowIndex)
            let e = min(flatRows.count - 1, selection.end.rowIndex)
            guard s <= e else { return false }
            for idx in s...e {
                guard case .codeRow(let file, let sbsRow) = flatRows[idx],
                      file.id == selection.fileID else { continue }
                let text = (selection.side == .old) ? sbsRow.oldText : sbsRow.newText
                if let text {
                    if selection.isSingleLine {
                        return !text.isEmpty && selection.start.column < selection.end.column
                    }
                    return true
                }
            }
            return false
        }

        var canSelectAll: Bool {
            !fileCodeRowRange.isEmpty
        }

        func tableViewFocusDidChange() {
            refreshVisibleSelectionState()
        }

        func handleEscapeKey() -> Bool {
            if findController.isPresented {
                findController.closeFind()
                return true
            }
            if selection != nil {
                applySelection(nil)
                return true
            }
            if HoverWordBroadcaster.shared.isPinned {
                HoverWordBroadcaster.shared.unpinWord(clearHover: false)
                return true
            }
            return false
        }

        func copySelection() {
            guard let text = extractSelectedText(), !text.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }

        func selectAllInActiveFile() {
            let targetFileID = selection?.fileID
                ?? session.selectedFileID
                ?? session.document.files.first?.id
            guard let fileID = targetFileID,
                  let range = fileCodeRowRange[fileID] else { return }
            let side: DiffSide
            if let existingSide = selection?.side {
                side = existingSide
            } else if let file = session.document.files.first(where: { $0.id == fileID }), file.status == .deleted {
                side = .old
            } else {
                // Fall back to .old if no rows in range have newText
                let hasNew = (range.lowerBound...range.upperBound).contains { idx in
                    if case .codeRow(_, let r) = flatRows[idx] { return r.newText != nil }
                    return false
                }
                side = hasNew ? .new : .old
            }
            let endLen = expandedLength(ofRow: range.upperBound, side: side)
            let newSel = DiffTextSelection(
                fileID: fileID,
                side: side,
                anchor: DiffTextPosition(rowIndex: range.lowerBound, column: 0),
                head: DiffTextPosition(rowIndex: range.upperBound, column: endLen)
            )
            applySelection(newSel)
        }

        private func selectedSingleLineText() -> String? {
            guard let selection, !selection.isEmpty, selection.isSingleLine else { return nil }
            let text = extractSelectedText()
            guard let text, !text.isEmpty, !text.contains("\n") else { return nil }
            return text
        }

        private func extractSelectedText() -> String? {
            guard let selection, !selection.isEmpty else { return nil }
            let s = selection.start.rowIndex
            let e = selection.end.rowIndex
            guard s >= 0, e < flatRows.count, s <= e else { return nil }

            var sliceRows: [(rowIndex: Int, fileID: String, oldText: String?, newText: String?)] = []
            sliceRows.reserveCapacity(e - s + 1)
            for idx in s...e {
                if case .codeRow(let file, let sbsRow) = flatRows[idx] {
                    sliceRows.append((idx, file.id, sbsRow.oldText, sbsRow.newText))
                }
            }
            return selection.extractText(from: sliceRows)
        }

        func handleMouseDown(event: NSEvent) -> Bool {
            guard let tableView else { return false }
            let pt = tableView.convert(event.locationInWindow, from: nil)
            let rowIdx = tableView.row(at: pt)
            guard rowIdx >= 0, rowIdx < flatRows.count,
                  case .codeRow(let file, let sbsRow) = flatRows[rowIdx] else {
                // Clicked outside code row — clear selection and unpin any highlighted word
                if selection != nil {
                    applySelection(nil)
                }
                HoverWordBroadcaster.shared.unpinWord()
                return false
            }

            if let gutterSide = hitTestGutter(tablePoint: pt, rowIndex: rowIdx, row: sbsRow) {
                if selection != nil {
                    applySelection(nil)
                }
                let lineNumber = (gutterSide == .old) ? sbsRow.oldLineNumber : sbsRow.newLineNumber
                let snippet = (gutterSide == .old) ? (sbsRow.oldText ?? "") : (sbsRow.newText ?? "")
                if let lineNumber {
                    session.beginComment(
                        file: file,
                        side: gutterSide,
                        lineNumber: lineNumber,
                        codeSnippet: snippet
                    )
                    return true
                }
            }

            guard let hit = hitTestCodeArea(tablePoint: pt, rowIndex: rowIdx) else {
                // Clicked outside code area — clear selection and unpin any highlighted word
                if selection != nil {
                    applySelection(nil)
                }
                HoverWordBroadcaster.shared.unpinWord()
                return false
            }

            tableView.window?.makeFirstResponder(tableView)

            let pos = DiffTextPosition(rowIndex: rowIdx, column: hit.column)
            let clickCount = event.clickCount

            if clickCount == 1 && event.modifierFlags.contains(.shift),
               let existing = selection,
               existing.fileID == file.id,
               existing.side == hit.side {
                HoverWordBroadcaster.shared.clearAll()
                let extended = DiffTextSelection(
                    fileID: existing.fileID,
                    side: existing.side,
                    anchor: existing.anchor,
                    head: pos
                )
                dragMode = .character
                isDraggingSelection = true
                lastDragWindowPoint = event.locationInWindow
                applySelection(extended)
                return true
            }

            if clickCount == 2 {
                let expanded = expandedText(ofRow: rowIdx, side: hit.side)
                let charIdx = characterIndex(atTableX: pt.x, rowIndex: rowIdx, side: hit.side)
                if let wordRange = DiffTextSelection.wordRange(atUTF16Offset: charIdx, in: expanded) {
                    let wordSel = DiffTextSelection(
                        fileID: file.id,
                        side: hit.side,
                        anchor: DiffTextPosition(rowIndex: rowIdx, column: wordRange.location),
                        head: DiffTextPosition(rowIndex: rowIdx, column: wordRange.end)
                    )
                    dragMode = .word(anchorRow: rowIdx, anchorRange: wordRange)
                    isDraggingSelection = true
                    lastDragWindowPoint = event.locationInWindow
                    applySelection(wordSel)
                    return true
                }
            }

            if clickCount >= 3 {
                HoverWordBroadcaster.shared.clearAll()
                let len = expandedLength(ofRow: rowIdx, side: hit.side)
                let lineSel = DiffTextSelection(
                    fileID: file.id,
                    side: hit.side,
                    anchor: DiffTextPosition(rowIndex: rowIdx, column: 0),
                    head: DiffTextPosition(rowIndex: rowIdx, column: len)
                )
                dragMode = .line(anchorRow: rowIdx)
                isDraggingSelection = true
                lastDragWindowPoint = event.locationInWindow
                applySelection(lineSel)
                return true
            }

            // Single click in code area: pin the clicked word, or unpin if clicking empty space.
            let clickedWord = (tableView.view(atColumn: 0, row: rowIdx, makeIfNecessary: false) as? CodeRowCellView)?
                .wordAtWindowPoint(event.locationInWindow)
            if let clickedWord {
                HoverWordBroadcaster.shared.pinWord(clickedWord)
            } else {
                HoverWordBroadcaster.shared.unpinWord()
            }

            let newSel = DiffTextSelection(fileID: file.id, side: hit.side, anchor: pos, head: pos)
            dragMode = .character
            isDraggingSelection = true
            lastDragWindowPoint = event.locationInWindow
            applySelection(newSel)
            return true
        }

        func handleMouseDragged(event: NSEvent) -> Bool {
            guard isDraggingSelection, selection != nil else { return false }
            lastDragWindowPoint = event.locationInWindow
            updateDrag(atWindowPoint: event.locationInWindow)
            updateAutoscrollTimer(forWindowPoint: event.locationInWindow)
            return true
        }

        func handleMouseUp(event: NSEvent) -> Bool {
            guard isDraggingSelection else { return false }
            stopAutoscroll()
            isDraggingSelection = false
            if let sel = selection, sel.isEmpty {
                applySelection(nil)
            }
            return true
        }

        private func updateDrag(atWindowPoint windowPoint: NSPoint) {
            guard let tableView, let currentSel = selection else { return }
            let pt = tableView.convert(windowPoint, from: nil)
            guard let pos = clampedPosition(forTablePoint: pt, fileID: currentSel.fileID, side: currentSel.side) else {
                return
            }

            let updated: DiffTextSelection
            switch dragMode {
            case .character:
                updated = DiffTextSelection(
                    fileID: currentSel.fileID,
                    side: currentSel.side,
                    anchor: currentSel.anchor,
                    head: pos
                )

            case .word(let anchorRow, let anchorRange):
                let expanded = expandedText(ofRow: pos.rowIndex, side: currentSel.side)
                let charIdx = characterIndex(atTableX: pt.x, rowIndex: pos.rowIndex, side: currentSel.side)
                let targetRange = DiffTextSelection.wordRange(atUTF16Offset: charIdx, in: expanded)
                    ?? CharacterRange(location: pos.column, length: 0)
                let anchorStartPos = DiffTextPosition(rowIndex: anchorRow, column: anchorRange.location)
                let anchorEndPos = DiffTextPosition(rowIndex: anchorRow, column: anchorRange.end)
                let targetStartPos = DiffTextPosition(rowIndex: pos.rowIndex, column: targetRange.location)
                let targetEndPos = DiffTextPosition(rowIndex: pos.rowIndex, column: targetRange.end)
                if targetStartPos < anchorStartPos {
                    updated = DiffTextSelection(fileID: currentSel.fileID, side: currentSel.side, anchor: anchorEndPos, head: targetStartPos)
                } else {
                    updated = DiffTextSelection(fileID: currentSel.fileID, side: currentSel.side, anchor: anchorStartPos, head: targetEndPos)
                }

            case .line(let anchorRow):
                let anchorLen = expandedLength(ofRow: anchorRow, side: currentSel.side)
                let targetLen = expandedLength(ofRow: pos.rowIndex, side: currentSel.side)
                if pos.rowIndex < anchorRow {
                    updated = DiffTextSelection(
                        fileID: currentSel.fileID,
                        side: currentSel.side,
                        anchor: DiffTextPosition(rowIndex: anchorRow, column: anchorLen),
                        head: DiffTextPosition(rowIndex: pos.rowIndex, column: 0)
                    )
                } else {
                    updated = DiffTextSelection(
                        fileID: currentSel.fileID,
                        side: currentSel.side,
                        anchor: DiffTextPosition(rowIndex: anchorRow, column: 0),
                        head: DiffTextPosition(rowIndex: pos.rowIndex, column: targetLen)
                    )
                }
            }

            if case .character = dragMode, !updated.isEmpty {
                HoverWordBroadcaster.shared.clearAll()
            }

            applySelection(updated)
        }

        private func updateAutoscrollTimer(forWindowPoint windowPoint: NSPoint) {
            guard let scrollView else { return }
            let clipPt = scrollView.contentView.convert(windowPoint, from: nil)
            let vis = scrollView.contentView.bounds
            let topThreshold = vis.minY + (currentStickyState?.visibleHeight ?? 0)
            let needsScroll = clipPt.y < topThreshold || clipPt.y > vis.maxY
            if needsScroll {
                if autoscrollTimer == nil {
                    autoscrollTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                        Task { @MainActor in
                            self?.performAutoscrollTick()
                        }
                    }
                }
            } else {
                stopAutoscroll()
            }
        }

        private func performAutoscrollTick() {
            guard isDraggingSelection, let scrollView else {
                stopAutoscroll()
                return
            }
            let clipView = scrollView.contentView
            let clipPt = clipView.convert(lastDragWindowPoint, from: nil)
            let vis = clipView.bounds
            let topThreshold = vis.minY + (currentStickyState?.visibleHeight ?? 0)
            var deltaY: CGFloat = 0
            if clipPt.y < topThreshold {
                deltaY = max(-24, (clipPt.y - topThreshold) * 0.35)
            } else if clipPt.y > vis.maxY {
                deltaY = min(24, (clipPt.y - vis.maxY) * 0.35)
            }
            guard deltaY != 0 else {
                stopAutoscroll()
                return
            }
            let proposed = NSRect(origin: NSPoint(x: vis.origin.x, y: vis.origin.y + deltaY), size: vis.size)
            let constrained = clipView.constrainBoundsRect(proposed).origin
            if constrained != vis.origin {
                clipView.scroll(to: constrained)
                scrollView.reflectScrolledClipView(clipView)
                updateDrag(atWindowPoint: lastDragWindowPoint)
            }
        }

        private func stopAutoscroll() {
            autoscrollTimer?.invalidate()
            autoscrollTimer = nil
        }

        private func hitTestGutter(tablePoint pt: NSPoint, rowIndex: Int, row: SideBySideRow) -> DiffSide? {
            guard let tableView else { return nil }
            let cellRect = tableView.frameOfCell(atColumn: 0, row: rowIndex)
            let xInCell = pt.x - cellRect.minX
            let cardLeft = kCardHorizontalInset
            let cardWidth = max(0, cellRect.width - kCardHorizontalInset * 2)
            let localX = xInCell - cardLeft
            guard localX >= 0 && localX <= cardWidth else { return nil }
            let halfW = floor(cardWidth / 2.0)

            if localX >= 0 && localX < kCodeGutterWidth, row.oldLineNumber != nil {
                return .old
            }
            if localX > halfW && localX < halfW + 1 + kCodeGutterWidth, row.newLineNumber != nil {
                return .new
            }
            return nil
        }

        private func hitTestCodeArea(tablePoint pt: NSPoint, rowIndex: Int) -> (side: DiffSide, column: Int)? {
            guard let tableView else { return nil }
            let cellRect = tableView.frameOfCell(atColumn: 0, row: rowIndex)
            let xInCell = pt.x - cellRect.minX
            let cardLeft = kCardHorizontalInset
            let cardWidth = max(0, cellRect.width - kCardHorizontalInset * 2)
            let localX = xInCell - cardLeft
            guard localX >= 0 && localX <= cardWidth else { return nil }
            let halfW = floor(cardWidth / 2.0)
            let gutterWidth: CGFloat = 48.0

            let side: DiffSide
            if localX >= gutterWidth && localX < halfW {
                side = .old
            } else if localX >= halfW + 1 + gutterWidth && localX <= cardWidth {
                side = .new
            } else {
                return nil
            }

            let col = columnOffset(atTableX: pt.x, rowIndex: rowIndex, side: side)
            return (side, col)
        }

        private func clampedPosition(forTablePoint pt: NSPoint, fileID: String, side: DiffSide) -> DiffTextPosition? {
            guard let tableView, let fileRange = fileCodeRowRange[fileID] else { return nil }
            let firstRect = tableView.rect(ofRow: fileRange.lowerBound)
            let lastRect = tableView.rect(ofRow: fileRange.upperBound)

            if pt.y < firstRect.minY {
                return DiffTextPosition(rowIndex: fileRange.lowerBound, column: 0)
            }
            if pt.y >= lastRect.maxY {
                return DiffTextPosition(rowIndex: fileRange.upperBound, column: expandedLength(ofRow: fileRange.upperBound, side: side))
            }

            var targetRow = tableView.row(at: pt)
            if targetRow < 0 {
                targetRow = pt.y < firstRect.minY ? fileRange.lowerBound : fileRange.upperBound
            }
            targetRow = max(fileRange.lowerBound, min(targetRow, fileRange.upperBound))

            // If dragging over a non-code row (divider or inline comment) inside the file, snap to nearest code row
            if case .codeRow(let f, _) = flatRows[targetRow], f.id == fileID {
                let col = columnOffset(atTableX: pt.x, rowIndex: targetRow, side: side)
                return DiffTextPosition(rowIndex: targetRow, column: col)
            }

            // Search nearest code row within fileRange
            var up = targetRow - 1
            var down = targetRow + 1
            while up >= fileRange.lowerBound || down <= fileRange.upperBound {
                if up >= fileRange.lowerBound, case .codeRow(let f, _) = flatRows[up], f.id == fileID {
                    return DiffTextPosition(rowIndex: up, column: expandedLength(ofRow: up, side: side))
                }
                if down <= fileRange.upperBound, case .codeRow(let f, _) = flatRows[down], f.id == fileID {
                    return DiffTextPosition(rowIndex: down, column: 0)
                }
                up -= 1
                down += 1
            }
            return nil
        }

        private func columnOffset(atTableX tableX: CGFloat, rowIndex: Int, side: DiffSide) -> Int {
            guard let tableView else { return 0 }
            if let cell = tableView.view(atColumn: 0, row: rowIndex, makeIfNecessary: false) as? CodeRowCellView {
                let xInCell = cell.convert(NSPoint(x: tableX, y: 0), from: tableView).x
                return cell.columnOffset(forLocalX: xInCell, side: side)
            }
            let cellRect = tableView.frameOfCell(atColumn: 0, row: rowIndex)
            let xInCell = tableX - cellRect.minX
            let cardLeft = kCardHorizontalInset
            let cardWidth = max(0, cellRect.width - kCardHorizontalInset * 2)
            let halfW = floor(cardWidth / 2.0)
            let gutterWidth: CGFloat = 48.0
            let textLeftPadding: CGFloat = 4.0
            let codeOriginX = (side == .old)
                ? (cardLeft + gutterWidth + textLeftPadding)
                : (cardLeft + halfW + 1 + gutterWidth + textLeftPadding)
            let advance = FontMetricsCache.metrics(for: fontSize).advance
            let expLen = expandedLength(ofRow: rowIndex, side: side)
            guard advance > 0 else { return 0 }
            let raw = Int(round((xInCell - codeOriginX) / advance))
            return max(0, min(raw, expLen))
        }

        private func characterIndex(atTableX tableX: CGFloat, rowIndex: Int, side: DiffSide) -> Int {
            guard let tableView else { return 0 }
            if let cell = tableView.view(atColumn: 0, row: rowIndex, makeIfNecessary: false) as? CodeRowCellView {
                let xInCell = cell.convert(NSPoint(x: tableX, y: 0), from: tableView).x
                return cell.characterIndex(forLocalX: xInCell, side: side)
            }
            let cellRect = tableView.frameOfCell(atColumn: 0, row: rowIndex)
            let xInCell = tableX - cellRect.minX
            let cardLeft = kCardHorizontalInset
            let cardWidth = max(0, cellRect.width - kCardHorizontalInset * 2)
            let halfW = floor(cardWidth / 2.0)
            let gutterWidth: CGFloat = 48.0
            let textLeftPadding: CGFloat = 4.0
            let codeOriginX = (side == .old)
                ? (cardLeft + gutterWidth + textLeftPadding)
                : (cardLeft + halfW + 1 + gutterWidth + textLeftPadding)
            let advance = FontMetricsCache.metrics(for: fontSize).advance
            let expLen = expandedLength(ofRow: rowIndex, side: side)
            guard advance > 0, expLen > 0 else { return 0 }
            let raw = Int(floor((xInCell - codeOriginX) / advance))
            return max(0, min(raw, expLen - 1))
        }

        private func expandedText(ofRow rowIndex: Int, side: DiffSide) -> String {
            guard rowIndex >= 0, rowIndex < flatRows.count,
                  case .codeRow(_, let sbsRow) = flatRows[rowIndex] else { return "" }
            let raw = (side == .old) ? (sbsRow.oldText ?? "") : (sbsRow.newText ?? "")
            return TabExpansion.expand(raw)
        }

        private func expandedLength(ofRow rowIndex: Int, side: DiffSide) -> Int {
            (expandedText(ofRow: rowIndex, side: side) as NSString).length
        }

        private func applySelection(_ newSelection: DiffTextSelection?) {
            let oldSel = selection
            guard oldSel != newSelection else { return }
            selection = newSelection

            guard let tableView else { return }

            let minAffected: Int
            let maxAffected: Int
            switch (oldSel, newSelection) {
            case (let o?, let n?):
                minAffected = min(o.start.rowIndex, n.start.rowIndex)
                maxAffected = max(o.end.rowIndex, n.end.rowIndex)
            case (let o?, nil):
                minAffected = o.start.rowIndex
                maxAffected = o.end.rowIndex
            case (nil, let n?):
                minAffected = n.start.rowIndex
                maxAffected = n.end.rowIndex
            case (nil, nil):
                return
            }

            let emphasized = isSelectionEmphasized
            tableView.enumerateAvailableRowViews { [weak self] rowView, rowIdx in
                guard let self,
                      rowIdx >= minAffected && rowIdx <= maxAffected,
                      rowIdx < self.flatRows.count,
                      case .codeRow(let file, let sbsRow) = self.flatRows[rowIdx],
                      let cell = rowView.view(atColumn: 0) as? CodeRowCellView else {
                    return
                }
                let oldLen = (TabExpansion.expand(sbsRow.oldText ?? "") as NSString).length
                let newLen = (TabExpansion.expand(sbsRow.newText ?? "") as NSString).length
                let oldSlice = newSelection?.slice(forRow: rowIdx, fileID: file.id, side: .old, expandedUTF16Length: oldLen)
                let newSlice = newSelection?.slice(forRow: rowIdx, fileID: file.id, side: .new, expandedUTF16Length: newLen)
                cell.updateSelection(oldSlice: oldSlice, newSlice: newSlice, isEmphasized: emphasized)
            }
        }

        private func refreshVisibleSelectionState() {
            guard let selection, !selection.isEmpty, let tableView else { return }
            let lo = selection.start.rowIndex
            let hi = selection.end.rowIndex
            let emphasized = isSelectionEmphasized
            tableView.enumerateAvailableRowViews { [weak self] rowView, rowIdx in
                guard let self,
                      rowIdx >= lo && rowIdx <= hi,
                      rowIdx < self.flatRows.count,
                      case .codeRow(let file, let sbsRow) = self.flatRows[rowIdx],
                      let cell = rowView.view(atColumn: 0) as? CodeRowCellView else {
                    return
                }
                let oldLen = (TabExpansion.expand(sbsRow.oldText ?? "") as NSString).length
                let newLen = (TabExpansion.expand(sbsRow.newText ?? "") as NSString).length
                cell.updateSelection(
                    oldSlice: selection.slice(forRow: rowIdx, fileID: file.id, side: .old, expandedUTF16Length: oldLen),
                    newSlice: selection.slice(forRow: rowIdx, fileID: file.id, side: .new, expandedUTF16Length: newLen),
                    isEmphasized: emphasized
                )
            }
        }

        private func currentCommentPaneWidth() -> CGFloat {
            let tableWidth = tableView?.bounds.width ?? scrollView?.contentView.bounds.width ?? 900
            let cardWidth = max(280, tableWidth - kCardHorizontalInset * 2)
            return floor(cardWidth / 2.0)
        }

        private func measuredCommentHeight(for comment: ReviewComment) -> CGFloat {
            let paneWidth = max(180, currentCommentPaneWidth() - 1)
            let bucket = Int(paneWidth.rounded())
            lastMeasuredCommentPaneWidth = bucket
            if let cached = commentHeightCache[comment.id],
               cached.body == comment.body,
               cached.paneWidthBucket == bucket {
                return cached.height
            }
            let controller = NSHostingController(rootView: InlineCommentCardView(
                comment: comment,
                onEdit: {},
                onDelete: {}
            ))
            let size = controller.sizeThatFits(in: NSSize(width: paneWidth, height: .greatestFiniteMagnitude))
            let measured = max(56, ceil(size.height))
            commentHeightCache[comment.id] = CachedCommentHeight(
                body: comment.body,
                paneWidthBucket: bucket,
                height: measured
            )
            return measured
        }

        private func recomputeFileYRangesFromTable() {
            guard let tableView else { return }
            let rowCount = min(flatRows.count, tableView.numberOfRows)
            var updated: [(fileID: String, minY: CGFloat, maxY: CGFloat)] = []
            updated.reserveCapacity(fileRowSpans.count)
            for span in fileRowSpans where span.headerRow < rowCount && span.footerRow < rowCount {
                let minY = tableView.rect(ofRow: span.headerRow).minY
                let maxY = tableView.rect(ofRow: span.footerRow).maxY
                updated.append((span.file.id, minY, maxY))
            }
            fileYRange = updated
        }

        func scrollToFile(id: String) {
            guard let rowIdx = fileStartRowIndex[id],
                  let tableView,
                  let scrollView else {
                scrollToFileIDBinding.wrappedValue = nil
                return
            }
            setHorizontalScrollOffset(0, revealOverlay: false)
            scrollAnimationGeneration += 1
            let generation = scrollAnimationGeneration
            isProgrammaticScroll = true
            let rect = tableView.rect(ofRow: rowIdx)
            let clipView = scrollView.contentView
            let constrained = clipView.constrainBoundsRect(
                NSRect(origin: NSPoint(x: 0, y: rect.minY), size: clipView.bounds.size)
            ).origin
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.20
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                clipView.animator().setBoundsOrigin(constrained)
            } completionHandler: {
                Task { @MainActor in
                    guard self.scrollAnimationGeneration == generation else { return }
                    self.isProgrammaticScroll = false
                    self.updateStickyHeader(forceContentRefresh: false)
                    if self.scrollToFileIDBinding.wrappedValue == id {
                        self.scrollToFileIDBinding.wrappedValue = nil
                    }
                }
            }
        }

        private func handleScrollBoundsChanged() {
            updateStickyHeader(forceContentRefresh: false)
            if HoverWordBroadcaster.shared.hasHoveredGutter {
                HoverWordBroadcaster.shared.refreshHoveredWord(in: tableView?.window)
            }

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
            case .fileHeader: return kFileHeaderHeight
            case .imageDiff(let file): return measuredImageHeight(for: file)
            case .binaryPlaceholder: return 44
            case .emptyPlaceholder: return 40
            case .codeRow: return codeRowHeight(for: fontSize)
            case .divider: return 30
            case .commentCard(_, let c): return measuredCommentHeight(for: c)
            case .commentEditor: return kCommentFormRowHeight
            case .commentComposer: return kCommentFormRowHeight
            case .fileCardFooter: return 8
            case .fileSpacer: return 14
            }
        }

        func tableViewColumnDidResize(_ notification: Notification) {
            containerView?.updateStickyHeaderOverlayFrame()
            guard let tableView else { return }
            let alreadyScheduled = commentHeightsPending || imageHeightsPending
            if !commentCardRowIndices.isEmpty {
                let bucket = Int(max(180, currentCommentPaneWidth() - 1).rounded())
                if bucket != lastMeasuredCommentPaneWidth {
                    lastMeasuredCommentPaneWidth = bucket
                    commentHeightsPending = true
                }
            }
            if !imageDiffRowIndices.isEmpty {
                let cardBucket = Int((currentImageCardWidth() / 16.0).rounded()) * 16
                if cardBucket != lastMeasuredImageCardWidth {
                    lastMeasuredImageCardWidth = cardBucket
                    imageHeightsPending = true
                    let visibleRows = tableView.rows(in: tableView.visibleRect)
                    if visibleRows.length > 0 {
                        for row in visibleRows.location..<(visibleRows.location + visibleRows.length)
                        where row < flatRows.count {
                            if case .imageDiff(let file) = flatRows[row],
                               let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? ImageDiffRowCellView {
                                cell.configure(rootView: makeImageDiffContentView(for: file))
                            }
                        }
                    }
                }
            }
            guard !alreadyScheduled, commentHeightsPending || imageHeightsPending else { return }
            // NSTableView is still tiling when it reports a column resize. Noting new heights at that point
            // resizes the rows but not the cells inside them, so wait until it has finished.
            DispatchQueue.main.async { [weak self] in
                self?.applyPendingRowHeights()
            }
        }

        private func applyPendingRowHeights() {
            // Read the indices now: the rows may have been rebuilt since this was scheduled.
            var rows = IndexSet()
            if commentHeightsPending { rows.formUnion(commentCardRowIndices) }
            if imageHeightsPending { rows.formUnion(imageDiffRowIndices) }
            commentHeightsPending = false
            imageHeightsPending = false
            guard let tableView else { return }
            rows.formIntersection(IndexSet(integersIn: 0..<tableView.numberOfRows))
            guard !rows.isEmpty else { return }
            tableView.noteHeightOfRows(withIndexesChanged: rows)
            recomputeFileYRangesFromTable()
            updateStickyHeader(forceContentRefresh: false)
        }

        private func currentImageCardWidth() -> CGFloat {
            let tableW = tableView?.bounds.width ?? 0
            let clipW = scrollView?.contentView.bounds.width ?? 0
            let effectiveWidth = tableW > 0 ? tableW : (clipW > 0 ? clipW : 900)
            return max(320, effectiveWidth - kCardHorizontalInset * 2)
        }

        private func measuredImageHeight(for file: FileDiff) -> CGFloat {
            guard let imageDiff = file.imageDiff else { return 44 }
            let mode = session.imageMode(for: file.id)
            return ImageDiffLayout.rowHeight(
                for: imageDiff,
                mode: mode,
                cardWidth: currentImageCardWidth()
            )
        }

        private func makeFileHeaderView(for file: FileDiff) -> FileHeaderRowView {
            FileHeaderRowView(
                file: file,
                imageMode: session.imageMode(for: file.id),
                onSelectImageMode: { [weak self] mode in
                    self?.session.setImageMode(mode, for: file.id)
                },
                onExpandAll: { [weak self] in
                    guard let self else { return }
                    self.session.expandAllInFile(file, contextLines: self.contextLines)
                },
                onCollapseAll: { [weak self] in
                    self?.session.collapseAllInFile(file)
                }
            )
        }

        private func makeImageDiffContentView(for file: FileDiff) -> ImageDiffCardContentView {
            ImageDiffCardContentView(
                file: file,
                imageDiff: file.imageDiff ?? ImageDiffData(oldData: nil, newData: nil),
                mode: session.imageMode(for: file.id),
                compareShowsNew: session.isCompareShowingNew(for: file),
                onToggleCompareSide: { [weak self] showNew in
                    self?.session.setCompareShowingNew(showNew, for: file.id)
                },
                cardWidth: currentImageCardWidth(),
                includeCardChrome: true,
                cardHorizontalInset: kCardHorizontalInset
            )
        }

        private func refreshImageDiffRows(recomputeHeights: Bool) {
            guard let tableView else { return }
            let visibleRows = tableView.rows(in: tableView.visibleRect)
            if visibleRows.length > 0 {
                for row in visibleRows.location..<(visibleRows.location + visibleRows.length) where row < flatRows.count {
                    switch flatRows[row] {
                    case .imageDiff(let file):
                        if let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? ImageDiffRowCellView {
                            cell.configure(rootView: makeImageDiffContentView(for: file))
                        }
                    case .fileHeader(let file) where file.isImage && recomputeHeights:
                        if let host = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? NSHostingView<FileHeaderRowView> {
                            host.rootView = makeFileHeaderView(for: file)
                        }
                    default:
                        break
                    }
                }
            }
            if recomputeHeights {
                if !imageDiffRowIndices.isEmpty {
                    tableView.noteHeightOfRows(withIndexesChanged: imageDiffRowIndices)
                }
                recomputeFileYRangesFromTable()
                updateStickyHeader(forceContentRefresh: true)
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
                let oldLen = (TabExpansion.expand(sbsRow.oldText ?? "") as NSString).length
                let newLen = (TabExpansion.expand(sbsRow.newText ?? "") as NSString).length
                let oldSlice = selection?.slice(forRow: row, fileID: file.id, side: .old, expandedUTF16Length: oldLen)
                let newSlice = selection?.slice(forRow: row, fileID: file.id, side: .new, expandedUTF16Length: newLen)
                let activeIdx = activeFindMatchIndex
                let t0 = CFAbsoluteTimeGetCurrent()
                cell.configure(
                    row: sbsRow,
                    oldTokens: oldTokens,
                    newTokens: newTokens,
                    fontSize: fontSize,
                    oldSelectionSlice: oldSlice,
                    newSelectionSlice: newSlice,
                    isSelectionEmphasized: isSelectionEmphasized,
                    oldFindMatches: findResult.oldMatchesByRow[row] ?? [],
                    newFindMatches: findResult.newMatchesByRow[row] ?? [],
                    activeOldFindMatch: findResult.activeRange(forRow: row, side: .old, rowKind: sbsRow.kind, activeMatchIndex: activeIdx),
                    activeNewFindMatch: findResult.activeRange(forRow: row, side: .new, rowKind: sbsRow.kind, activeMatchIndex: activeIdx),
                    horizontalScrollOffset: horizontalScrollOffset,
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
                let view = makeFileHeaderView(for: file)
                if let reused = tableView.makeView(withIdentifier: id, owner: self) as? NSHostingView<FileHeaderRowView> {
                    reused.rootView = view
                    return reused
                }
                let host = NSHostingView(rootView: view)
                host.identifier = id
                return host

            case .imageDiff(let file):
                let cell = ImageDiffRowCellView()
                cell.configure(rootView: makeImageDiffContentView(for: file))
                return cell

            case .divider(let file, let divider):
                let id = NSUserInterfaceItemIdentifier("DividerCell")
                let view = CollapsedDividerRowView(
                    divider: divider,
                    isDeletedFile: file.status == .deleted,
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

            case .emptyPlaceholder(let file):
                let message: String
                switch file.status {
                case .added:
                    message = "New empty file (0 lines)."
                case .deleted:
                    message = "Empty file deleted."
                default:
                    message = "No line edits (file renamed or mode changed)."
                }
                return makePlaceholderCell(tableView: tableView, text: message)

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
                let container = InlineCommentRowCellView()
                container.configure(side: comment.side, contentView: host)
                return container

            case .commentEditor(_, let comment):
                let host = NSHostingView(rootView: InlineCommentEditorView(
                    comment: comment,
                    session: session
                ))
                let container = InlineCommentRowCellView()
                container.configure(side: comment.side, contentView: host)
                return container

            case .commentComposer(_, let target):
                let host = NSHostingView(rootView: InlineCommentComposerView(
                    target: target,
                    session: session
                ))
                let container = InlineCommentRowCellView()
                container.configure(side: target.side, contentView: host)
                return container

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

private final class ImageDiffRowCellView: NSView {
    private var hostingView: NSHostingView<ImageDiffCardContentView>?

    func configure(rootView: ImageDiffCardContentView) {
        if let hostingView {
            hostingView.rootView = rootView
        } else {
            let host = NSHostingView(rootView: rootView)
            host.sizingOptions = []
            host.safeAreaRegions = []
            host.translatesAutoresizingMaskIntoConstraints = false
            addSubview(host)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: leadingAnchor),
                host.trailingAnchor.constraint(equalTo: trailingAnchor),
                host.topAnchor.constraint(equalTo: topAnchor),
                host.bottomAnchor.constraint(equalTo: bottomAnchor)
            ])
            hostingView = host
        }
    }
}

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

// MARK: - Selection-Aware NSTableView Subclass

@MainActor
protocol DiffTableSelectionDelegate: AnyObject {
    var hasSelection: Bool { get }
    var canSelectAll: Bool { get }
    func handleMouseDown(event: NSEvent) -> Bool
    func handleMouseDragged(event: NSEvent) -> Bool
    func handleMouseUp(event: NSEvent) -> Bool
    func handleEscapeKey() -> Bool
    func copySelection()
    func selectAllInActiveFile()
    func tableViewFocusDidChange()
}

final class DiffNSTableView: NSTableView {
    weak var selectionDelegate: DiffTableSelectionDelegate?

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            selectionDelegate?.tableViewFocusDidChange()
        }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok {
            selectionDelegate?.tableViewFocusDidChange()
        }
        return ok
    }

    override func mouseDown(with event: NSEvent) {
        if selectionDelegate?.handleMouseDown(event: event) == true {
            return
        }
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        if selectionDelegate?.handleMouseDragged(event: event) == true {
            return
        }
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        if selectionDelegate?.handleMouseUp(event: event) == true {
            return
        }
        super.mouseUp(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, selectionDelegate?.handleEscapeKey() == true {
            return
        }
        super.keyDown(with: event)
    }

    @objc func copy(_ sender: Any?) {
        selectionDelegate?.copySelection()
    }

    @objc override func selectAll(_ sender: Any?) {
        selectionDelegate?.selectAllInActiveFile()
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) {
            return selectionDelegate?.hasSelection ?? false
        }
        if item.action == #selector(selectAll(_:)) {
            return selectionDelegate?.canSelectAll ?? false
        }
        return super.validateUserInterfaceItem(item)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        if selectionDelegate?.hasSelection == true {
            let menu = NSMenu()
            let copyItem = NSMenuItem(title: "Copy", action: #selector(copy(_:)), keyEquivalent: "c")
            copyItem.target = self
            menu.addItem(copyItem)
            return menu
        }
        return super.menu(for: event)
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
    private var hoveredGutterSide: DiffSide?
    private var horizontalScrollOffset: CGFloat = 0

    private var oldSelectionSlice: DiffRowSelectionSlice?
    private var newSelectionSlice: DiffRowSelectionSlice?
    private var isSelectionEmphasized: Bool = true

    private var oldFindMatches: [CharacterRange] = []
    private var newFindMatches: [CharacterRange] = []
    private var activeOldFindMatch: CharacterRange?
    private var activeNewFindMatch: CharacterRange?

    private let gutterWidth: CGFloat = kCodeGutterWidth
    private let textLeftPadding: CGFloat = kCodeTextLeftPadding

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

    override func resetCursorRects() {
        super.resetCursorRects()
        let h = bounds.height
        let cardLeft = kCardHorizontalInset
        let cardWidth = max(0, bounds.width - kCardHorizontalInset * 2)
        guard cardWidth > gutterWidth * 2 else { return }
        let halfW = floor(cardWidth / 2.0)

        if row?.oldLineNumber != nil {
            addCursorRect(NSRect(x: cardLeft, y: 0, width: gutterWidth, height: h), cursor: .pointingHand)
        }
        let oldCodeW = max(0, halfW - gutterWidth)
        if oldCodeW > 0 {
            addCursorRect(NSRect(x: cardLeft + gutterWidth, y: 0, width: oldCodeW, height: h), cursor: .iBeam)
        }

        let rightOrigin = cardLeft + halfW + 1
        let rightWidth = max(0, cardWidth - halfW - 1)
        if row?.newLineNumber != nil {
            addCursorRect(NSRect(x: rightOrigin, y: 0, width: gutterWidth, height: h), cursor: .pointingHand)
        }
        let newCodeW = max(0, rightWidth - gutterWidth)
        if newCodeW > 0 {
            addCursorRect(NSRect(x: rightOrigin + gutterWidth, y: 0, width: newCodeW, height: h), cursor: .iBeam)
        }
    }

    func configure(
        row: SideBySideRow,
        oldTokens: [SyntaxToken],
        newTokens: [SyntaxToken],
        fontSize: CGFloat,
        oldSelectionSlice: DiffRowSelectionSlice?,
        newSelectionSlice: DiffRowSelectionSlice?,
        isSelectionEmphasized: Bool,
        oldFindMatches: [CharacterRange],
        newFindMatches: [CharacterRange],
        activeOldFindMatch: CharacterRange?,
        activeNewFindMatch: CharacterRange?,
        horizontalScrollOffset: CGFloat,
        onAddComment: @escaping (DiffSide, Int, String) -> Void
    ) {
        self.onAddComment = onAddComment

        let rowChanged = self.row != row
        let fontChanged = self.fontSize != fontSize
        let tokensChanged = self.oldTokens != oldTokens || self.newTokens != newTokens
        let selectionChanged = self.oldSelectionSlice != oldSelectionSlice
            || self.newSelectionSlice != newSelectionSlice
            || self.isSelectionEmphasized != isSelectionEmphasized
        let findChanged = self.oldFindMatches != oldFindMatches
            || self.newFindMatches != newFindMatches
            || self.activeOldFindMatch != activeOldFindMatch
            || self.activeNewFindMatch != activeNewFindMatch
        let offsetChanged = abs(self.horizontalScrollOffset - horizontalScrollOffset) > 0.01
            || (horizontalScrollOffset == 0 && self.horizontalScrollOffset != 0)

        if rowChanged {
            self.row = row
            if self.hoveredGutterSide != nil {
                HoverWordBroadcaster.shared.clearHoveredGutter(ifRow: self)
                self.hoveredGutterSide = nil
            }
            let oText = row.oldText ?? ""
            let nText = row.newText ?? ""
            self.oldHasTabs = oText.contains("\t")
            self.newHasTabs = nText.contains("\t")
            self.oldExpanded = oldHasTabs ? TabExpansion.expand(oText) : oText
            self.newExpanded = newHasTabs ? TabExpansion.expand(nText) : nText
            self.hoveredWord = HoverWordBroadcaster.shared.currentWord
            recomputeHoverMatches()
        }
        self.oldTokens = oldTokens
        self.newTokens = newTokens
        self.fontSize = fontSize
        self.oldSelectionSlice = oldSelectionSlice
        self.newSelectionSlice = newSelectionSlice
        self.isSelectionEmphasized = isSelectionEmphasized
        self.oldFindMatches = oldFindMatches
        self.newFindMatches = newFindMatches
        self.activeOldFindMatch = activeOldFindMatch
        self.activeNewFindMatch = activeNewFindMatch
        self.horizontalScrollOffset = horizontalScrollOffset

        if rowChanged || fontChanged || tokensChanged {
            cachedOldCTLine = nil
            cachedNewCTLine = nil
            needsDisplay = true
        } else if selectionChanged || findChanged || offsetChanged {
            needsDisplay = true
        }
        if rowChanged {
            window?.invalidateCursorRects(for: self)
        }
    }

    func setHorizontalScrollOffset(_ offset: CGFloat) {
        guard abs(horizontalScrollOffset - offset) > 0.01 || (offset == 0 && horizontalScrollOffset != 0) else {
            return
        }
        horizontalScrollOffset = offset
        needsDisplay = true
    }

    func updateTokens(oldTokens: [SyntaxToken], newTokens: [SyntaxToken]) {
        guard self.oldTokens != oldTokens || self.newTokens != newTokens else { return }
        self.oldTokens = oldTokens
        self.newTokens = newTokens
        cachedOldCTLine = nil
        cachedNewCTLine = nil
        needsDisplay = true
    }

    func updateSelection(
        oldSlice: DiffRowSelectionSlice?,
        newSlice: DiffRowSelectionSlice?,
        isEmphasized: Bool
    ) {
        guard oldSelectionSlice != oldSlice
            || newSelectionSlice != newSlice
            || isSelectionEmphasized != isEmphasized else { return }
        oldSelectionSlice = oldSlice
        newSelectionSlice = newSlice
        isSelectionEmphasized = isEmphasized
        needsDisplay = true
    }

    func updateFindMatches(
        oldMatches: [CharacterRange],
        newMatches: [CharacterRange],
        activeOld: CharacterRange?,
        activeNew: CharacterRange?
    ) {
        guard oldFindMatches != oldMatches
            || newFindMatches != newMatches
            || activeOldFindMatch != activeOld
            || activeNewFindMatch != activeNew else { return }
        oldFindMatches = oldMatches
        newFindMatches = newMatches
        activeOldFindMatch = activeOld
        activeNewFindMatch = activeNew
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

    func gutterSide(atWindowPoint windowPoint: NSPoint) -> DiffSide? {
        guard let row else { return nil }
        let p = convert(windowPoint, from: nil)
        guard p.y >= 0 && p.y <= bounds.height else { return nil }
        let cardLeft = kCardHorizontalInset
        let cardWidth = max(0, bounds.width - kCardHorizontalInset * 2)
        let localX = p.x - cardLeft
        let halfW = floor(cardWidth / 2.0)

        if localX >= 0 && localX < gutterWidth, row.oldLineNumber != nil {
            return .old
        }
        if localX > halfW && localX < halfW + 1 + gutterWidth, row.newLineNumber != nil {
            return .new
        }
        return nil
    }

    func setHoveredGutterSide(_ side: DiffSide?) {
        guard hoveredGutterSide != side else { return }
        let previous = hoveredGutterSide
        hoveredGutterSide = side
        // Only invalidate the specific gutter rect(s) — zero CoreText code redraw!
        if let previous {
            setNeedsDisplay(gutterRect(for: previous))
        }
        if let side {
            setNeedsDisplay(gutterRect(for: side))
        }
    }

    private func gutterRect(for side: DiffSide) -> NSRect {
        let cardLeft = kCardHorizontalInset
        let cardWidth = max(0, bounds.width - kCardHorizontalInset * 2)
        let halfW = floor(cardWidth / 2.0)
        let originX = (side == .old) ? cardLeft : (cardLeft + halfW + 1)
        return NSRect(x: originX, y: 0, width: gutterWidth, height: bounds.height)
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

    func columnOffset(forLocalX xInRow: CGFloat, side: DiffSide) -> Int {
        let cardLeft = kCardHorizontalInset
        let cardWidth = max(0, bounds.width - kCardHorizontalInset * 2)
        let halfW = floor(cardWidth / 2.0)
        let codeOriginX = (side == .old)
            ? (cardLeft + gutterWidth + textLeftPadding - horizontalScrollOffset)
            : (cardLeft + halfW + 1 + gutterWidth + textLeftPadding - horizontalScrollOffset)
        let expanded = (side == .old) ? oldExpanded : newExpanded
        let maxLen = (expanded as NSString).length
        guard maxLen > 0 else { return 0 }

        let relX = xInRow - codeOriginX
        if relX <= 0 { return 0 }

        let line: CTLine
        if side == .old {
            if let cached = cachedOldCTLine {
                line = cached
            } else {
                let built = buildCTLine(expanded: oldExpanded, original: row?.oldText ?? "", hasTabs: oldHasTabs, tokens: oldTokens)
                cachedOldCTLine = built
                line = built
            }
        } else {
            if let cached = cachedNewCTLine {
                line = cached
            } else {
                let built = buildCTLine(expanded: newExpanded, original: row?.newText ?? "", hasTabs: newHasTabs, tokens: newTokens)
                cachedNewCTLine = built
                line = built
            }
        }

        let idx = CTLineGetStringIndexForPosition(line, CGPoint(x: relX, y: 0))
        if idx == kCFNotFound {
            let advance = FontMetricsCache.metrics(for: fontSize).advance
            guard advance > 0 else { return maxLen }
            return max(0, min(Int(round(relX / advance)), maxLen))
        }
        return max(0, min(idx, maxLen))
    }

    func characterIndex(forLocalX xInRow: CGFloat, side: DiffSide) -> Int {
        let cardLeft = kCardHorizontalInset
        let cardWidth = max(0, bounds.width - kCardHorizontalInset * 2)
        let halfW = floor(cardWidth / 2.0)
        let codeOriginX = (side == .old)
            ? (cardLeft + gutterWidth + textLeftPadding - horizontalScrollOffset)
            : (cardLeft + halfW + 1 + gutterWidth + textLeftPadding - horizontalScrollOffset)
        let expanded = (side == .old) ? oldExpanded : newExpanded
        let maxLen = (expanded as NSString).length
        guard maxLen > 0 else { return 0 }

        let relX = xInRow - codeOriginX
        if relX <= 0 { return 0 }

        let line: CTLine
        if side == .old {
            if let cached = cachedOldCTLine {
                line = cached
            } else {
                let built = buildCTLine(expanded: oldExpanded, original: row?.oldText ?? "", hasTabs: oldHasTabs, tokens: oldTokens)
                cachedOldCTLine = built
                line = built
            }
        } else {
            if let cached = cachedNewCTLine {
                line = cached
            } else {
                let built = buildCTLine(expanded: newExpanded, original: row?.newText ?? "", hasTabs: newHasTabs, tokens: newTokens)
                cachedNewCTLine = built
                line = built
            }
        }

        let idx = CTLineGetStringIndexForPosition(line, CGPoint(x: relX, y: 0))
        if idx == kCFNotFound {
            let advance = FontMetricsCache.metrics(for: fontSize).advance
            guard advance > 0 else { return maxLen - 1 }
            return max(0, min(Int(floor(relX / advance)), maxLen - 1))
        }
        // CTLineGetStringIndexForPosition rounds to the nearest caret boundary;
        // step back 1 when the caret boundary lies to the right of relX so we return the hit character.
        var charIdx = idx
        if charIdx > 0 && CTLineGetOffsetForStringIndex(line, charIdx, nil) > relX {
            charIdx -= 1
        }
        return max(0, min(charIdx, maxLen - 1))
    }

    /// Returns the UTF-16 character index directly under `xInRow`, or `nil` if `xInRow`
    /// falls outside the rendered text bounds (e.g. empty space past the end of the line).
    func hitCharacterIndex(forLocalX xInRow: CGFloat, side: DiffSide) -> Int? {
        let cardLeft = kCardHorizontalInset
        let cardWidth = max(0, bounds.width - kCardHorizontalInset * 2)
        let halfW = floor(cardWidth / 2.0)
        let codeOriginX = (side == .old)
            ? (cardLeft + gutterWidth + textLeftPadding - horizontalScrollOffset)
            : (cardLeft + halfW + 1 + gutterWidth + textLeftPadding - horizontalScrollOffset)
        let expanded = (side == .old) ? oldExpanded : newExpanded
        let maxLen = (expanded as NSString).length
        guard maxLen > 0 else { return nil }

        let relX = xInRow - codeOriginX
        guard relX >= 0 else { return nil }

        let line: CTLine
        if side == .old {
            if let cached = cachedOldCTLine {
                line = cached
            } else {
                let built = buildCTLine(expanded: oldExpanded, original: row?.oldText ?? "", hasTabs: oldHasTabs, tokens: oldTokens)
                cachedOldCTLine = built
                line = built
            }
        } else {
            if let cached = cachedNewCTLine {
                line = cached
            } else {
                let built = buildCTLine(expanded: newExpanded, original: row?.newText ?? "", hasTabs: newHasTabs, tokens: newTokens)
                cachedNewCTLine = built
                line = built
            }
        }

        let lineWidth = CTLineGetOffsetForStringIndex(line, maxLen, nil)
        guard relX < lineWidth else { return nil }

        let idx = CTLineGetStringIndexForPosition(line, CGPoint(x: relX, y: 0))
        if idx == kCFNotFound {
            let advance = FontMetricsCache.metrics(for: fontSize).advance
            guard advance > 0 else { return nil }
            let col = Int(floor(relX / advance))
            return (col >= 0 && col < maxLen) ? col : nil
        }
        var charIdx = idx
        if charIdx > 0 && CTLineGetOffsetForStringIndex(line, charIdx, nil) > relX {
            charIdx -= 1
        }
        guard charIdx >= 0 && charIdx < maxLen else { return nil }
        return charIdx
    }

    func wordAtWindowPoint(_ windowPoint: NSPoint) -> String? {
        let p = convert(windowPoint, from: nil)
        let cardLeft = kCardHorizontalInset
        let cardWidth = max(0, bounds.width - kCardHorizontalInset * 2)
        let localX = p.x - cardLeft
        guard localX >= 0 && localX <= cardWidth else { return nil }
        let halfW = floor(cardWidth / 2.0)

        if localX < halfW {
            guard localX >= gutterWidth else { return nil }
            guard let col = hitCharacterIndex(forLocalX: p.x, side: .old) else { return nil }
            return WordMatcher.word(atUTF16Offset: col, in: oldExpanded)
        } else if localX >= halfW + 1.0 {
            guard localX >= halfW + 1.0 + gutterWidth else { return nil }
            guard let col = hitCharacterIndex(forLocalX: p.x, side: .new) else { return nil }
            return WordMatcher.word(atUTF16Offset: col, in: newExpanded)
        } else {
            return nil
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
        return TabExpansion.expandedOffset(forOriginalOffset: originalOffset, in: original)
    }

    private func buildCTLine(expanded: String, original: String, hasTabs: Bool, tokens: [SyntaxToken]) -> CTLine {
        let t0 = CFAbsoluteTimeGetCurrent()
        let baseAttrs = FontMetricsCache.metrics(for: fontSize).baseCodeAttrs
        let attributed = NSMutableAttributedString(
            string: expanded,
            attributes: baseAttrs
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
        let oldBg = UDiffTheme.paneBackground(for: row.kind, side: .old)
        let newBg = UDiffTheme.paneBackground(for: row.kind, side: .new)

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
            isGutterHovered: hoveredGutterSide == .old && row.oldLineNumber != nil,
            originalText: row.oldText,
            expandedText: oldExpanded,
            hasTabs: oldHasTabs,
            intraline: row.oldHighlights,
            intralineColor: UDiffTheme.deletedIntralineBg,
            selectionSlice: oldSelectionSlice,
            hoverMatches: oldHoverMatches,
            findMatches: oldFindMatches,
            activeFindMatch: activeOldFindMatch,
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
            isGutterHovered: hoveredGutterSide == .new && row.newLineNumber != nil,
            originalText: row.newText,
            expandedText: newExpanded,
            hasTabs: newHasTabs,
            intraline: row.newHighlights,
            intralineColor: UDiffTheme.addedIntralineBg,
            selectionSlice: newSelectionSlice,
            hoverMatches: newHoverMatches,
            findMatches: newFindMatches,
            activeFindMatch: activeNewFindMatch,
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

    private func xOffset(forColumn col: Int, ctLine: CTLine?, metrics: FontMetricsCache.Metrics) -> CGFloat {
        if let ctLine {
            return CTLineGetOffsetForStringIndex(ctLine, col, nil)
        }
        return CGFloat(col) * metrics.advance
    }

    private func drawPane(
        ctx: CGContext,
        originX: CGFloat,
        paneWidth: CGFloat,
        height: CGFloat,
        lineNumber: Int?,
        isGutterHovered: Bool,
        originalText: String?,
        expandedText: String,
        hasTabs: Bool,
        intraline: [CharacterRange],
        intralineColor: NSColor,
        selectionSlice: DiffRowSelectionSlice?,
        hoverMatches: [CharacterRange],
        findMatches: [CharacterRange],
        activeFindMatch: CharacterRange?,
        ctLine: () -> CTLine,
        metrics: FontMetricsCache.Metrics
    ) {
        // Line number & hover "+" Add Comment button in gutter
        if let ln = lineNumber {
            let numStr = String(ln) as NSString
            let numAttrs = metrics.gutterAttrs
            let numSize = numStr.size(withAttributes: numAttrs)
            let numX = originX + gutterWidth - 6 - numSize.width
            let numY = floor((height - numSize.height) / 2.0)

            if isGutterHovered {
                // Subtle accent wash on hovered gutter
                ctx.setFillColor(NSColor.controlAccentColor.withAlphaComponent(0.11).cgColor)
                ctx.fill(CGRect(x: originX, y: 0, width: gutterWidth, height: height))

                let btnSize = min(15.0, max(12.0, height - 3.0))
                let btnY = floor((height - btnSize) / 2.0)
                let leftBtnX = originX + 4.0
                let fitsAlongsideNumber = (leftBtnX + btnSize + 3.0) <= numX
                let btnX = fitsAlongsideNumber ? leftBtnX : floor(originX + (gutterWidth - btnSize) / 2.0)
                let btnRect = CGRect(x: btnX, y: btnY, width: btnSize, height: btnSize)

                // Accent rounded-square button
                let btnPath = CGPath(roundedRect: btnRect, cornerWidth: 3.5, cornerHeight: 3.5, transform: nil)
                ctx.setFillColor(NSColor.controlAccentColor.cgColor)
                ctx.addPath(btnPath)
                ctx.fillPath()

                // Crisp white "+" glyph drawn via CoreGraphics (zero NSButton/SwiftUI overhead)
                let cx = btnRect.midX
                let cy = btnRect.midY
                let arm = floor(btnSize * 0.27) + 0.5
                ctx.saveGState()
                ctx.setStrokeColor(NSColor.white.cgColor)
                ctx.setLineWidth(1.5)
                ctx.setLineCap(.round)
                ctx.move(to: CGPoint(x: cx - arm, y: cy))
                ctx.addLine(to: CGPoint(x: cx + arm, y: cy))
                ctx.move(to: CGPoint(x: cx, y: cy - arm))
                ctx.addLine(to: CGPoint(x: cx, y: cy + arm))
                ctx.strokePath()
                ctx.restoreGState()

                if fitsAlongsideNumber {
                    numStr.draw(at: NSPoint(x: numX, y: numY), withAttributes: numAttrs)
                }
            } else {
                numStr.draw(at: NSPoint(x: numX, y: numY), withAttributes: numAttrs)
            }
        }

        guard let originalText else {
            if horizontalScrollOffset > 0.5 {
                ctx.setFillColor(NSColor.separatorColor.withAlphaComponent(0.35).cgColor)
                ctx.fill(CGRect(x: originX + gutterWidth, y: 0, width: 1, height: height))
            }
            return
        }
        let hasText = !expandedText.isEmpty
        guard hasText || selectionSlice != nil else {
            if horizontalScrollOffset > 0.5 {
                ctx.setFillColor(NSColor.separatorColor.withAlphaComponent(0.35).cgColor)
                ctx.fill(CGRect(x: originX + gutterWidth, y: 0, width: 1, height: height))
            }
            return
        }

        let codeOriginX = originX + gutterWidth + textLeftPadding - horizontalScrollOffset
        let codeClipRect = CGRect(x: originX + gutterWidth, y: 0, width: max(0, paneWidth - gutterWidth), height: height)

        ctx.saveGState()
        ctx.clip(to: codeClipRect)

        let line: CTLine? = hasText ? ctLine() : nil

        // 1. Intra-line highlights
        if hasText, !intraline.isEmpty {
            ctx.setFillColor(intralineColor.cgColor)
            for range in intraline {
                let s = expandedOffset(for: range.location, original: originalText, hasTabs: hasTabs)
                let e = expandedOffset(for: range.end, original: originalText, hasTabs: hasTabs)
                let x1 = codeOriginX + xOffset(forColumn: s, ctLine: line, metrics: metrics)
                let x2 = codeOriginX + xOffset(forColumn: e, ctLine: line, metrics: metrics)
                let rw = max(0, x2 - x1)
                if rw > 0 {
                    let rect = CGRect(x: x1, y: 1, width: rw, height: max(1, height - 2))
                    ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 2, cornerHeight: 2, transform: nil))
                    ctx.fillPath()
                }
            }
        }

        // 2. Text selection highlight
        if let slice = selectionSlice {
            let x1 = codeOriginX + xOffset(forColumn: slice.range.location, ctLine: line, metrics: metrics)
            let x2: CGFloat
            if slice.extendsToLineEnd {
                x2 = max(
                    codeOriginX + xOffset(forColumn: slice.range.end, ctLine: line, metrics: metrics) + metrics.advance,
                    originX + paneWidth
                )
            } else {
                x2 = codeOriginX + xOffset(forColumn: slice.range.end, ctLine: line, metrics: metrics)
            }
            let rw = max(0, x2 - x1)
            if rw > 0 {
                let selColor = isSelectionEmphasized
                    ? UDiffTheme.textSelectionBg
                    : UDiffTheme.unemphasizedTextSelectionBg
                ctx.setFillColor(selColor.cgColor)
                ctx.fill(CGRect(x: x1, y: 0, width: rw, height: height))
            }
        }

        // 3. Hovered word pills
        if hasText, !hoverMatches.isEmpty {
            ctx.setFillColor(UDiffTheme.hoveredWordBg.cgColor)
            ctx.setStrokeColor(UDiffTheme.hoveredWordBorder.cgColor)
            ctx.setLineWidth(0.75)
            for match in hoverMatches {
                let x1 = codeOriginX + xOffset(forColumn: match.location, ctLine: line, metrics: metrics)
                let x2 = codeOriginX + xOffset(forColumn: match.end, ctLine: line, metrics: metrics)
                let rw = max(0, x2 - x1)
                let rect = CGRect(x: x1 - 1, y: 1, width: rw + 2, height: max(1, height - 2))
                ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 3, cornerHeight: 3, transform: nil))
                ctx.drawPath(using: .fillStroke)
            }
        }

        // 4. Find match highlights (regular matches + emphasized active match)
        if hasText, !findMatches.isEmpty {
            for match in findMatches {
                let isActive = (match == activeFindMatch)
                let x1 = codeOriginX + xOffset(forColumn: match.location, ctLine: line, metrics: metrics)
                let x2 = codeOriginX + xOffset(forColumn: match.end, ctLine: line, metrics: metrics)
                let rw = max(0, x2 - x1)
                guard rw > 0 else { continue }
                let rect = CGRect(x: x1 - 0.5, y: 1, width: rw + 1, height: max(1, height - 2))
                ctx.setFillColor((isActive ? UDiffTheme.activeFindMatchBg : UDiffTheme.findMatchBg).cgColor)
                ctx.setStrokeColor((isActive ? UDiffTheme.activeFindMatchBorder : UDiffTheme.findMatchBorder).cgColor)
                ctx.setLineWidth(isActive ? 1.25 : 0.75)
                ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil))
                ctx.drawPath(using: .fillStroke)
            }
        }

        // 5. CoreText line
        if let line {
            ctx.textMatrix = CGAffineTransform(scaleX: 1.0, y: -1.0)
            ctx.textPosition = CGPoint(x: codeOriginX, y: metrics.baselineOffset)
            CTLineDraw(line, ctx)
        }

        ctx.restoreGState()

        // Subtle separator on the right edge of the gutter when code is scrolled horizontally
        if horizontalScrollOffset > 0.5 {
            ctx.setFillColor(NSColor.separatorColor.withAlphaComponent(0.35).cgColor)
            ctx.fill(CGRect(x: originX + gutterWidth, y: 0, width: 1, height: height))
        }
    }
}

// MARK: - SwiftUI File Header & Collapsed Divider Views (Recycled inside NSTableView)

private struct FileHeaderRowView: View {
    let file: FileDiff
    let imageMode: ImageDiffMode
    let onSelectImageMode: (ImageDiffMode) -> Void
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

            Text(file.typeBadgeLabel)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.secondary.opacity(0.12), in: Capsule())

            Spacer()

            if file.isImage {
                Picker("Image diff mode", selection: Binding(
                    get: { imageMode },
                    set: { onSelectImageMode($0) }
                )) {
                    ForEach(ImageDiffMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            } else {
                HStack(spacing: 6) {
                    Text("+\(file.addedCount)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.green)
                    Text("-\(file.deletedCount)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.red)
                }

                if file.hasFullSource || (file.status == .deleted && !file.rows.isEmpty) {
                    Divider().frame(height: 13)
                    Button("Expand All", action: onExpandAll)
                        .buttonStyle(.borderless)
                        .font(.system(size: 11))

                    Button("Collapse", action: onCollapseAll)
                        .buttonStyle(.borderless)
                        .font(.system(size: 11))
                }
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
    var isDeletedFile: Bool = false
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
                    let countLabel = "\(divider.hiddenLineCount) hidden line\(divider.hiddenLineCount == 1 ? "" : "s")"
                    Text(isDeletedFile ? "File deleted · \(countLabel)" : countLabel)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)

                    TableDividerButton(
                        icon: "arrow.up.and.down",
                        label: "+all",
                        help: isDeletedFile ? "Show full deleted file" : "Expand entire unchanged section",
                        action: onExpandAll
                    )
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

// MARK: - Inline Comment Row Container (pixel-aligned inside file card left or right pane)

private final class InlineCommentRowCellView: NSView {
    private var side: DiffSide = .new
    private var contentView: NSView?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    func configure(side: DiffSide, contentView: NSView) {
        self.side = side
        if self.contentView !== contentView {
            self.contentView?.removeFromSuperview()
            self.contentView = contentView
            addSubview(contentView)
        }
        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        guard let contentView else { return }
        let cardLeft = kCardHorizontalInset
        let cardWidth = max(0, bounds.width - kCardHorizontalInset * 2)
        let halfW = floor(cardWidth / 2.0)
        if side == .old {
            contentView.frame = NSRect(
                x: cardLeft + 1,
                y: 0,
                width: max(0, halfW - 1),
                height: bounds.height
            )
        } else {
            contentView.frame = NSRect(
                x: cardLeft + halfW + 1,
                y: 0,
                width: max(0, cardWidth - halfW - 2),
                height: bounds.height
            )
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let h = bounds.height
        let cardLeft = kCardHorizontalInset
        let cardWidth = max(0, bounds.width - kCardHorizontalInset * 2)
        let halfW = floor(cardWidth / 2.0)

        // Outer canvas margins
        ctx.setFillColor(UDiffTheme.canvasBg.cgColor)
        ctx.fill(bounds)

        // File card interior background
        let cardRect = CGRect(x: cardLeft, y: 0, width: cardWidth, height: h)
        ctx.setFillColor(NSColor.textBackgroundColor.cgColor)
        ctx.fill(cardRect)

        // Continue the gutter strip on the opposite (non-commented) pane so the grid stays unbroken
        let gutterBg = NSColor.controlBackgroundColor.withAlphaComponent(0.35).cgColor
        ctx.setFillColor(gutterBg)
        if side == .old {
            ctx.fill(CGRect(x: cardLeft + halfW + 1, y: 0, width: kCodeGutterWidth, height: h))
        } else {
            ctx.fill(CGRect(x: cardLeft, y: 0, width: kCodeGutterWidth, height: h))
        }

        // Center 1px vertical divider
        ctx.setFillColor(NSColor.separatorColor.withAlphaComponent(0.6).cgColor)
        ctx.fill(CGRect(x: cardLeft + halfW, y: 0, width: 1, height: h))

        // Left & right 1px file card borders (unbroken)
        ctx.setFillColor(UDiffTheme.cardBorder.cgColor)
        ctx.fill(CGRect(x: cardLeft, y: 0, width: 1, height: h))
        ctx.fill(CGRect(x: cardLeft + cardWidth - 1, y: 0, width: 1, height: h))
    }
}

// MARK: - Inline Comment SwiftUI Subviews (mounted only on commented lines)

private struct InlineCommentCardView: View {
    let comment: ReviewComment
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "text.bubble.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(Color.accentColor)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text("\(comment.side == .old ? "Old" : "New") line \(comment.lineNumber)")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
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

                MarkdownCommentBodyView(bodyText: comment.body)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(nsColor: .controlBackgroundColor).opacity(0.65),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(Color.accentColor.opacity(0.32), lineWidth: 1)
        )
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }
}

private struct InlineCommentFormView: View {
    let headerText: String
    let saveButtonTitle: String
    @Binding var text: String
    let onCancel: () -> Void
    let onSave: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(headerText)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("⌘↩ to save")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }

            MarkdownCommentEditor(
                text: $text,
                onSave: {
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        onSave()
                    }
                },
                onCancel: onCancel
            )
            .frame(minHeight: 74, maxHeight: 96)
            .padding(2)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
            )

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel", action: onCancel)
                    .controlSize(.small)
                Button(saveButtonTitle, action: onSave)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            Color(nsColor: .controlBackgroundColor).opacity(0.75),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(Color.accentColor.opacity(0.45), lineWidth: 1)
        )
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }
}

private struct InlineCommentComposerView: View {
    let target: CommentTarget
    @Bindable var session: DiffSession

    var body: some View {
        InlineCommentFormView(
            headerText: "Comment on \(target.side == .old ? "old" : "new") line \(target.lineNumber)",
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
            headerText: "Edit comment on \(comment.side == .old ? "old" : "new") line \(comment.lineNumber)",
            saveButtonTitle: "Save",
            text: $session.editingCommentDraftText,
            onCancel: { session.cancelEditingComment() },
            onSave: { session.saveEditedComment() }
        )
    }
}
