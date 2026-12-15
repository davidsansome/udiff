import Foundation
import SwiftTreeSitter
import TreeSitterSwift
import TreeSitterRust
import TreeSitterCPP
import TreeSitterJavaScript
import TreeSitterTypeScript
import TreeSitterTSX

public enum SyntaxCapture: String, Hashable, Sendable {
    case keyword
    case type
    case function
    case string
    case number
    case comment
    case property
    case variable
    case `operator`
    case punctuation
    case attribute
    case constant

    public static func from(captureName: String) -> SyntaxCapture? {
        let lower = captureName.lowercased()
        let base = lower.split(separator: ".").first.map(String.init) ?? lower
        switch base {
        case "keyword", "include", "conditional", "repeat", "return", "exception", "storageclass":
            return .keyword
        case "type", "constructor", "namespace", "module":
            return .type
        case "function", "method", "macro":
            return .function
        case "string", "escape", "character", "regexp":
            return .string
        case "number", "float", "boolean":
            return .number
        case "comment":
            return .comment
        case "property", "field", "label", "tag":
            return .property
        case "attribute", "annotation":
            return .attribute
        case "constant":
            return .constant
        case "operator":
            return .operator
        case "punctuation":
            return .punctuation
        case "variable", "parameter":
            if lower.contains("builtin") { return .keyword }
            return .variable
        default:
            return nil
        }
    }
}

public struct SyntaxToken: Hashable, Sendable {
    public let range: CharacterRange // UTF-16 range within a single line
    public let capture: SyntaxCapture

    public init(range: CharacterRange, capture: SyntaxCapture) {
        self.range = range
        self.capture = capture
    }
}

public enum BlockExpansionDirection: Sendable {
    case down // Expand downward from top edge of a collapsed region
    case up   // Expand upward from bottom edge of a collapsed region
}

public struct ASTBlockRange: Hashable, Sendable {
    public let startLine: Int // 0-based inclusive
    public let endLine: Int   // 0-based inclusive
    public let nodeType: String

    public init(startLine: Int, endLine: Int, nodeType: String) {
        self.startLine = startLine
        self.endLine = endLine
        self.nodeType = nodeType
    }

    public var lineSpan: Int { endLine - startLine + 1 }
}

public final class TreeSitterEngine: @unchecked Sendable {
    public static let shared = TreeSitterEngine()

    private struct CompiledQuery {
        let query: Query
        let captureMap: [SyntaxCapture?]
        let hasPredicates: Bool
    }

    private let lock = NSLock()
    private var cachedQueries: [DiffLanguage: CompiledQuery] = [:]
    private let compileLocks: [DiffLanguage: NSLock]

    private init() {
        var locks: [DiffLanguage: NSLock] = [:]
        for lang in DiffLanguage.allCases {
            locks[lang] = NSLock()
        }
        self.compileLocks = locks
    }

    public func tsLanguage(for language: DiffLanguage) -> Language? {
        switch language {
        case .swift:
            return Language(language: tree_sitter_swift())
        case .rust:
            return Language(language: tree_sitter_rust())
        case .cpp:
            return Language(language: tree_sitter_cpp())
        case .javascript:
            return Language(language: tree_sitter_javascript())
        case .typescript:
            return Language(language: tree_sitter_typescript())
        case .tsx:
            return Language(language: tree_sitter_tsx())
        case .plainText:
            return nil
        }
    }

    public func highlightQuery(for language: DiffLanguage) -> Query? {
        compiledHighlightQuery(for: language)?.query
    }

    private func compiledHighlightQuery(for language: DiffLanguage) -> CompiledQuery? {
        guard language != .plainText else { return nil }

        lock.lock()
        if let existing = cachedQueries[language] {
            lock.unlock()
            return existing
        }
        lock.unlock()

        // Per-language compile lock prevents thundering-herd duplicate compilation
        // when multiple threads highlight files of the same language on cold start.
        let langLock = compileLocks[language]!
        langLock.lock()
        defer { langLock.unlock() }

        lock.lock()
        if let existing = cachedQueries[language] {
            lock.unlock()
            return existing
        }
        lock.unlock()

        guard let tsLang = tsLanguage(for: language) else { return nil }

        let queryText: String
        switch language {
        case .swift:
            queryText = HighlightQueries.swift
        case .rust:
            queryText = HighlightQueries.rust
        case .cpp:
            queryText = Self.baseCHighlightQuery + "\n" + HighlightQueries.cpp
        case .javascript:
            queryText = HighlightQueries.javascript
        case .typescript:
            // Combine non-JSX JS highlights + TS highlights
            queryText = stripJSXPatterns(from: HighlightQueries.javascript) + "\n" + HighlightQueries.typescript
        case .tsx:
            queryText = HighlightQueries.javascript + "\n" + HighlightQueries.typescript
        case .plainText:
            return nil
        }

        let compiled: Query?
        if let q = try? Query(language: tsLang, data: Data(queryText.utf8)) {
            compiled = q
        } else if language == .typescript || language == .tsx {
            compiled = try? Query(language: tsLang, data: Data(HighlightQueries.typescript.utf8))
        } else {
            compiled = nil
        }

        guard let compiled else { return nil }

        // Precompute O(1) capture-index -> SyntaxCapture? table once per query
        var captureMap: [SyntaxCapture?] = []
        captureMap.reserveCapacity(compiled.captureCount)
        for idx in 0..<compiled.captureCount {
            let capture = compiled.captureName(for: idx).flatMap { SyntaxCapture.from(captureName: $0) }
            captureMap.append(capture)
        }
        let entry = CompiledQuery(
            query: compiled,
            captureMap: captureMap,
            hasPredicates: compiled.hasPredicates
        )

        lock.lock()
        cachedQueries[language] = entry
        lock.unlock()
        return entry
    }

    private static let baseCHighlightQuery = """
    (comment) @comment
    (string_literal) @string
    (system_lib_string) @string
    (char_literal) @string
    (number_literal) @number
    (true) @constant
    (false) @constant
    (null) @constant
    (primitive_type) @type
    (sized_type_specifier) @type
    (type_identifier) @type
    (field_identifier) @property
    (preproc_include) @keyword
    (preproc_def) @keyword
    (preproc_ifdef) @keyword
    (preproc_directive) @keyword
    (call_expression function: (identifier) @function)
    (function_declarator declarator: (identifier) @function)
    [
      "break" "case" "const" "continue" "default" "do" "else" "enum"
      "extern" "for" "goto" "if" "inline" "return" "sizeof" "static"
      "struct" "switch" "typedef" "union" "volatile" "while"
    ] @keyword
    """

    private func stripJSXPatterns(from jsQuery: String) -> String {
        // Filter out lines referencing jsx_ nodes when targeting non-JSX TypeScript
        let lines = jsQuery.components(separatedBy: "\n")
        var filtered: [String] = []
        var skipDepth = 0
        for line in lines {
            if skipDepth > 0 {
                skipDepth += line.filter { $0 == "(" }.count
                skipDepth -= line.filter { $0 == ")" }.count
                continue
            }
            if line.contains("jsx_") {
                let delta = line.filter { $0 == "(" }.count - line.filter { $0 == ")" }.count
                if delta > 0 { skipDepth = delta }
                continue
            }
            filtered.append(line)
        }
        return filtered.joined(separator: "\n")
    }

    // MARK: - Syntax Highlighting

    public func highlightLines(
        _ lines: [String],
        language: DiffLanguage,
        lineRanges: [Range<Int>]? = nil
    ) -> [[SyntaxToken]] {
        guard !lines.isEmpty else { return [] }
        guard let tsLang = tsLanguage(for: language),
              let compiled = compiledHighlightQuery(for: language) else {
            return Array(repeating: [], count: lines.count)
        }

        let normalizedRanges: [Range<Int>]?
        if let lineRanges {
            let clamped = lineRanges.compactMap { r -> Range<Int>? in
                let lo = max(0, min(r.lowerBound, lines.count))
                let hi = max(lo, min(r.upperBound, lines.count))
                return hi > lo ? lo..<hi : nil
            }.sorted { $0.lowerBound < $1.lowerBound }
            if clamped.isEmpty {
                return Array(repeating: [], count: lines.count)
            }
            var merged: [Range<Int>] = []
            merged.reserveCapacity(clamped.count)
            for r in clamped {
                if let last = merged.last, r.lowerBound <= last.upperBound {
                    merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
                } else {
                    merged.append(r)
                }
            }
            // If merged ranges already cover the entire file, skip setPointRange overhead
            if merged.count == 1 && merged[0].lowerBound == 0 && merged[0].upperBound == lines.count {
                normalizedRanges = nil
            } else {
                normalizedRanges = merged
            }
        } else {
            normalizedRanges = nil
        }

        let fullText = lines.joined(separator: "\n")
        let parser = Parser()
        do {
            try parser.setLanguage(tsLang)
        } catch {
            return Array(repeating: [], count: lines.count)
        }

        guard let tree = parser.parse(fullText) else {
            return Array(repeating: [], count: lines.count)
        }

        let captureMap = compiled.captureMap
        let captureMapCount = captureMap.count
        var perLine: [[SyntaxToken]] = Array(repeating: [], count: lines.count)
        let lineUTF16Counts = lines.map { $0.utf16.count }
        let lineCount = lines.count

        @inline(__always)
        func recordMatch(_ match: QueryMatch, rowFilter: Range<Int>?) {
            for capture in match.captures {
                let idx = capture.index
                guard idx >= 0 && idx < captureMapCount, let kind = captureMap[idx] else {
                    continue
                }
                let pointRange = capture.node.pointRange
                let startRow = Int(pointRange.lowerBound.row)
                let endRow = Int(pointRange.upperBound.row)
                // SwiftTreeSitter parses Strings using TSInputEncodingUTF16LE, so point.column is in UTF-16 bytes (2 bytes per UTF-16 code unit).
                let startUTF16Col = Int(pointRange.lowerBound.column) / 2
                let endUTF16Col = Int(pointRange.upperBound.column) / 2

                guard startRow >= 0 && startRow < lineCount else { continue }
                let clampedEndRow = min(endRow, lineCount - 1)
                let iterStart: Int
                let iterEnd: Int
                if let rowFilter {
                    iterStart = max(startRow, rowFilter.lowerBound)
                    iterEnd = min(clampedEndRow, rowFilter.upperBound - 1)
                    guard iterStart <= iterEnd else { continue }
                } else {
                    iterStart = startRow
                    iterEnd = clampedEndRow
                }

                for row in iterStart...iterEnd {
                    let rowUTF16Len = lineUTF16Counts[row]
                    if rowUTF16Len == 0 { continue }

                    let colStartUTF16 = (row == startRow) ? startUTF16Col : 0
                    let colEndUTF16 = (row == endRow) ? endUTF16Col : rowUTF16Len

                    let clampedStart = max(0, min(colStartUTF16, rowUTF16Len))
                    let clampedEnd = max(clampedStart, min(colEndUTF16, rowUTF16Len))
                    let length = clampedEnd - clampedStart
                    if length > 0 {
                        perLine[row].append(SyntaxToken(
                            range: CharacterRange(location: clampedStart, length: length),
                            capture: kind
                        ))
                    }
                }
            }
        }

        let predicateContext: SwiftTreeSitter.Predicate.Context? = compiled.hasPredicates
            ? SwiftTreeSitter.Predicate.Context(textProvider: fullText.predicateTextProvider)
            : nil

        if let ranges = normalizedRanges {
            for r in ranges {
                let cursor = compiled.query.execute(in: tree)
                cursor.setPointRange(
                    range: Point(row: r.lowerBound, column: 0)..<Point(row: r.upperBound, column: 0)
                )
                if let predicateContext {
                    for match in cursor.resolve(with: predicateContext) {
                        recordMatch(match, rowFilter: r)
                    }
                } else {
                    for match in cursor {
                        recordMatch(match, rowFilter: r)
                    }
                }
            }
        } else {
            let cursor = compiled.query.execute(in: tree)
            if let predicateContext {
                for match in cursor.resolve(with: predicateContext) {
                    recordMatch(match, rowFilter: nil)
                }
            } else {
                for match in cursor {
                    recordMatch(match, rowFilter: nil)
                }
            }
        }

        return perLine
    }

    // MARK: - AST +block Expansion

    private static let blockNodeTypes: Set<String> = [
        // Swift
        "function_declaration", "init_declaration", "deinit_declaration",
        "class_declaration", "protocol_declaration", "extension_declaration",
        "computed_property", "subscript_declaration",
        "if_statement", "guard_statement", "for_statement", "while_statement",
        "repeat_while_statement", "switch_statement", "do_statement", "closure_expression",
        "function_body", "class_body", "enum_class_body", "protocol_body",
        // Rust
        "function_item", "impl_item", "struct_item", "enum_item", "trait_item", "mod_item",
        "if_expression", "match_expression", "for_expression", "while_expression", "loop_expression",
        "block", "declaration_list", "field_declaration_list", "enum_variant_list",
        // C / C++
        "function_definition", "class_specifier", "struct_specifier", "enum_specifier",
        "namespace_definition", "compound_statement", "for_range_loop",
        "try_statement", "catch_clause",
        // JavaScript / TypeScript
        "method_definition", "arrow_function", "function_expression",
        "interface_declaration", "type_alias_declaration", "enum_declaration",
        "statement_block", "class_body", "switch_body", "object",
        "export_statement", "lexical_declaration"
    ]

    public func extractBlocks(from lines: [String], language: DiffLanguage) -> [ASTBlockRange] {
        guard !lines.isEmpty, let tsLang = tsLanguage(for: language) else { return [] }
        let fullText = lines.joined(separator: "\n")
        let parser = Parser()
        guard (try? parser.setLanguage(tsLang)) != nil,
              let tree = parser.parse(fullText),
              let root = tree.rootNode else {
            return []
        }

        var blocks: [ASTBlockRange] = []
        collectBlocks(node: root, into: &blocks)
        return blocks
    }

    private func collectBlocks(node: Node, into blocks: inout [ASTBlockRange]) {
        if let type = node.nodeType, Self.blockNodeTypes.contains(type) {
            let startLine = Int(node.pointRange.lowerBound.row)
            let endLine = Int(node.pointRange.upperBound.row)
            if endLine > startLine {
                blocks.append(ASTBlockRange(startLine: startLine, endLine: endLine, nodeType: type))
            }
        }
        for i in 0..<node.namedChildCount {
            if let child = node.namedChild(at: i) {
                collectBlocks(node: child, into: &blocks)
            }
        }
    }

    /// Computes how many lines to expand in `direction` to reveal a complete AST code block.
    /// `hiddenStartLine` and `hiddenEndLine` are 0-based inclusive file line indices of the hidden region.
    public func computeBlockExpansion(
        lines: [String],
        language: DiffLanguage,
        hiddenStartLine: Int,
        hiddenEndLine: Int,
        direction: BlockExpansionDirection
    ) -> Int {
        let maxExpand = max(1, hiddenEndLine - hiddenStartLine + 1)
        let blocks = extractBlocks(from: lines, language: language)
        guard !blocks.isEmpty else {
            return min(10, maxExpand)
        }

        switch direction {
        case .down:
            // User clicked "+block" on the top edge of the collapsed region.
            // The visible line immediately above is `hiddenStartLine - 1`.
            let anchor = max(0, hiddenStartLine - 1)

            // 1. If the anchor line is inside a block whose end extends into the hidden region, expand to its endLine.
            let enclosing = blocks
                .filter { $0.startLine <= anchor && $0.endLine >= hiddenStartLine }
                .sorted { $0.lineSpan < $1.lineSpan }
            if let best = enclosing.first {
                let targetEnd = min(best.endLine, hiddenEndLine)
                let count = targetEnd - hiddenStartLine + 1
                if count > 0 { return min(count, maxExpand) }
            }

            // 2. Otherwise, find the first block starting inside the hidden region and expand through its endLine.
            let upcoming = blocks
                .filter { $0.startLine >= hiddenStartLine && $0.startLine <= hiddenEndLine }
                .sorted { ($0.startLine, -$0.lineSpan) < ($1.startLine, -$1.lineSpan) }
            if let nextBlock = upcoming.first {
                let targetEnd = min(nextBlock.endLine, hiddenEndLine)
                let count = targetEnd - hiddenStartLine + 1
                if count > 0 { return min(count, maxExpand) }
            }

            return min(10, maxExpand)

        case .up:
            // User clicked "+block" on the bottom edge of the collapsed region.
            // The visible line immediately below is `hiddenEndLine + 1`.
            let anchor = min(lines.count - 1, hiddenEndLine + 1)

            // 1. If the anchor line is inside a block whose start extends upward into the hidden region, expand to its startLine.
            let enclosing = blocks
                .filter { $0.startLine <= hiddenEndLine && $0.endLine >= anchor }
                .sorted { $0.lineSpan < $1.lineSpan }
            if let best = enclosing.first {
                let targetStart = max(best.startLine, hiddenStartLine)
                let count = hiddenEndLine - targetStart + 1
                if count > 0 { return min(count, maxExpand) }
            }

            // 2. Otherwise, find the last block ending inside the hidden region and expand up to its startLine.
            let preceding = blocks
                .filter { $0.endLine >= hiddenStartLine && $0.endLine <= hiddenEndLine }
                .sorted { ($0.endLine, $0.lineSpan) > ($1.endLine, $1.lineSpan) }
            if let prevBlock = preceding.first {
                let targetStart = max(prevBlock.startLine, hiddenStartLine)
                let count = hiddenEndLine - targetStart + 1
                if count > 0 { return min(count, maxExpand) }
            }

            return min(10, maxExpand)
        }
    }
}

// MARK: - Word Hover Tokenization

public enum WordMatcher {
    private static func isWordChar(_ unit: UInt16) -> Bool {
        // ASCII letters, digits, underscore
        (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122)
            || (unit >= 48 && unit <= 57) || unit == 95
    }

    public static func word(atUTF16Offset offset: Int, in text: String) -> String? {
        let units = Array(text.utf16)
        guard offset >= 0 && offset < units.count else { return nil }
        guard isWordChar(units[offset]) else { return nil }

        var start = offset
        while start > 0 && isWordChar(units[start - 1]) {
            start -= 1
        }
        var end = offset + 1
        while end < units.count && isWordChar(units[end]) {
            end += 1
        }

        let slice = units[start..<end]
        let word = String(decoding: slice, as: UTF16.self)
        // Skip single-character noise or pure numbers? Keep >= 2 chars (or single letter identifiers are ok too, but >= 2 feels much cleaner!)
        guard word.count >= 2 else { return nil }
        return word
    }

    public static func occurrences(of word: String, in text: String) -> [CharacterRange] {
        guard !word.isEmpty else { return [] }
        let textUnits = Array(text.utf16)
        let wordUnits = Array(word.utf16)
        let wLen = wordUnits.count
        guard textUnits.count >= wLen else { return [] }

        var results: [CharacterRange] = []
        var i = 0
        while i <= textUnits.count - wLen {
            var matched = true
            for j in 0..<wLen {
                if textUnits[i + j] != wordUnits[j] {
                    matched = false
                    break
                }
            }
            if matched {
                let leftOK = (i == 0) || !isWordChar(textUnits[i - 1])
                let rightOK = (i + wLen == textUnits.count) || !isWordChar(textUnits[i + wLen])
                if leftOK && rightOK {
                    results.append(CharacterRange(location: i, length: wLen))
                    i += wLen
                    continue
                }
            }
            i += 1
        }
        return results
    }
}

/// Tracks hovered vs. click-pinned word highlight state.
/// When a word is pinned, it remains the active highlight across mouse moves,
/// pointer exits, and scrolling until unpinned or replaced by clicking another word.
public struct WordHighlightState: Sendable, Equatable {
    public private(set) var hoveredWord: String?
    public private(set) var pinnedWord: String?

    public var activeWord: String? {
        pinnedWord ?? hoveredWord
    }

    public var isPinned: Bool {
        pinnedWord != nil
    }

    public init(hoveredWord: String? = nil, pinnedWord: String? = nil) {
        self.hoveredWord = hoveredWord
        self.pinnedWord = pinnedWord
    }

    /// Updates the hovered word without disturbing any active pin.
    /// Returns `true` if `activeWord` changed.
    @discardableResult
    public mutating func setHoveredWord(_ word: String?) -> Bool {
        let previous = activeWord
        hoveredWord = (word?.isEmpty == true) ? nil : word
        return activeWord != previous
    }

    /// Pins `word` (replacing any previously pinned word).
    /// Passing `nil` or an empty string unpins and clears hover (clicking empty space).
    /// Returns `true` if `activeWord` changed.
    @discardableResult
    public mutating func clickWord(_ word: String?) -> Bool {
        let previous = activeWord
        if let word, !word.isEmpty {
            pinnedWord = word
            hoveredWord = word
        } else {
            pinnedWord = nil
            hoveredWord = nil
        }
        return activeWord != previous
    }

    /// Unpins any pinned word. When `clearHover` is `true` (e.g. clicking empty space),
    /// hover is also cleared; when `false` (e.g. pressing Escape), any word currently
    /// under the pointer becomes active immediately.
    /// Returns `true` if `activeWord` changed.
    @discardableResult
    public mutating func unpin(clearHover: Bool = true) -> Bool {
        let previous = activeWord
        pinnedWord = nil
        if clearHover {
            hoveredWord = nil
        }
        return activeWord != previous
    }

    /// Clears both pinned and hovered words (e.g. switching documents or drag-selecting text).
    /// Returns `true` if `activeWord` changed.
    @discardableResult
    public mutating func clearAll() -> Bool {
        let previous = activeWord
        pinnedWord = nil
        hoveredWord = nil
        return activeWord != previous
    }
}
