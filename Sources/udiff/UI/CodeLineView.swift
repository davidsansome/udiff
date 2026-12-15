import AppKit
import CoreText
import SwiftUI
import UDiffCore

/// Broadcasts hovered word changes directly to mounted `CodeLineNSView`s using a SINGLE
/// window-level mouseMoved monitor — zero per-row `NSTrackingArea` allocations during scrolling
/// and zero SwiftUI re-renders on mouse movement.
@MainActor
final class HoverWordBroadcaster {
    static let shared = HoverWordBroadcaster()

    private var state = WordHighlightState()
    var currentWord: String? { state.activeWord }
    var isPinned: Bool { state.isPinned }
    private weak var hoveredGutterRow: CodeRowCellView?
    private var hoveredGutterSide: DiffSide?
    private let views = NSHashTable<CodeLineNSView>.weakObjects()
    private let rowViews = NSHashTable<CodeRowCellView>.weakObjects()
    private var monitorInstalled = false

    private init() {}

    func register(_ view: CodeLineNSView) {
        views.add(view)
        installMonitorIfNeeded()
    }

    func unregister(_ view: CodeLineNSView) {
        views.remove(view)
    }

    func registerRow(_ view: CodeRowCellView) {
        rowViews.add(view)
        installMonitorIfNeeded()
    }

    func unregisterRow(_ view: CodeRowCellView) {
        rowViews.remove(view)
        if hoveredGutterRow === view {
            hoveredGutterRow = nil
            hoveredGutterSide = nil
        }
    }

    private func installMonitorIfNeeded() {
        guard !monitorInstalled else { return }
        monitorInstalled = true

        NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .mouseExited]) { [weak self] event in
            guard let self else { return event }
            if event.type == .mouseExited {
                self.setHoveredGutter(row: nil, side: nil)
                self.setHoveredWord(nil)
                return event
            }
            guard let window = event.window else {
                self.setHoveredGutter(row: nil, side: nil)
                self.setHoveredWord(nil)
                return event
            }
            self.updateHoveredWord(atWindowPoint: event.locationInWindow, in: window)
            return event
        }
    }

    func refreshHoveredWord(in window: NSWindow?) {
        guard let window else { return }
        updateHoveredWord(atWindowPoint: window.mouseLocationOutsideOfEventStream, in: window)
    }

    var hasHoveredGutter: Bool { hoveredGutterRow != nil }

    func clearHoveredGutter() {
        setHoveredGutter(row: nil, side: nil)
    }

    func clearHoveredGutter(ifRow row: CodeRowCellView) {
        if hoveredGutterRow === row {
            setHoveredGutter(row: nil, side: nil)
        }
    }

    private func updateHoveredWord(atWindowPoint loc: NSPoint, in window: NSWindow) {
        guard let contentView = window.contentView else {
            setHoveredGutter(row: nil, side: nil)
            setHoveredWord(nil)
            return
        }
        let hitView = contentView.hitTest(loc)
        if let hitRow = hitView as? CodeRowCellView {
            let gutterSide = hitRow.gutterSide(atWindowPoint: loc)
            setHoveredGutter(row: gutterSide != nil ? hitRow : nil, side: gutterSide)
            if gutterSide != nil {
                setHoveredWord(nil)
            } else {
                setHoveredWord(hitRow.wordAtWindowPoint(loc))
            }
        } else if let hit = hitView as? CodeLineNSView {
            setHoveredGutter(row: nil, side: nil)
            setHoveredWord(hit.wordAtWindowPoint(loc))
        } else {
            setHoveredGutter(row: nil, side: nil)
            setHoveredWord(nil)
        }
    }

    private func setHoveredGutter(row: CodeRowCellView?, side: DiffSide?) {
        guard hoveredGutterRow !== row || hoveredGutterSide != side else { return }
        let previousRow = hoveredGutterRow
        hoveredGutterRow = row
        hoveredGutterSide = side
        if previousRow !== row {
            previousRow?.setHoveredGutterSide(nil)
        }
        row?.setHoveredGutterSide(side)
    }

    func setHoveredWord(_ word: String?) {
        let previous = state.activeWord
        guard state.setHoveredWord(word) else { return }
        broadcast(state.activeWord, previousWord: previous)
    }

    func pinWord(_ word: String) {
        let previous = state.activeWord
        guard state.clickWord(word) else { return }
        broadcast(state.activeWord, previousWord: previous)
    }

    func unpinWord(clearHover: Bool = true) {
        let previous = state.activeWord
        guard state.unpin(clearHover: clearHover) else { return }
        broadcast(state.activeWord, previousWord: previous)
    }

    func clearAll() {
        let previous = state.activeWord
        guard state.clearAll() else { return }
        broadcast(state.activeWord, previousWord: previous)
    }

    private func broadcast(_ word: String?, previousWord: String?) {
        for view in views.allObjects {
            view.applyHoveredWord(word, previousWord: previousWord)
        }
        for rowView in rowViews.allObjects {
            rowView.applyHoveredWord(word)
        }
    }
}

/// Cached font & CoreText metrics (avoids measuring on every draw or scroll frame).
@MainActor
enum FontMetricsCache {
    struct Metrics {
        let font: NSFont
        let gutterFont: NSFont
        let gutterAttrs: [NSAttributedString.Key: Any]
        let baseCodeAttrs: [NSAttributedString.Key: Any]
        let advance: CGFloat
        let lineHeight: CGFloat
        let baselineOffset: CGFloat
    }

    private static var cache: [CGFloat: Metrics] = [:]

    static func metrics(for fontSize: CGFloat) -> Metrics {
        if let hit = cache[fontSize] { return hit }
        let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let gutterFont = NSFont.monospacedSystemFont(ofSize: max(9, fontSize - 1.5), weight: .regular)
        let gutterAttrs: [NSAttributedString.Key: Any] = [
            .font: gutterFont,
            .foregroundColor: NSColor.tertiaryLabelColor
        ]
        let baseCodeAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UDiffTheme.codeText
        ]
        let advance = ("M" as NSString).size(withAttributes: [.font: font]).width
        let lineHeight = ceil(fontSize * 1.55)
        let ascent = CTFontGetAscent(font as CTFont)
        let descent = CTFontGetDescent(font as CTFont)
        let textHeight = ascent + descent
        // Distance from top of flipped view to baseline
        let baselineOffset = floor((lineHeight - textHeight) / 2.0 + ascent)
        let entry = Metrics(
            font: font,
            gutterFont: gutterFont,
            gutterAttrs: gutterAttrs,
            baseCodeAttrs: baseCodeAttrs,
            advance: advance,
            lineHeight: lineHeight,
            baselineOffset: baselineOffset
        )
        cache[fontSize] = entry
        return entry
    }
}

/// Lightweight native AppKit view for rendering a single monospaced code line with:
/// - Cached CoreText `CTLine` for 120fps scrolling (zero `NSLayoutManager` allocations)
/// - Intra-line diff background highlights
/// - Zero-tracking-area, zero-SwiftUI-overhead mouse-over word highlighting
struct CodeLineView: NSViewRepresentable, Equatable {
    let text: String
    let tokens: [SyntaxToken]
    let intralineHighlights: [CharacterRange]
    let intralineColor: NSColor
    let fontSize: CGFloat

    nonisolated static func == (lhs: CodeLineView, rhs: CodeLineView) -> Bool {
        lhs.text == rhs.text
            && lhs.tokens == rhs.tokens
            && lhs.intralineHighlights == rhs.intralineHighlights
            && lhs.fontSize == rhs.fontSize
    }

    func makeNSView(context: Context) -> CodeLineNSView {
        let t0 = CFAbsoluteTimeGetCurrent()
        let view = CodeLineNSView()
        view.clipsToBounds = true
        ScrollProfiler.shared.recordMakeNSView((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        return view
    }

    func updateNSView(_ nsView: CodeLineNSView, context: Context) {
        let t0 = CFAbsoluteTimeGetCurrent()
        nsView.configure(
            text: text,
            tokens: tokens,
            intralineHighlights: intralineHighlights,
            intralineColor: intralineColor,
            fontSize: fontSize
        )
        ScrollProfiler.shared.recordUpdateNSView((CFAbsoluteTimeGetCurrent() - t0) * 1000)
    }
}

final class CodeLineNSView: NSView {
    private var text: String = ""
    private var expandedText: String = ""
    private var hasTabs: Bool = false
    private var tokens: [SyntaxToken] = []
    private var intralineHighlights: [CharacterRange] = []
    private var intralineColor: NSColor = .clear
    private var hoveredWord: String?
    private var hoveredMatches: [CharacterRange] = []
    private var fontSize: CGFloat = 11.0

    // Cached CoreText line (much faster than NSAttributedString.draw / NSLayoutManager)
    private var cachedCTLine: CTLine?
    private var cachedAppearanceName: NSAppearance.Name?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override var intrinsicContentSize: NSSize {
        let m = FontMetricsCache.metrics(for: fontSize)
        return NSSize(width: NSView.noIntrinsicMetric, height: m.lineHeight)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            HoverWordBroadcaster.shared.register(self)
            let current = HoverWordBroadcaster.shared.currentWord
            if hoveredWord != current {
                applyHoveredWord(current, previousWord: hoveredWord)
            }
        } else {
            HoverWordBroadcaster.shared.unregister(self)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        cachedCTLine = nil
        needsDisplay = true
    }

    func configure(
        text: String,
        tokens: [SyntaxToken],
        intralineHighlights: [CharacterRange],
        intralineColor: NSColor,
        fontSize: CGFloat
    ) {
        let textChanged = self.text != text
        let tokensChanged = self.tokens != tokens
        let fontChanged = self.fontSize != fontSize
        let intralineChanged = self.intralineHighlights != intralineHighlights

        guard textChanged || tokensChanged || fontChanged || intralineChanged else { return }

        if textChanged {
            self.text = text
            self.hasTabs = text.contains("\t")
            self.expandedText = hasTabs ? text.replacingOccurrences(of: "\t", with: "    ") : text
            self.hoveredWord = HoverWordBroadcaster.shared.currentWord
            if let word = hoveredWord, expandedText.contains(word) {
                self.hoveredMatches = WordMatcher.occurrences(of: word, in: expandedText)
            } else {
                self.hoveredMatches = []
            }
        }
        self.tokens = tokens
        self.intralineHighlights = intralineHighlights
        self.intralineColor = intralineColor
        self.fontSize = fontSize

        if textChanged || tokensChanged || fontChanged {
            self.cachedCTLine = nil
        }
        if fontChanged {
            invalidateIntrinsicContentSize()
        }
        needsDisplay = true
    }

    func wordAtWindowPoint(_ windowPoint: NSPoint) -> String? {
        let point = convert(windowPoint, from: nil)
        let xOffset = point.x - 4.0
        let advance = FontMetricsCache.metrics(for: fontSize).advance
        guard xOffset >= 0, advance > 0 else { return nil }
        let col = Int(floor(xOffset / advance))
        return WordMatcher.word(atUTF16Offset: col, in: expandedText)
    }

    func applyHoveredWord(_ word: String?, previousWord: String?) {
        self.hoveredWord = word
        let hadMatches = !hoveredMatches.isEmpty

        if let word, !word.isEmpty, expandedText.contains(word) {
            hoveredMatches = WordMatcher.occurrences(of: word, in: expandedText)
        } else {
            hoveredMatches = []
        }

        if hadMatches || !hoveredMatches.isEmpty {
            needsDisplay = true
        }
    }

    private func expandedOffset(for originalOffset: Int) -> Int {
        guard hasTabs else { return originalOffset }
        let units = Array(text.utf16)
        let clamped = max(0, min(originalOffset, units.count))
        var extra = 0
        for i in 0..<clamped where units[i] == 9 { // '\t'
            extra += 3
        }
        return clamped + extra
    }

    private func ensureCTLine() -> CTLine {
        let currentAppearance = effectiveAppearance.name
        if let cachedCTLine, cachedAppearanceName == currentAppearance {
            return cachedCTLine
        }
        let t0 = CFAbsoluteTimeGetCurrent()

        let font = FontMetricsCache.metrics(for: fontSize).font
        let attributed = NSMutableAttributedString(
            string: expandedText,
            attributes: [
                .font: font,
                .foregroundColor: UDiffTheme.codeText
            ]
        )

        let maxLen = (expandedText as NSString).length
        for token in tokens {
            let start = expandedOffset(for: token.range.location)
            let end = expandedOffset(for: token.range.end)
            let clampedStart = max(0, min(start, maxLen))
            let clampedEnd = max(clampedStart, min(end, maxLen))
            let len = clampedEnd - clampedStart
            if len > 0 {
                attributed.addAttribute(
                    .foregroundColor,
                    value: UDiffTheme.syntaxColor(for: token.capture),
                    range: NSRange(location: clampedStart, length: len)
                )
            }
        }

        let ctLine = CTLineCreateWithAttributedString(attributed)
        cachedCTLine = ctLine
        cachedAppearanceName = currentAppearance
        ScrollProfiler.shared.recordCTLine((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        return ctLine
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !expandedText.isEmpty, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let t0 = CFAbsoluteTimeGetCurrent()

        let leftPadding: CGFloat = 4.0
        let m = FontMetricsCache.metrics(for: fontSize)
        let advance = m.advance
        let lineHeight = bounds.height

        // 1. Intra-line diff highlight backgrounds
        if !intralineHighlights.isEmpty {
            ctx.setFillColor(intralineColor.cgColor)
            for range in intralineHighlights {
                let start = expandedOffset(for: range.location)
                let end = expandedOffset(for: range.end)
                let x = leftPadding + CGFloat(start) * advance
                let w = CGFloat(max(0, end - start)) * advance
                if w > 0 {
                    let rect = CGRect(x: x, y: 1, width: w, height: max(1, lineHeight - 2))
                    let path = CGPath(roundedRect: rect, cornerWidth: 2, cornerHeight: 2, transform: nil)
                    ctx.addPath(path)
                    ctx.fillPath()
                }
            }
        }

        // 2. Hovered-word highlight pills
        if !hoveredMatches.isEmpty {
            ctx.setFillColor(UDiffTheme.hoveredWordBg.cgColor)
            ctx.setStrokeColor(UDiffTheme.hoveredWordBorder.cgColor)
            ctx.setLineWidth(0.75)
            for match in hoveredMatches {
                let x = leftPadding + CGFloat(match.location) * advance
                let w = CGFloat(match.length) * advance
                let rect = CGRect(x: x - 1, y: 1, width: w + 2, height: max(1, lineHeight - 2))
                let path = CGPath(roundedRect: rect, cornerWidth: 3, cornerHeight: 3, transform: nil)
                ctx.addPath(path)
                ctx.drawPath(using: .fillStroke)
            }
        }

        // 3. Draw cached CoreText CTLine directly into CGContext (zero NSLayoutManager overhead)
        let ctLine = ensureCTLine()
        ctx.saveGState()
        // NSView is flipped (y increases downward); flip text matrix so CoreText draws upright
        ctx.textMatrix = CGAffineTransform(scaleX: 1.0, y: -1.0)
        ctx.textPosition = CGPoint(x: leftPadding, y: m.baselineOffset)
        CTLineDraw(ctLine, ctx)
        ctx.restoreGState()
        ScrollProfiler.shared.recordDraw((CFAbsoluteTimeGetCurrent() - t0) * 1000)
    }
}
