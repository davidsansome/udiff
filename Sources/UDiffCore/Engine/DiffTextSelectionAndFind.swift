import Foundation

// MARK: - Tab Expansion & Offset Mapping

public enum TabExpansion {
    public static let defaultTabWidth = 4

    /// Expands `\t` characters into `tabWidth` spaces for monospaced CoreText rendering.
    public static func expand(_ text: String, tabWidth: Int = defaultTabWidth) -> String {
        guard text.contains("\t") else { return text }
        return text.replacingOccurrences(of: "\t", with: String(repeating: " ", count: tabWidth))
    }

    /// Maps a UTF-16 offset in `original` to the corresponding UTF-16 offset in the tab-expanded string.
    public static func expandedOffset(
        forOriginalOffset originalOffset: Int,
        in original: String,
        tabWidth: Int = defaultTabWidth
    ) -> Int {
        guard original.contains("\t") else {
            return max(0, min(originalOffset, original.utf16.count))
        }
        let units = Array(original.utf16)
        let clamped = max(0, min(originalOffset, units.count))
        var extra = 0
        for i in 0..<clamped where units[i] == 9 { // '\t'
            extra += (tabWidth - 1)
        }
        return clamped + extra
    }

    /// Maps a UTF-16 offset in the tab-expanded string back to a UTF-16 offset in `original`.
    /// When `expandedOffset` lands inside an expanded tab, `roundUp` controls whether it snaps
    /// to the end of the tab (`true`, ideal for selection end) or start (`false`, ideal for selection start).
    public static func originalOffset(
        forExpandedOffset expandedOffset: Int,
        in original: String,
        tabWidth: Int = defaultTabWidth,
        roundUp: Bool = false
    ) -> Int {
        let clampedExp = max(0, expandedOffset)
        guard original.contains("\t") else {
            return min(clampedExp, original.utf16.count)
        }
        var exp = 0
        var orig = 0
        for unit in original.utf16 {
            let step = (unit == 9) ? tabWidth : 1
            if clampedExp <= exp {
                return orig
            }
            if clampedExp < exp + step {
                return roundUp ? (orig + 1) : orig
            }
            exp += step
            orig += 1
        }
        return orig
    }

    /// Extracts the substring of `original` corresponding to a UTF-16 range in the tab-expanded string,
    /// preserving literal `\t` characters from `original`.
    public static func sliceOriginal(
        _ original: String,
        expandedRange: CharacterRange,
        tabWidth: Int = defaultTabWidth
    ) -> String {
        guard expandedRange.length > 0 else { return "" }
        let startOrig = originalOffset(forExpandedOffset: expandedRange.location, in: original, tabWidth: tabWidth, roundUp: false)
        let endOrig = originalOffset(forExpandedOffset: expandedRange.end, in: original, tabWidth: tabWidth, roundUp: true)
        guard endOrig > startOrig else { return "" }
        let ns = original as NSString
        let clampedStart = max(0, min(startOrig, ns.length))
        let clampedEnd = max(clampedStart, min(endOrig, ns.length))
        guard clampedEnd > clampedStart else { return "" }
        return ns.substring(with: NSRange(location: clampedStart, length: clampedEnd - clampedStart))
    }
}

// MARK: - Text Selection Model

public struct DiffTextPosition: Comparable, Hashable, Sendable {
    public let rowIndex: Int
    /// UTF-16 offset in the tab-expanded line text.
    public let column: Int

    public init(rowIndex: Int, column: Int) {
        self.rowIndex = rowIndex
        self.column = max(0, column)
    }

    public static func < (lhs: DiffTextPosition, rhs: DiffTextPosition) -> Bool {
        if lhs.rowIndex != rhs.rowIndex {
            return lhs.rowIndex < rhs.rowIndex
        }
        return lhs.column < rhs.column
    }
}

public struct DiffRowSelectionSlice: Equatable, Sendable {
    public let range: CharacterRange
    /// True when the selection continues onto a subsequent line, so rendering should extend
    /// slightly past the line end (making selected empty lines visible).
    public let extendsToLineEnd: Bool

    public init(range: CharacterRange, extendsToLineEnd: Bool) {
        self.range = range
        self.extendsToLineEnd = extendsToLineEnd
    }
}

public struct DiffTextSelection: Equatable, Sendable {
    public let fileID: String
    public let side: DiffSide
    public let anchor: DiffTextPosition
    public let head: DiffTextPosition

    public init(fileID: String, side: DiffSide, anchor: DiffTextPosition, head: DiffTextPosition) {
        self.fileID = fileID
        self.side = side
        self.anchor = anchor
        self.head = head
    }

    public var start: DiffTextPosition {
        anchor <= head ? anchor : head
    }

    public var end: DiffTextPosition {
        anchor <= head ? head : anchor
    }

    public var isEmpty: Bool {
        anchor == head
    }

    public var isSingleLine: Bool {
        start.rowIndex == end.rowIndex
    }

    public var rowRange: ClosedRange<Int> {
        start.rowIndex...end.rowIndex
    }

    /// Returns the selected UTF-16 column range (in expanded text) for a given table row and pane side,
    /// or `nil` if the row/side is not part of this selection.
    public func slice(
        forRow rowIndex: Int,
        fileID: String,
        side: DiffSide,
        expandedUTF16Length: Int
    ) -> DiffRowSelectionSlice? {
        guard !isEmpty, self.fileID == fileID, self.side == side else { return nil }
        let s = start
        let e = end
        guard rowIndex >= s.rowIndex && rowIndex <= e.rowIndex else { return nil }

        let maxLen = max(0, expandedUTF16Length)
        if s.rowIndex == e.rowIndex {
            let loc = max(0, min(s.column, maxLen))
            let endCol = max(loc, min(e.column, maxLen))
            guard endCol > loc else { return nil }
            return DiffRowSelectionSlice(
                range: CharacterRange(location: loc, length: endCol - loc),
                extendsToLineEnd: false
            )
        }

        if rowIndex == s.rowIndex {
            let loc = max(0, min(s.column, maxLen))
            return DiffRowSelectionSlice(
                range: CharacterRange(location: loc, length: max(0, maxLen - loc)),
                extendsToLineEnd: true
            )
        } else if rowIndex == e.rowIndex {
            let endCol = max(0, min(e.column, maxLen))
            return DiffRowSelectionSlice(
                range: CharacterRange(location: 0, length: endCol),
                extendsToLineEnd: false
            )
        } else {
            return DiffRowSelectionSlice(
                range: CharacterRange(location: 0, length: maxLen),
                extendsToLineEnd: true
            )
        }
    }

    /// Extracts the plain text covered by this selection from an ordered sequence of code rows.
    /// Rows with `nil` text on `self.side` (e.g. empty placeholder panes for opposite-side edits)
    /// are skipped so copied code does not gain phantom blank lines, while real empty lines (`""`)
    /// are preserved.
    public func extractText(
        from rows: [(rowIndex: Int, fileID: String, oldText: String?, newText: String?)],
        tabWidth: Int = TabExpansion.defaultTabWidth
    ) -> String {
        guard !isEmpty else { return "" }
        let s = start
        let e = end
        var lines: [String] = []

        for entry in rows {
            guard entry.fileID == fileID,
                  entry.rowIndex >= s.rowIndex,
                  entry.rowIndex <= e.rowIndex else { continue }
            let rawText: String? = (side == .old) ? entry.oldText : entry.newText
            guard let original = rawText else { continue }

            let expanded = TabExpansion.expand(original, tabWidth: tabWidth)
            let expLen = (expanded as NSString).length

            if s.rowIndex == e.rowIndex {
                let loc = max(0, min(s.column, expLen))
                let endCol = max(loc, min(e.column, expLen))
                let range = CharacterRange(location: loc, length: endCol - loc)
                lines.append(TabExpansion.sliceOriginal(original, expandedRange: range, tabWidth: tabWidth))
            } else if entry.rowIndex == s.rowIndex {
                let loc = max(0, min(s.column, expLen))
                let range = CharacterRange(location: loc, length: max(0, expLen - loc))
                lines.append(TabExpansion.sliceOriginal(original, expandedRange: range, tabWidth: tabWidth))
            } else if entry.rowIndex == e.rowIndex {
                let endCol = max(0, min(e.column, expLen))
                let range = CharacterRange(location: 0, length: endCol)
                lines.append(TabExpansion.sliceOriginal(original, expandedRange: range, tabWidth: tabWidth))
            } else {
                lines.append(original)
            }
        }

        return lines.joined(separator: "\n")
    }

    /// Returns the UTF-16 range in `expandedText` for double-click word selection at `offset`.
    /// Unicode alphanumeric characters (plus `_`) group together; whitespace groups together;
    /// any other character selects its full composed character sequence (never splitting surrogate pairs).
    public static func wordRange(atUTF16Offset offset: Int, in expandedText: String) -> CharacterRange? {
        let ns = expandedText as NSString
        guard ns.length > 0 else { return nil }
        let clamped = max(0, min(offset, ns.length - 1))

        enum CharClass {
            case word
            case whitespace
            case other
        }

        func classify(_ range: NSRange) -> CharClass {
            let sub = ns.substring(with: range)
            if sub.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "_" }) {
                return .word
            }
            if sub.unicodeScalars.allSatisfy({ $0 == " " || $0 == "\t" }) {
                return .whitespace
            }
            return .other
        }

        let hitRange = ns.rangeOfComposedCharacterSequence(at: clamped)
        let target = classify(hitRange)
        if target == .other {
            return CharacterRange(location: hitRange.location, length: hitRange.length)
        }

        var start = hitRange.location
        while start > 0 {
            let prev = ns.rangeOfComposedCharacterSequence(at: start - 1)
            if classify(prev) == target {
                start = prev.location
            } else {
                break
            }
        }

        var end = hitRange.location + hitRange.length
        while end < ns.length {
            let next = ns.rangeOfComposedCharacterSequence(at: end)
            if classify(next) == target {
                end = next.location + next.length
            } else {
                break
            }
        }

        return CharacterRange(location: start, length: end - start)
    }
}

// MARK: - Find Engine

public struct DiffFindMatch: Equatable, Hashable, Sendable {
    public let rowIndex: Int
    public let side: DiffSide
    /// UTF-16 range in the tab-expanded line text.
    public let range: CharacterRange

    public init(rowIndex: Int, side: DiffSide, range: CharacterRange) {
        self.rowIndex = rowIndex
        self.side = side
        self.range = range
    }
}

public struct DiffFindResult: Equatable, Sendable {
    /// Ordered list of navigable matches for Next / Previous stepping.
    /// On `.unchanged` rows (where old and new text are identical), each occurrence is recorded once
    /// on `.new` so stepping doesn't double-stop on identical lines, while both panes still highlight.
    public let matches: [DiffFindMatch]
    /// All visual match ranges on the old (left) pane, keyed by table row index.
    public let oldMatchesByRow: [Int: [CharacterRange]]
    /// All visual match ranges on the new (right) pane, keyed by table row index.
    public let newMatchesByRow: [Int: [CharacterRange]]

    public static let empty = DiffFindResult(matches: [], oldMatchesByRow: [:], newMatchesByRow: [:])

    public init(
        matches: [DiffFindMatch],
        oldMatchesByRow: [Int: [CharacterRange]],
        newMatchesByRow: [Int: [CharacterRange]]
    ) {
        self.matches = matches
        self.oldMatchesByRow = oldMatchesByRow
        self.newMatchesByRow = newMatchesByRow
    }

    public func activeRange(
        forRow rowIndex: Int,
        side: DiffSide,
        rowKind: RowKind,
        activeMatchIndex: Int?
    ) -> CharacterRange? {
        guard let idx = activeMatchIndex, idx >= 0, idx < matches.count else { return nil }
        let active = matches[idx]
        guard active.rowIndex == rowIndex else { return nil }
        if active.side == side {
            return active.range
        }
        // On unchanged rows, old and new text are identical, so highlight both panes for the active match.
        if rowKind == .unchanged {
            return active.range
        }
        return nil
    }

    public func firstMatchIndex(atOrAfterRow rowIndex: Int) -> Int? {
        guard !matches.isEmpty else { return nil }
        if let idx = matches.firstIndex(where: { $0.rowIndex >= rowIndex }) {
            return idx
        }
        return 0
    }

    public func nextMatchIndex(after current: Int?) -> Int? {
        guard !matches.isEmpty else { return nil }
        guard let current, current >= 0, current < matches.count else { return 0 }
        return (current + 1) % matches.count
    }

    public func previousMatchIndex(before current: Int?) -> Int? {
        guard !matches.isEmpty else { return nil }
        guard let current, current >= 0, current < matches.count else { return matches.count - 1 }
        return (current - 1 + matches.count) % matches.count
    }
}

public enum DiffFindEngine {
    public struct SearchableRow: Sendable {
        public let rowIndex: Int
        public let kind: RowKind
        public let oldText: String?
        public let newText: String?

        public init(rowIndex: Int, kind: RowKind, oldText: String?, newText: String?) {
            self.rowIndex = rowIndex
            self.kind = kind
            self.oldText = oldText
            self.newText = newText
        }
    }

    /// Searches all provided rows for `query`, returning UTF-16 ranges in tab-expanded coordinates.
    public static func search(
        query: String,
        caseSensitive: Bool = false,
        in rows: [SearchableRow],
        tabWidth: Int = TabExpansion.defaultTabWidth
    ) -> DiffFindResult {
        guard !query.isEmpty else { return .empty }
        let expandedQuery = TabExpansion.expand(query, tabWidth: tabWidth)
        let options: NSString.CompareOptions = caseSensitive ? [] : [.caseInsensitive]

        var matches: [DiffFindMatch] = []
        var oldByRow: [Int: [CharacterRange]] = [:]
        var newByRow: [Int: [CharacterRange]] = [:]

        for row in rows {
            if row.kind == .unchanged {
                let text = row.newText ?? row.oldText
                if let text, !text.isEmpty {
                    let expanded = TabExpansion.expand(text, tabWidth: tabWidth)
                    let ranges = findRanges(of: expandedQuery, in: expanded, options: options)
                    if !ranges.isEmpty {
                        if row.oldText != nil { oldByRow[row.rowIndex] = ranges }
                        if row.newText != nil { newByRow[row.rowIndex] = ranges }
                        let stepSide: DiffSide = (row.newText != nil) ? .new : .old
                        for r in ranges {
                            matches.append(DiffFindMatch(rowIndex: row.rowIndex, side: stepSide, range: r))
                        }
                    }
                }
            } else {
                if let oldText = row.oldText, !oldText.isEmpty {
                    let expanded = TabExpansion.expand(oldText, tabWidth: tabWidth)
                    let ranges = findRanges(of: expandedQuery, in: expanded, options: options)
                    if !ranges.isEmpty {
                        oldByRow[row.rowIndex] = ranges
                        for r in ranges {
                            matches.append(DiffFindMatch(rowIndex: row.rowIndex, side: .old, range: r))
                        }
                    }
                }
                if let newText = row.newText, !newText.isEmpty {
                    let expanded = TabExpansion.expand(newText, tabWidth: tabWidth)
                    let ranges = findRanges(of: expandedQuery, in: expanded, options: options)
                    if !ranges.isEmpty {
                        newByRow[row.rowIndex] = ranges
                        for r in ranges {
                            matches.append(DiffFindMatch(rowIndex: row.rowIndex, side: .new, range: r))
                        }
                    }
                }
            }
        }

        return DiffFindResult(
            matches: matches,
            oldMatchesByRow: oldByRow,
            newMatchesByRow: newByRow
        )
    }

    private static func findRanges(
        of query: String,
        in text: String,
        options: NSString.CompareOptions
    ) -> [CharacterRange] {
        let ns = text as NSString
        let totalLen = ns.length
        guard totalLen > 0 else { return [] }

        var results: [CharacterRange] = []
        var searchStart = 0
        while searchStart < totalLen {
            let searchRange = NSRange(location: searchStart, length: totalLen - searchStart)
            let found = ns.range(of: query, options: options, range: searchRange)
            if found.location == NSNotFound || found.length == 0 {
                break
            }
            results.append(CharacterRange(location: found.location, length: found.length))
            searchStart = found.location + found.length
        }
        return results
    }
}
