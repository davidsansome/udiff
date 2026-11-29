import AppKit
import SwiftUI
import UDiffCore

/// Broadcasts hovered word changes directly to mounted `CodeLineNSView`s without triggering
/// any SwiftUI view-tree re-evaluation or layout pass.
@MainActor
final class HoverWordBroadcaster {
    static let shared = HoverWordBroadcaster()

    private(set) var currentWord: String?
    private let views = NSHashTable<CodeLineNSView>.weakObjects()

    private init() {}

    func register(_ view: CodeLineNSView) {
        views.add(view)
    }

    func unregister(_ view: CodeLineNSView) {
        views.remove(view)
    }

    func setHoveredWord(_ word: String?) {
        guard currentWord != word else { return }
        let previous = currentWord
        currentWord = word
        for view in views.allObjects {
            view.applyHoveredWord(word, previousWord: previous)
        }
    }
}

/// Cached font & monospaced character advance metrics (avoids measuring on every mouseMoved/draw).
@MainActor
private enum FontMetricsCache {
    private static var cache: [CGFloat: (font: NSFont, advance: CGFloat, lineHeight: CGFloat)] = [:]

    static func metrics(for fontSize: CGFloat) -> (font: NSFont, advance: CGFloat, lineHeight: CGFloat) {
        if let hit = cache[fontSize] { return hit }
        let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let advance = ("M" as NSString).size(withAttributes: [.font: font]).width
        let lineHeight = ceil(fontSize * 1.55)
        let entry = (font, advance, lineHeight)
        cache[fontSize] = entry
        return entry
    }
}

/// Lightweight native AppKit view for rendering a single monospaced code line with:
/// - Cached Tree-sitter syntax-highlighted `NSAttributedString`
/// - Intra-line diff background highlights
/// - Zero-SwiftUI-overhead mouse-over word highlighting via `HoverWordBroadcaster`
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
        let view = CodeLineNSView()
        view.clipsToBounds = true
        return view
    }

    func updateNSView(_ nsView: CodeLineNSView, context: Context) {
        nsView.configure(
            text: text,
            tokens: tokens,
            intralineHighlights: intralineHighlights,
            intralineColor: intralineColor,
            fontSize: fontSize
        )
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
    private var trackingArea: NSTrackingArea?

    // Cached attributed string for fast drawing
    private var cachedAttributed: NSAttributedString?
    private var cachedTextHeight: CGFloat = 0
    private var cachedAppearanceName: NSAppearance.Name?

    override var isFlipped: Bool { true }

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
        cachedAttributed = nil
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
            if let word = hoveredWord {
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
            self.cachedAttributed = nil
        }
        if fontChanged {
            invalidateIntrinsicContentSize()
        }
        needsDisplay = true
    }

    func applyHoveredWord(_ word: String?, previousWord: String?) {
        self.hoveredWord = word
        let hadMatches = !hoveredMatches.isEmpty

        if let word, !word.isEmpty, expandedText.contains(word) {
            hoveredMatches = WordMatcher.occurrences(of: word, in: expandedText)
        } else {
            hoveredMatches = []
        }

        // Only repaint this line if it previously showed or now shows a highlight!
        if hadMatches || !hoveredMatches.isEmpty {
            needsDisplay = true
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        self.trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let xOffset = point.x - 4.0
        let advance = FontMetricsCache.metrics(for: fontSize).advance
        guard xOffset >= 0, advance > 0 else {
            HoverWordBroadcaster.shared.setHoveredWord(nil)
            return
        }
        let col = Int(floor(xOffset / advance))
        let word = WordMatcher.word(atUTF16Offset: col, in: expandedText)
        HoverWordBroadcaster.shared.setHoveredWord(word)
    }

    override func mouseExited(with event: NSEvent) {
        HoverWordBroadcaster.shared.setHoveredWord(nil)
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

    private func ensureAttributedString() -> NSAttributedString {
        let currentAppearance = effectiveAppearance.name
        if let cachedAttributed, cachedAppearanceName == currentAppearance {
            return cachedAttributed
        }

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

        cachedAttributed = attributed
        cachedTextHeight = attributed.size().height
        cachedAppearanceName = currentAppearance
        return attributed
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !expandedText.isEmpty else { return }

        let leftPadding: CGFloat = 4.0
        let advance = FontMetricsCache.metrics(for: fontSize).advance
        let lineHeight = bounds.height

        // 1. Draw intra-line diff highlight backgrounds
        if !intralineHighlights.isEmpty {
            intralineColor.setFill()
            for range in intralineHighlights {
                let start = expandedOffset(for: range.location)
                let end = expandedOffset(for: range.end)
                let x = leftPadding + CGFloat(start) * advance
                let w = CGFloat(max(0, end - start)) * advance
                if w > 0 {
                    let rect = NSRect(x: x, y: 1, width: w, height: max(1, lineHeight - 2))
                    NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2).fill()
                }
            }
        }

        // 2. Draw hovered-word highlight pills (precomputed in applyHoveredWord)
        if !hoveredMatches.isEmpty {
            UDiffTheme.hoveredWordBg.setFill()
            UDiffTheme.hoveredWordBorder.setStroke()
            for match in hoveredMatches {
                let x = leftPadding + CGFloat(match.location) * advance
                let w = CGFloat(match.length) * advance
                let rect = NSRect(x: x - 1, y: 1, width: w + 2, height: max(1, lineHeight - 2))
                let path = NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3)
                path.fill()
                path.lineWidth = 0.75
                path.stroke()
            }
        }

        // 3. Draw cached syntax-highlighted attributed string
        let attributed = ensureAttributedString()
        let yOffset = max(0, (lineHeight - cachedTextHeight) / 2.0)
        attributed.draw(at: NSPoint(x: leftPadding, y: yOffset))
    }
}
