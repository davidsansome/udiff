import Foundation

public struct CollapsedDivider: Identifiable, Hashable, Sendable {
    public let id: Int
    public let gapIndex: Int
    public let rowRange: Range<Int>
    public let hiddenLineCount: Int
    public let canExpandDown: Bool
    public let canExpandUp: Bool
    public let isUnloaded: Bool
    public let supportsBlockExpansion: Bool

    public init(
        gapIndex: Int,
        rowRange: Range<Int>,
        hiddenLineCount: Int,
        canExpandDown: Bool,
        canExpandUp: Bool,
        isUnloaded: Bool,
        supportsBlockExpansion: Bool
    ) {
        self.id = gapIndex
        self.gapIndex = gapIndex
        self.rowRange = rowRange
        self.hiddenLineCount = hiddenLineCount
        self.canExpandDown = canExpandDown
        self.canExpandUp = canExpandUp
        self.isUnloaded = isUnloaded
        self.supportsBlockExpansion = supportsBlockExpansion
    }
}

public enum DisplayItem: Identifiable, Hashable, Sendable {
    case row(SideBySideRow)
    case divider(CollapsedDivider)

    public var id: String {
        switch self {
        case .row(let row): return "r-\(row.id)"
        case .divider(let div): return "d-\(div.gapIndex)-\(div.rowRange.lowerBound)-\(div.rowRange.upperBound)"
        }
    }
}

public struct GapExpansion: Hashable, Sendable {
    public var fromTop: Int = 0
    public var fromBottom: Int = 0
    public var expandAll: Bool = false

    public init(fromTop: Int = 0, fromBottom: Int = 0, expandAll: Bool = false) {
        self.fromTop = fromTop
        self.fromBottom = fromBottom
        self.expandAll = expandAll
    }
}

public enum SideBySideBuilder {
    public static func buildFileDiff(
        from patch: ParsedFilePatch,
        oldLines: [String]?,
        newLines: [String]?,
        imageDiff: ImageDiffData? = nil
    ) -> FileDiff {
        let language = DiffLanguage.detect(from: patch.status == .deleted ? patch.oldPath : patch.newPath)

        if patch.status == .binary || imageDiff != nil {
            return FileDiff(
                oldPath: patch.oldPath,
                newPath: patch.newPath,
                status: imageDiff != nil ? patch.underlyingStatus : patch.status,
                language: language,
                oldLines: nil,
                newLines: nil,
                rows: [],
                addedCount: 0,
                deletedCount: 0,
                imageDiff: imageDiff
            )
        }

        var rows: [SideBySideRow] = []
        if let oldCount = oldLines?.count, let newCount = newLines?.count {
            rows.reserveCapacity(max(oldCount, newCount) + 16)
        } else if let count = oldLines?.count ?? newLines?.count {
            rows.reserveCapacity(count + 16)
        }
        var nextId = 0
        var addedCount = 0
        var deletedCount = 0

        let hasFullSource = (oldLines != nil || patch.status == .added)
            && (newLines != nil || patch.status == .deleted)

        if hasFullSource {
            let oldSrc = oldLines ?? []
            let newSrc = newLines ?? []
            var oldCursor = 1 // 1-based line number
            var newCursor = 1

            for hunk in patch.hunks {
                // Emit unchanged lines between previous cursor and hunk start
                let targetOld = max(hunk.oldStart, oldCursor)
                let targetNew = max(hunk.newStart, newCursor)
                let unchangedCount = min(
                    max(0, targetOld - oldCursor),
                    max(0, targetNew - newCursor)
                )
                if unchangedCount > 0 {
                    for offset in 0..<unchangedCount {
                        let oLine = oldCursor + offset
                        let nLine = newCursor + offset
                        let oText = oLine <= oldSrc.count ? oldSrc[oLine - 1] : ""
                        let nText = nLine <= newSrc.count ? newSrc[nLine - 1] : ""
                        rows.append(SideBySideRow(
                            id: nextId,
                            kind: .unchanged,
                            oldLineNumber: oLine,
                            newLineNumber: nLine,
                            oldText: oText,
                            newText: nText
                        ))
                        nextId += 1
                    }
                    oldCursor += unchangedCount
                    newCursor += unchangedCount
                }

                // Now process the hunk itself
                let (hunkRows, oAdvance, nAdvance, added, deleted) = alignHunk(
                    hunk,
                    startId: nextId,
                    oldStart: hunk.oldStart == 0 ? 1 : hunk.oldStart,
                    newStart: hunk.newStart == 0 ? 1 : hunk.newStart
                )
                rows.append(contentsOf: hunkRows)
                nextId += hunkRows.count
                addedCount += added
                deletedCount += deleted

                oldCursor = (hunk.oldStart == 0 ? 1 : hunk.oldStart) + oAdvance
                newCursor = (hunk.newStart == 0 ? 1 : hunk.newStart) + nAdvance
            }

            // Emit remaining unchanged lines after the last hunk
            while oldCursor <= oldSrc.count && newCursor <= newSrc.count {
                rows.append(SideBySideRow(
                    id: nextId,
                    kind: .unchanged,
                    oldLineNumber: oldCursor,
                    newLineNumber: newCursor,
                    oldText: oldSrc[oldCursor - 1],
                    newText: newSrc[newCursor - 1]
                ))
                nextId += 1
                oldCursor += 1
                newCursor += 1
            }
        } else {
            // Standalone .diff / .patch without full file source
            var prevOldEnd = 1
            var prevNewEnd = 1

            for hunk in patch.hunks {
                let hunkOldStart = max(1, hunk.oldStart)
                let hunkNewStart = max(1, hunk.newStart)
                let skippedOld = max(0, hunkOldStart - prevOldEnd)
                let skippedNew = max(0, hunkNewStart - prevNewEnd)
                let skipped = max(skippedOld, skippedNew)

                if skipped > 0 {
                    rows.append(SideBySideRow(
                        id: nextId,
                        kind: .unloadedGap(hiddenCount: skipped),
                        oldLineNumber: nil,
                        newLineNumber: nil,
                        oldText: nil,
                        newText: nil
                    ))
                    nextId += 1
                }

                let (hunkRows, oAdvance, nAdvance, added, deleted) = alignHunk(
                    hunk,
                    startId: nextId,
                    oldStart: hunkOldStart,
                    newStart: hunkNewStart
                )
                rows.append(contentsOf: hunkRows)
                nextId += hunkRows.count
                addedCount += added
                deletedCount += deleted

                prevOldEnd = hunkOldStart + oAdvance
                prevNewEnd = hunkNewStart + nAdvance
            }
        }

        return FileDiff(
            oldPath: patch.oldPath,
            newPath: patch.newPath,
            status: patch.status,
            language: language,
            oldLines: oldLines,
            newLines: newLines,
            rows: rows,
            addedCount: addedCount,
            deletedCount: deletedCount
        )
    }

    private static func alignHunk(
        _ hunk: ParsedHunk,
        startId: Int,
        oldStart: Int,
        newStart: Int
    ) -> ([SideBySideRow], Int, Int, Int, Int) {
        var rows: [SideBySideRow] = []
        var nextId = startId
        var oldLine = oldStart
        var newLine = newStart
        var addedCount = 0
        var deletedCount = 0

        var i = 0
        let lines = hunk.lines
        while i < lines.count {
            let entry = lines[i]
            switch entry.kind {
            case .context:
                rows.append(SideBySideRow(
                    id: nextId,
                    kind: .unchanged,
                    oldLineNumber: oldLine,
                    newLineNumber: newLine,
                    oldText: entry.text,
                    newText: entry.text
                ))
                nextId += 1
                oldLine += 1
                newLine += 1
                i += 1

            case .deleted, .added:
                // Collect consecutive deleted and added lines to pair them cleanly side-by-side
                var deletedBatch: [String] = []
                var addedBatch: [String] = []
                while i < lines.count && lines[i].kind != .context {
                    if lines[i].kind == .deleted {
                        deletedBatch.append(lines[i].text)
                    } else {
                        addedBatch.append(lines[i].text)
                    }
                    i += 1
                }

                let pairedCount = min(deletedBatch.count, addedBatch.count)
                for idx in 0..<pairedCount {
                    let oldStr = deletedBatch[idx]
                    let newStr = addedBatch[idx]
                    let (oldHL, newHL) = computeIntralineDiff(old: oldStr, new: newStr)
                    rows.append(SideBySideRow(
                        id: nextId,
                        kind: .modified,
                        oldLineNumber: oldLine,
                        newLineNumber: newLine,
                        oldText: oldStr,
                        newText: newStr,
                        oldHighlights: oldHL,
                        newHighlights: newHL
                    ))
                    nextId += 1
                    oldLine += 1
                    newLine += 1
                    addedCount += 1
                    deletedCount += 1
                }

                if deletedBatch.count > pairedCount {
                    for idx in pairedCount..<deletedBatch.count {
                        rows.append(SideBySideRow(
                            id: nextId,
                            kind: .deleted,
                            oldLineNumber: oldLine,
                            newLineNumber: nil,
                            oldText: deletedBatch[idx],
                            newText: nil
                        ))
                        nextId += 1
                        oldLine += 1
                        deletedCount += 1
                    }
                }

                if addedBatch.count > pairedCount {
                    for idx in pairedCount..<addedBatch.count {
                        rows.append(SideBySideRow(
                            id: nextId,
                            kind: .added,
                            oldLineNumber: nil,
                            newLineNumber: newLine,
                            oldText: nil,
                            newText: addedBatch[idx]
                        ))
                        nextId += 1
                        newLine += 1
                        addedCount += 1
                    }
                }
            }
        }

        return (rows, oldLine - oldStart, newLine - newStart, addedCount, deletedCount)
    }

    /// Computes UTF-16 character highlight ranges for modified lines using common prefix/suffix trimming.
    public static func computeIntralineDiff(old: String, new: String) -> ([CharacterRange], [CharacterRange]) {
        if old == new { return ([], []) }
        let oldUnits = Array(old.utf16)
        let newUnits = Array(new.utf16)

        var prefix = 0
        let minLen = min(oldUnits.count, newUnits.count)
        while prefix < minLen && oldUnits[prefix] == newUnits[prefix] {
            prefix += 1
        }

        var suffix = 0
        while suffix < (minLen - prefix)
                && oldUnits[oldUnits.count - 1 - suffix] == newUnits[newUnits.count - 1 - suffix] {
            suffix += 1
        }

        let oldDiffLen = oldUnits.count - prefix - suffix
        let newDiffLen = newUnits.count - prefix - suffix

        let oldRanges = oldDiffLen > 0 ? [CharacterRange(location: prefix, length: oldDiffLen)] : []
        let newRanges = newDiffLen > 0 ? [CharacterRange(location: prefix, length: newDiffLen)] : []
        return (oldRanges, newRanges)
    }

    /// Computes the collapsed display items for a file given `contextLines` (default 6) and per-gap expansions.
    public static func buildDisplayItems(
        for file: FileDiff,
        contextLines: Int = 6,
        expansions: [Int: GapExpansion] = [:]
    ) -> [DisplayItem] {
        let rows = file.rows
        guard !rows.isEmpty else { return [] }

        // Deleted files are elided by default; clicking +all (or Expand All) reveals the full file.
        if file.status == .deleted {
            let expansion = expansions[0] ?? GapExpansion()
            if expansion.expandAll || (expansion.fromTop + expansion.fromBottom >= rows.count) {
                return rows.map { .row($0) }
            }
            return [
                .divider(CollapsedDivider(
                    gapIndex: 0,
                    rowRange: 0..<rows.count,
                    hiddenLineCount: rows.count,
                    canExpandDown: false,
                    canExpandUp: false,
                    isUnloaded: false,
                    supportsBlockExpansion: false
                ))
            ]
        }

        let safeContext = max(0, contextLines)

        // Identify all indices that are changed
        let changedIndices = rows.indices.filter { rows[$0].kind.isChanged }
        if changedIndices.isEmpty {
            // File has no changes (e.g. pure rename) — show all rows
            return rows.map { .row($0) }
        }

        // Mark base visible rows (changed rows + contextLines around each)
        var baseVisible = Array(repeating: false, count: rows.count)
        for idx in changedIndices {
            let lo = max(0, idx - safeContext)
            let hi = min(rows.count - 1, idx + safeContext)
            for j in lo...hi {
                if case .unloadedGap = rows[j].kind {
                    continue
                }
                baseVisible[j] = true
            }
        }

        // Group contiguous hidden runs into gaps
        var items: [DisplayItem] = []
        var gapIndex = 0
        var i = 0

        while i < rows.count {
            if case .unloadedGap(let count) = rows[i].kind {
                items.append(.divider(CollapsedDivider(
                    gapIndex: gapIndex,
                    rowRange: i..<(i + 1),
                    hiddenLineCount: count,
                    canExpandDown: false,
                    canExpandUp: false,
                    isUnloaded: true,
                    supportsBlockExpansion: false
                )))
                gapIndex += 1
                i += 1
                continue
            }

            if baseVisible[i] {
                items.append(.row(rows[i]))
                i += 1
                continue
            }

            // Start of a collapsible unchanged run
            let gapStart = i
            while i < rows.count && !baseVisible[i] {
                if case .unloadedGap = rows[i].kind { break }
                i += 1
            }
            let gapEnd = i // exclusive
            let totalHidden = gapEnd - gapStart

            let expansion = expansions[gapIndex] ?? GapExpansion()
            let hasRowAbove = gapStart > 0
            let hasRowBelow = gapEnd < rows.count

            if expansion.expandAll || (expansion.fromTop + expansion.fromBottom >= totalHidden) {
                for r in gapStart..<gapEnd {
                    items.append(.row(rows[r]))
                }
            } else {
                let topReveal = min(expansion.fromTop, totalHidden)
                let bottomReveal = min(expansion.fromBottom, totalHidden - topReveal)

                // Top expanded rows (expanding downward from the hunk above)
                if topReveal > 0 {
                    for r in gapStart..<(gapStart + topReveal) {
                        items.append(.row(rows[r]))
                    }
                }

                let hiddenStart = gapStart + topReveal
                let hiddenEnd = gapEnd - bottomReveal
                let remaining = hiddenEnd - hiddenStart

                if remaining > 0 {
                    items.append(.divider(CollapsedDivider(
                        gapIndex: gapIndex,
                        rowRange: hiddenStart..<hiddenEnd,
                        hiddenLineCount: remaining,
                        canExpandDown: hasRowAbove,
                        canExpandUp: hasRowBelow,
                        isUnloaded: false,
                        supportsBlockExpansion: file.language.supportsBlockExpansion
                    )))
                }

                // Bottom expanded rows (expanding upward from the hunk below)
                if bottomReveal > 0 {
                    for r in (gapEnd - bottomReveal)..<gapEnd {
                        items.append(.row(rows[r]))
                    }
                }
            }

            gapIndex += 1
        }

        return items
    }
}
