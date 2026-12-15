import Foundation

public enum CommentMarkdownSpanKind: Equatable, Sendable {
    case bold
    case italic
    case strikethrough
    case inlineCode
    case codeBlock(language: String?)
}

/// A parsed inline or block Markdown span using UTF-16 code unit ranges
/// (`NSRange`-compatible for `NSAttributedString` / `NSTextStorage`).
public struct CommentMarkdownSpan: Equatable, Sendable {
    public let kind: CommentMarkdownSpanKind
    /// Full range including opening and closing delimiters.
    public let fullRange: CharacterRange
    /// Opening delimiter range (e.g. `*`, `**`, `_`, `` ` ``, or opening fence line).
    public let openDelimiterRange: CharacterRange
    /// Inner content range.
    public let contentRange: CharacterRange
    /// Closing delimiter range (e.g. `*`, `**`, `_`, `` ` ``, or closing fence line).
    public let closeDelimiterRange: CharacterRange

    public init(
        kind: CommentMarkdownSpanKind,
        fullRange: CharacterRange,
        openDelimiterRange: CharacterRange,
        contentRange: CharacterRange,
        closeDelimiterRange: CharacterRange
    ) {
        self.kind = kind
        self.fullRange = fullRange
        self.openDelimiterRange = openDelimiterRange
        self.contentRange = contentRange
        self.closeDelimiterRange = closeDelimiterRange
    }
}

/// Lightweight, deterministic Markdown parser for review comments.
/// Supports:
/// - Bold: `*word*` and `**word**`
/// - Italic: `_word_` (word-boundary aware so `snake_case_id` is untouched)
/// - Strikethrough: `~~word~~`
/// - Inline code: `` `code` ``
/// - Fenced code blocks: ```` ```lang?\n...\n``` ````
public enum CommentMarkdownParser {
    private static let utf16Space: UInt16 = 0x20
    private static let utf16Tab: UInt16 = 0x09
    private static let utf16LF: UInt16 = 0x0A
    private static let utf16CR: UInt16 = 0x0D
    private static let utf16Backslash: UInt16 = 0x5C
    private static let utf16Asterisk: UInt16 = 0x2A
    private static let utf16Underscore: UInt16 = 0x5F
    private static let utf16Tilde: UInt16 = 0x7E
    private static let utf16Backtick: UInt16 = 0x60

    public static func parse(_ text: String) -> [CommentMarkdownSpan] {
        let units = Array(text.utf16)
        guard !units.isEmpty else { return [] }

        var spans: [CommentMarkdownSpan] = []

        // Pass 1: Fenced code blocks (highest priority; suppress all inline parsing inside)
        let codeBlocks = parseFencedCodeBlocks(units: units)
        spans.append(contentsOf: codeBlocks)

        // Pass 2: Inline code spans outside fenced code blocks (suppress emphasis inside backticks)
        var inlineCodeSpans: [CommentMarkdownSpan] = []
        forEachGap(totalLength: units.count, excluding: codeBlocks) { gapStart, gapEnd in
            parseInlineCodeSpans(units: units, start: gapStart, end: gapEnd, into: &inlineCodeSpans)
        }
        spans.append(contentsOf: inlineCodeSpans)

        // Pass 3: Emphasis (bold, italic, strikethrough) outside code blocks and inline code
        let protected = (codeBlocks + inlineCodeSpans).sorted { $0.fullRange.location < $1.fullRange.location }
        forEachGap(totalLength: units.count, excluding: protected) { gapStart, gapEnd in
            parseEmphasisSpans(units: units, start: gapStart, end: gapEnd, into: &spans)
        }

        spans.sort { $0.fullRange.location < $1.fullRange.location }
        return spans
    }

    private static func forEachGap(
        totalLength: Int,
        excluding sortedSpans: [CommentMarkdownSpan],
        body: (Int, Int) -> Void
    ) {
        var cursor = 0
        for span in sortedSpans {
            if cursor < span.fullRange.location {
                body(cursor, span.fullRange.location)
            }
            cursor = max(cursor, span.fullRange.end)
        }
        if cursor < totalLength {
            body(cursor, totalLength)
        }
    }

    // MARK: - Pass 1: Fenced Code Blocks

    private struct LineSlice {
        let start: Int
        let contentEnd: Int // before \r / \n
        let lineEnd: Int    // after \n (or units.count)
    }

    private static func splitLines(units: [UInt16]) -> [LineSlice] {
        var lines: [LineSlice] = []
        var i = 0
        let n = units.count
        while i < n {
            let start = i
            while i < n && units[i] != utf16LF {
                i += 1
            }
            var contentEnd = i
            if contentEnd > start && units[contentEnd - 1] == utf16CR {
                contentEnd -= 1
            }
            let lineEnd = (i < n && units[i] == utf16LF) ? (i + 1) : i
            lines.append(LineSlice(start: start, contentEnd: contentEnd, lineEnd: lineEnd))
            i = lineEnd
        }
        return lines
    }

    private static func openingFenceInfo(units: [UInt16], line: LineSlice) -> (tickCount: Int, language: String?)? {
        var i = line.start
        var leadingSpaces = 0
        while i < line.contentEnd && units[i] == utf16Space && leadingSpaces < 3 {
            leadingSpaces += 1
            i += 1
        }
        var ticks = 0
        while i < line.contentEnd && units[i] == utf16Backtick {
            ticks += 1
            i += 1
        }
        guard ticks >= 3 else { return nil }

        // Info string cannot contain backticks (CommonMark)
        var j = i
        while j < line.contentEnd {
            if units[j] == utf16Backtick { return nil }
            j += 1
        }
        let langSlice = units[i..<line.contentEnd]
        let lang = String(utf16CodeUnits: Array(langSlice), count: langSlice.count)
            .trimmingCharacters(in: .whitespaces)
        return (ticks, lang.isEmpty ? nil : lang)
    }

    private static func isClosingFence(units: [UInt16], line: LineSlice, minTicks: Int) -> Bool {
        var i = line.start
        var leadingSpaces = 0
        while i < line.contentEnd && units[i] == utf16Space && leadingSpaces < 3 {
            leadingSpaces += 1
            i += 1
        }
        var ticks = 0
        while i < line.contentEnd && units[i] == utf16Backtick {
            ticks += 1
            i += 1
        }
        guard ticks >= minTicks else { return false }
        while i < line.contentEnd {
            if units[i] != utf16Space && units[i] != utf16Tab {
                return false
            }
            i += 1
        }
        return true
    }

    private static func parseFencedCodeBlocks(units: [UInt16]) -> [CommentMarkdownSpan] {
        let lines = splitLines(units: units)
        var result: [CommentMarkdownSpan] = []
        var idx = 0

        while idx < lines.count {
            let openLine = lines[idx]
            guard let info = openingFenceInfo(units: units, line: openLine) else {
                idx += 1
                continue
            }

            // Look for matching closing fence on a later line
            var closeIdx = idx + 1
            var foundClose: Int?
            while closeIdx < lines.count {
                if isClosingFence(units: units, line: lines[closeIdx], minTicks: info.tickCount) {
                    foundClose = closeIdx
                    break
                }
                closeIdx += 1
            }

            guard let endIdx = foundClose else {
                // Unclosed fence — do not style as completed code block yet
                idx += 1
                continue
            }

            let closeLine = lines[endIdx]
            let fullRange = CharacterRange(location: openLine.start, length: closeLine.contentEnd - openLine.start)
            let openDelimiterRange = CharacterRange(location: openLine.start, length: openLine.contentEnd - openLine.start)
            let closeDelimiterRange = CharacterRange(location: closeLine.start, length: closeLine.contentEnd - closeLine.start)

            let contentStart = openLine.lineEnd
            let contentEnd: Int
            if endIdx > idx + 1 {
                contentEnd = lines[endIdx - 1].contentEnd
            } else {
                contentEnd = contentStart
            }
            let contentRange = CharacterRange(
                location: contentStart,
                length: max(0, contentEnd - contentStart)
            )

            result.append(CommentMarkdownSpan(
                kind: .codeBlock(language: info.language),
                fullRange: fullRange,
                openDelimiterRange: openDelimiterRange,
                contentRange: contentRange,
                closeDelimiterRange: closeDelimiterRange
            ))

            idx = endIdx + 1
        }

        return result
    }

    // MARK: - Pass 2: Inline Spans

    private static func isHorizontalWhitespace(_ u: UInt16) -> Bool {
        u == utf16Space || u == utf16Tab
    }

    private static func isAnyWhitespace(_ u: UInt16) -> Bool {
        u == utf16Space || u == utf16Tab || u == utf16LF || u == utf16CR
    }

    private static func isWordChar(_ u: UInt16) -> Bool {
        (u >= 0x30 && u <= 0x39) // 0-9
            || (u >= 0x41 && u <= 0x5A) // A-Z
            || (u >= 0x61 && u <= 0x7A) // a-z
            || u == utf16Underscore
    }

    private static func parseInlineCodeSpans(
        units: [UInt16],
        start: Int,
        end: Int,
        into spans: inout [CommentMarkdownSpan]
    ) {
        var i = start
        while i < end {
            let u = units[i]
            if u == utf16Backslash && i + 1 < end && units[i + 1] == utf16Backtick {
                i += 2
                continue
            }
            if u == utf16Backtick {
                if let close = findInlineCodeClose(units: units, after: i + 1, limit: end) {
                    spans.append(CommentMarkdownSpan(
                        kind: .inlineCode,
                        fullRange: CharacterRange(location: i, length: close - i + 1),
                        openDelimiterRange: CharacterRange(location: i, length: 1),
                        contentRange: CharacterRange(location: i + 1, length: close - (i + 1)),
                        closeDelimiterRange: CharacterRange(location: close, length: 1)
                    ))
                    i = close + 1
                    continue
                }
            }
            i += 1
        }
    }

    private static func parseEmphasisSpans(
        units: [UInt16],
        start: Int,
        end: Int,
        into spans: inout [CommentMarkdownSpan]
    ) {
        var i = start
        while i < end {
            let u = units[i]

            // Skip backslash-escaped delimiter
            if u == utf16Backslash && i + 1 < end {
                let next = units[i + 1]
                if next == utf16Asterisk || next == utf16Underscore || next == utf16Backtick || next == utf16Tilde || next == utf16Backslash {
                    i += 2
                    continue
                }
            }

            // 1. Bold: **...**
            if u == utf16Asterisk && i + 1 < end && units[i + 1] == utf16Asterisk {
                if let close = findDoubleDelimiterClose(units: units, delimiter: utf16Asterisk, contentStart: i + 2, limit: end) {
                    spans.append(CommentMarkdownSpan(
                        kind: .bold,
                        fullRange: CharacterRange(location: i, length: (close + 2) - i),
                        openDelimiterRange: CharacterRange(location: i, length: 2),
                        contentRange: CharacterRange(location: i + 2, length: close - (i + 2)),
                        closeDelimiterRange: CharacterRange(location: close, length: 2)
                    ))
                    i = close + 2
                    continue
                }
            }

            // 2. Bold: *...*
            if u == utf16Asterisk && !(i + 1 < end && units[i + 1] == utf16Asterisk) {
                let precededByWord = (i > start) && isWordChar(units[i - 1])
                if !precededByWord,
                   let close = findSingleDelimiterClose(units: units, delimiter: utf16Asterisk, contentStart: i + 1, limit: end, requireWordBoundary: true) {
                    spans.append(CommentMarkdownSpan(
                        kind: .bold,
                        fullRange: CharacterRange(location: i, length: (close + 1) - i),
                        openDelimiterRange: CharacterRange(location: i, length: 1),
                        contentRange: CharacterRange(location: i + 1, length: close - (i + 1)),
                        closeDelimiterRange: CharacterRange(location: close, length: 1)
                    ))
                    i = close + 1
                    continue
                }
            }

            // 3. Italic: _..._ (word-boundary aware so snake_case_identifiers stay plain)
            if u == utf16Underscore {
                let precededByWord = (i > start) && isWordChar(units[i - 1])
                if !precededByWord,
                   let close = findSingleDelimiterClose(units: units, delimiter: utf16Underscore, contentStart: i + 1, limit: end, requireWordBoundary: true) {
                    spans.append(CommentMarkdownSpan(
                        kind: .italic,
                        fullRange: CharacterRange(location: i, length: (close + 1) - i),
                        openDelimiterRange: CharacterRange(location: i, length: 1),
                        contentRange: CharacterRange(location: i + 1, length: close - (i + 1)),
                        closeDelimiterRange: CharacterRange(location: close, length: 1)
                    ))
                    i = close + 1
                    continue
                }
            }

            // 4. Strikethrough: ~~...~~
            if u == utf16Tilde && i + 1 < end && units[i + 1] == utf16Tilde {
                if let close = findDoubleDelimiterClose(units: units, delimiter: utf16Tilde, contentStart: i + 2, limit: end) {
                    spans.append(CommentMarkdownSpan(
                        kind: .strikethrough,
                        fullRange: CharacterRange(location: i, length: (close + 2) - i),
                        openDelimiterRange: CharacterRange(location: i, length: 2),
                        contentRange: CharacterRange(location: i + 2, length: close - (i + 2)),
                        closeDelimiterRange: CharacterRange(location: close, length: 2)
                    ))
                    i = close + 2
                    continue
                }
            }

            i += 1
        }
    }

    private static func findInlineCodeClose(units: [UInt16], after start: Int, limit: Int) -> Int? {
        guard start < limit else { return nil }
        var j = start
        while j < limit {
            let u = units[j]
            if u == utf16LF || u == utf16CR { return nil }
            if u == utf16Backtick {
                return j > start ? j : nil
            }
            j += 1
        }
        return nil
    }

    private static func findDoubleDelimiterClose(
        units: [UInt16],
        delimiter: UInt16,
        contentStart: Int,
        limit: Int
    ) -> Int? {
        guard contentStart < limit else { return nil }
        let first = units[contentStart]
        guard !isAnyWhitespace(first) && first != delimiter else { return nil }

        var j = contentStart
        while j + 1 < limit {
            let u = units[j]
            if u == utf16LF || u == utf16CR { return nil }
            if u == utf16Backslash && j + 1 < limit {
                j += 2
                continue
            }
            if u == delimiter && units[j + 1] == delimiter && j > contentStart {
                if !isHorizontalWhitespace(units[j - 1]) {
                    return j
                }
            }
            j += 1
        }
        return nil
    }

    private static func findSingleDelimiterClose(
        units: [UInt16],
        delimiter: UInt16,
        contentStart: Int,
        limit: Int,
        requireWordBoundary: Bool
    ) -> Int? {
        guard contentStart < limit else { return nil }
        let first = units[contentStart]
        guard !isAnyWhitespace(first) && first != delimiter else { return nil }

        var j = contentStart
        while j < limit {
            let u = units[j]
            if u == utf16LF || u == utf16CR { return nil }
            if u == utf16Backslash && j + 1 < limit {
                j += 2
                continue
            }
            if u == delimiter && j > contentStart {
                let precededBySame = (units[j - 1] == delimiter)
                let followedBySame = (j + 1 < limit && units[j + 1] == delimiter)
                let followedByWord = requireWordBoundary && (j + 1 < limit && isWordChar(units[j + 1]))
                if !precededBySame && !followedBySame && !followedByWord && !isHorizontalWhitespace(units[j - 1]) {
                    return j
                }
            }
            j += 1
        }
        return nil
    }
}
