import AppKit
import SwiftUI
import UDiffCore

// MARK: - Shared Styling Palette

enum CommentMarkdownStyle {
    static let bodyFontSize: CGFloat = 12.5
    static let codeFontSize: CGFloat = 11.5

    static var bodyFont: NSFont {
        NSFont.systemFont(ofSize: bodyFontSize, weight: .regular)
    }

    static var boldFont: NSFont {
        NSFont.systemFont(ofSize: bodyFontSize, weight: .bold)
    }

    static var italicFont: NSFont {
        NSFontManager.shared.convert(bodyFont, toHaveTrait: .italicFontMask)
    }

    static var codeFont: NSFont {
        NSFont.monospacedSystemFont(ofSize: codeFontSize, weight: .regular)
    }

    static let inlineCodeBg = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1.0, alpha: 0.11)
            : NSColor(white: 0.0, alpha: 0.065)
    }

    static let codeBlockBg = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1.0, alpha: 0.065)
            : NSColor(white: 0.0, alpha: 0.045)
    }

    static let codeBlockBorder = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1.0, alpha: 0.10)
            : NSColor(white: 0.0, alpha: 0.09)
    }

    static var bodyParagraphStyle: NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 2.5
        return style
    }

    static var baseTypingAttributes: [NSAttributedString.Key: Any] {
        [
            .font: bodyFont,
            .foregroundColor: NSColor.textColor,
            .paragraphStyle: bodyParagraphStyle
        ]
    }
}

// MARK: - Live Markdown NSTextView

final class MarkdownCommentTextView: NSTextView {
    var onSave: (() -> Void)?
    var onCancel: (() -> Void)?
    var onAppearanceChanged: (() -> Void)?
    var placeholderString: String = "Leave a comment…" {
        didSet { needsDisplay = true }
    }

    private var didAutoFocus = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil && !didAutoFocus {
            didAutoFocus = true
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                if window.firstResponder !== self {
                    window.makeFirstResponder(self)
                }
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChanged?()
    }

    override func keyDown(with event: NSEvent) {
        if !hasMarkedText() {
            // ⌘↩ or ⌘Enter saves the comment
            if event.modifierFlags.contains(.command), (event.keyCode == 36 || event.keyCode == 76) {
                onSave?()
                return
            }
            // Escape cancels editing
            if event.keyCode == 53 {
                onCancel?()
                return
            }
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if hasMarkedText() {
            super.cancelOperation(sender)
            return
        }
        onCancel?()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty && !placeholderString.isEmpty {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: CommentMarkdownStyle.bodyFont,
                .foregroundColor: NSColor.placeholderTextColor
            ]
            let inset = textContainerInset
            let padding = textContainer?.lineFragmentPadding ?? 5
            let origin = NSPoint(x: inset.width + padding, y: inset.height)
            (placeholderString as NSString).draw(at: origin, withAttributes: attrs)
        }
    }
}

// MARK: - Live Markdown Editor (NSViewRepresentable)

struct MarkdownCommentEditor: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let onSave: () -> Void
    let onCancel: () -> Void

    init(
        text: Binding<String>,
        placeholder: String = "Leave a comment…",
        onSave: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self._text = text
        self.placeholder = placeholder
        self.onSave = onSave
        self.onCancel = onCancel
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        let textView = MarkdownCommentTextView()
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isEditable = true
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.font = CommentMarkdownStyle.bodyFont
        textView.textColor = .textColor
        textView.insertionPointColor = .controlAccentColor
        textView.typingAttributes = CommentMarkdownStyle.baseTypingAttributes
        textView.textContainerInset = NSSize(width: 4, height: 6)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.placeholderString = placeholder
        textView.onSave = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onSave()
        }
        textView.onCancel = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onCancel()
        }
        textView.onAppearanceChanged = { [weak coordinator = context.coordinator, weak textView] in
            guard let coordinator, let textView else { return }
            coordinator.applyMarkdownStyling(to: textView)
        }

        scrollView.documentView = textView
        context.coordinator.textView = textView

        if !text.isEmpty {
            textView.string = text
            context.coordinator.applyMarkdownStyling(to: textView)
            let endPos = (text as NSString).length
            textView.setSelectedRange(NSRange(location: endPos, length: 0))
        }

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? MarkdownCommentTextView else { return }
        textView.placeholderString = placeholder
        // Never overwrite text storage while IME composition (marked text) is in progress
        guard !textView.hasMarkedText() else { return }
        if textView.string != text && !context.coordinator.isUpdatingFromTextView {
            let previousRanges = textView.selectedRanges
            textView.string = text
            context.coordinator.applyMarkdownStyling(to: textView)
            let maxLen = (text as NSString).length
            let clamped = previousRanges.map { value -> NSValue in
                let r = value.rangeValue
                let loc = min(r.location, maxLen)
                let len = min(r.length, maxLen - loc)
                return NSValue(range: NSRange(location: loc, length: len))
            }
            if !clamped.isEmpty {
                textView.selectedRanges = clamped
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MarkdownCommentEditor
        weak var textView: MarkdownCommentTextView?
        var isUpdatingFromTextView = false
        private var isApplyingStyling = false

        init(parent: MarkdownCommentEditor) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? MarkdownCommentTextView, !isApplyingStyling else { return }
            // Skip live restyling during IME composition so marked-text attributes are not clobbered
            if tv.hasMarkedText() {
                tv.needsDisplay = true
                return
            }
            isUpdatingFromTextView = true
            parent.text = tv.string
            isUpdatingFromTextView = false
            applyMarkdownStyling(to: tv)
            tv.needsDisplay = true
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let tv = notification.object as? MarkdownCommentTextView, !isApplyingStyling else { return }
            updateTypingAttributes(for: tv)
        }

        func applyMarkdownStyling(to textView: NSTextView) {
            guard let storage = textView.textStorage else { return }
            isApplyingStyling = true
            defer { isApplyingStyling = false }

            let text = storage.string
            let fullLen = (text as NSString).length
            let fullRange = NSRange(location: 0, length: fullLen)

            storage.beginEditing()
            if fullLen > 0 {
                storage.setAttributes(CommentMarkdownStyle.baseTypingAttributes, range: fullRange)

                let spans = CommentMarkdownParser.parse(text)
                for span in spans {
                    let fullNS = NSRange(location: span.fullRange.location, length: span.fullRange.length)
                    let openNS = NSRange(location: span.openDelimiterRange.location, length: span.openDelimiterRange.length)
                    let contentNS = NSRange(location: span.contentRange.location, length: span.contentRange.length)
                    let closeNS = NSRange(location: span.closeDelimiterRange.location, length: span.closeDelimiterRange.length)

                    switch span.kind {
                    case .bold:
                        storage.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: openNS)
                        storage.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: closeNS)
                        storage.addAttribute(.font, value: CommentMarkdownStyle.boldFont, range: contentNS)

                    case .italic:
                        storage.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: openNS)
                        storage.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: closeNS)
                        storage.addAttribute(.font, value: CommentMarkdownStyle.italicFont, range: contentNS)

                    case .strikethrough:
                        storage.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: openNS)
                        storage.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: closeNS)
                        storage.addAttributes([
                            .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                            .foregroundColor: NSColor.secondaryLabelColor
                        ], range: contentNS)

                    case .inlineCode:
                        storage.addAttributes([
                            .font: CommentMarkdownStyle.codeFont,
                            .backgroundColor: CommentMarkdownStyle.inlineCodeBg
                        ], range: fullNS)
                        storage.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: openNS)
                        storage.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: closeNS)

                    case .codeBlock:
                        storage.addAttributes([
                            .font: CommentMarkdownStyle.codeFont,
                            .backgroundColor: CommentMarkdownStyle.codeBlockBg
                        ], range: fullNS)
                        storage.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: openNS)
                        storage.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: closeNS)
                    }
                }
            }
            storage.endEditing()
            updateTypingAttributes(for: textView)
        }

        private func updateTypingAttributes(for textView: NSTextView) {
            // Reset typing attributes to plain body style by default so typing right after
            // a closing delimiter (`*world* `) never leaks bold/code formatting into new text.
            textView.typingAttributes = CommentMarkdownStyle.baseTypingAttributes
        }
    }
}

// MARK: - Formatted Read-Only Markdown Renderer for Saved Comment Cards

struct MarkdownCommentBodyView: View {
    let bodyText: String

    private enum Block: Identifiable {
        case text(id: Int, content: AttributedString)
        case codeBlock(id: Int, language: String?, code: String)

        var id: Int {
            switch self {
            case .text(let id, _), .codeBlock(let id, _, _): return id
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Self.buildBlocks(from: bodyText)) { block in
                switch block {
                case .text(_, let attr):
                    Text(attr)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)

                case .codeBlock(_, let language, let code):
                    VStack(alignment: .leading, spacing: 3) {
                        if let language, !language.isEmpty {
                            Text(language)
                                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                        Text(code)
                            .font(.system(size: CommentMarkdownStyle.codeFontSize, design: .monospaced))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(
                        Color(nsColor: CommentMarkdownStyle.codeBlockBg),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(Color(nsColor: CommentMarkdownStyle.codeBlockBorder), lineWidth: 1)
                    )
                }
            }
        }
    }

    private static func buildBlocks(from raw: String) -> [Block] {
        let spans = CommentMarkdownParser.parse(raw)
        let ns = raw as NSString
        let totalLen = ns.length

        let codeBlocks = spans.filter {
            if case .codeBlock = $0.kind { return true }
            return false
        }

        var blocks: [Block] = []
        var nextID = 0
        var cursor = 0

        for cb in codeBlocks {
            if cursor < cb.fullRange.location {
                let segment = ns.substring(with: NSRange(location: cursor, length: cb.fullRange.location - cursor))
                let trimmed = trimOuterSingleNewlines(segment)
                if !trimmed.isEmpty {
                    blocks.append(.text(id: nextID, content: buildInlineAttributedString(trimmed)))
                    nextID += 1
                }
            }

            let code = ns.substring(with: NSRange(location: cb.contentRange.location, length: cb.contentRange.length))
            let language: String?
            if case .codeBlock(let lang) = cb.kind {
                language = lang
            } else {
                language = nil
            }
            blocks.append(.codeBlock(id: nextID, language: language, code: code))
            nextID += 1
            cursor = cb.fullRange.end
        }

        if cursor < totalLen {
            let segment = ns.substring(with: NSRange(location: cursor, length: totalLen - cursor))
            let trimmed = codeBlocks.isEmpty ? segment : trimOuterSingleNewlines(segment)
            if !trimmed.isEmpty {
                blocks.append(.text(id: nextID, content: buildInlineAttributedString(trimmed)))
            }
        }

        if blocks.isEmpty {
            blocks.append(.text(id: 0, content: buildInlineAttributedString(raw)))
        }
        return blocks
    }

    private static func trimOuterSingleNewlines(_ s: String) -> String {
        var result = s
        if result.hasPrefix("\r\n") {
            result.removeFirst(2)
        } else if result.hasPrefix("\n") {
            result.removeFirst()
        }
        if result.hasSuffix("\r\n") {
            result.removeLast(2)
        } else if result.hasSuffix("\n") {
            result.removeLast()
        }
        return result
    }

    private static func buildInlineAttributedString(_ text: String) -> AttributedString {
        let spans = CommentMarkdownParser.parse(text)
        let ns = text as NSString
        let totalLen = ns.length

        var result = AttributedString()
        var cursor = 0

        func appendPlain(_ slice: String) {
            guard !slice.isEmpty else { return }
            let unescaped = unescapeMarkdownDelimiters(slice)
            var part = AttributedString(unescaped)
            part.font = .system(size: CommentMarkdownStyle.bodyFontSize)
            result.append(part)
        }

        for span in spans {
            if span.fullRange.location > cursor {
                appendPlain(ns.substring(with: NSRange(location: cursor, length: span.fullRange.location - cursor)))
            }
            let content = ns.substring(with: NSRange(location: span.contentRange.location, length: span.contentRange.length))
            var part: AttributedString
            switch span.kind {
            case .bold:
                part = AttributedString(unescapeMarkdownDelimiters(content))
                part.font = .system(size: CommentMarkdownStyle.bodyFontSize, weight: .bold)
            case .italic:
                part = AttributedString(unescapeMarkdownDelimiters(content))
                part.font = .system(size: CommentMarkdownStyle.bodyFontSize).italic()
            case .strikethrough:
                part = AttributedString(unescapeMarkdownDelimiters(content))
                part.font = .system(size: CommentMarkdownStyle.bodyFontSize)
                part.strikethroughStyle = .single
                part.foregroundColor = .secondary
            case .inlineCode:
                part = AttributedString("\u{2009}\(content)\u{2009}")
                part.font = .system(size: CommentMarkdownStyle.codeFontSize, design: .monospaced)
                part.backgroundColor = Color(nsColor: CommentMarkdownStyle.inlineCodeBg)
            case .codeBlock:
                part = AttributedString(content)
                part.font = .system(size: CommentMarkdownStyle.codeFontSize, design: .monospaced)
            }
            result.append(part)
            cursor = span.fullRange.end
        }

        if cursor < totalLen {
            appendPlain(ns.substring(with: NSRange(location: cursor, length: totalLen - cursor)))
        }
        return result
    }

    private static func unescapeMarkdownDelimiters(_ text: String) -> String {
        guard text.contains("\\") else { return text }
        var out = ""
        out.reserveCapacity(text.count)
        var i = text.startIndex
        while i < text.endIndex {
            let ch = text[i]
            if ch == "\\" {
                let next = text.index(after: i)
                if next < text.endIndex {
                    let nextCh = text[next]
                    if nextCh == "*" || nextCh == "_" || nextCh == "`" || nextCh == "~" || nextCh == "\\" {
                        out.append(nextCh)
                        i = text.index(after: next)
                        continue
                    }
                }
            }
            out.append(ch)
            i = text.index(after: i)
        }
        return out
    }
}
