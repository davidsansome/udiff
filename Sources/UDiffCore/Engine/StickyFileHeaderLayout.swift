#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

/// Vertical bounds of a file card within the flattened diff table (flipped coordinates: Y increases downward).
public struct StickyFileSection: Equatable, Sendable {
    public let fileID: String
    /// Top Y of the file's inline header row.
    public let headerMinY: CGFloat
    /// Height of the file's header row (typically 36pt).
    public let headerHeight: CGFloat
    /// Bottom Y of the file's content area where the sticky header finishes scrolling off
    /// (typically the top edge of the rounded card footer row).
    public let stickyEndY: CGFloat

    public init(fileID: String, headerMinY: CGFloat, headerHeight: CGFloat, stickyEndY: CGFloat) {
        self.fileID = fileID
        self.headerMinY = headerMinY
        self.headerHeight = headerHeight
        self.stickyEndY = stickyEndY
    }
}

/// Visual state of the pinned filename header for a given vertical scroll position.
public struct StickyFileHeaderState: Equatable, Sendable {
    public let fileID: String
    /// Vertical offset in top-down viewport coordinates (`0` when pinned flush at top,
    /// negative in `(-headerHeight, 0)` while scrolling off at the end of the file).
    public let yOffset: CGFloat
    /// Height of the header bar.
    public let headerHeight: CGFloat
    /// Normalized shadow opacity in `0...1` (fades in as the header pins, fades out as it approaches push-off).
    public let shadowProgress: CGFloat

    /// How many points of the sticky header are currently visible below the top edge of the viewport.
    public var visibleHeight: CGFloat {
        max(0, min(headerHeight, headerHeight + yOffset))
    }

    public init(fileID: String, yOffset: CGFloat, headerHeight: CGFloat, shadowProgress: CGFloat) {
        self.fileID = fileID
        self.yOffset = yOffset
        self.headerHeight = headerHeight
        self.shadowProgress = shadowProgress
    }
}

/// Pure layout calculations for sticky filename headers and sticky-header-aware programmatic scrolling.
public enum StickyFileHeaderLayout {
    public static let defaultShadowFadeDistance: CGFloat = 8.0

    /// Computes which file header (if any) should be pinned for `scrollTopY`.
    /// `sections` must be sorted in ascending order of `headerMinY`.
    public static func state(
        forScrollTopY scrollTopY: CGFloat,
        sections: [StickyFileSection],
        shadowFadeDistance: CGFloat = defaultShadowFadeDistance
    ) -> StickyFileHeaderState? {
        guard !sections.isEmpty else { return nil }

        // Binary search for the last section whose `headerMinY < scrollTopY`.
        var lo = 0
        var hi = sections.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if sections[mid].headerMinY < scrollTopY {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        let candidateIndex = lo - 1
        guard candidateIndex >= 0 else { return nil }

        return state(
            forScrollTopY: scrollTopY,
            section: sections[candidateIndex],
            shadowFadeDistance: shadowFadeDistance
        )
    }

    /// Computes the pinned header state for a single candidate section whose `headerMinY < scrollTopY`.
    public static func state(
        forScrollTopY scrollTopY: CGFloat,
        section: StickyFileSection,
        shadowFadeDistance: CGFloat = defaultShadowFadeDistance
    ) -> StickyFileHeaderState? {
        guard section.headerHeight > 0,
              scrollTopY > section.headerMinY,
              scrollTopY < section.stickyEndY else {
            return nil
        }

        let yOffset = min(0, (section.stickyEndY - section.headerHeight) - scrollTopY)
        guard yOffset > -section.headerHeight else { return nil }

        let scrolledPastHeader = scrollTopY - section.headerMinY
        let remainingBelowHeader = section.stickyEndY - (scrollTopY + section.headerHeight)

        let shadowProgress: CGFloat
        if shadowFadeDistance <= 0 {
            shadowProgress = remainingBelowHeader > 0 ? 1.0 : 0.0
        } else {
            let fadeIn = min(1.0, max(0.0, scrolledPastHeader / shadowFadeDistance))
            let fadeOut = min(1.0, max(0.0, remainingBelowHeader / shadowFadeDistance))
            shadowProgress = min(fadeIn, fadeOut)
        }

        return StickyFileHeaderState(
            fileID: section.fileID,
            yOffset: yOffset,
            headerHeight: section.headerHeight,
            shadowProgress: shadowProgress
        )
    }

    /// Computes the target `bounds.origin.y` to bring a row comfortably into view below a pinned header
    /// of height `stickyHeaderHeight`, or returns `nil` if the row is already comfortably visible
    /// in the unobstructed vertical band.
    public static func centeredScrollY(
        forRowMinY rowMinY: CGFloat,
        rowMaxY: CGFloat,
        visibleMinY: CGFloat,
        visibleHeight: CGFloat,
        stickyHeaderHeight: CGFloat
    ) -> CGFloat? {
        guard visibleHeight > 0 else { return nil }
        let effectiveTopInset = min(max(0, stickyHeaderHeight), visibleHeight)
        let unobstructedHeight = max(0, visibleHeight - effectiveTopInset)
        let bandMargin = min(unobstructedHeight * 0.18, 90)
        let safeTop = visibleMinY + effectiveTopInset + max(8, bandMargin)
        let safeBottom = visibleMinY + visibleHeight - bandMargin

        if safeTop <= safeBottom && rowMinY >= safeTop && rowMaxY <= safeBottom {
            return nil
        }

        let rowMidY = (rowMinY + rowMaxY) / 2.0
        return rowMidY - (effectiveTopInset + unobstructedHeight / 2.0)
    }
}
