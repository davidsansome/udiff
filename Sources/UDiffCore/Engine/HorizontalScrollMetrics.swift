#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

/// Pure geometry and clamping helpers for synchronized dual-pane horizontal scrolling.
public enum HorizontalScrollMetrics {
    /// Returns the UTF-16 length of `text` after expanding each tab (`\t`) to 4 spaces,
    /// matching how `CodeRowCellView` renders tabs.
    public static func expandedUTF16Length(of text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var extra = 0
        for unit in text.utf16 where unit == 9 {
            extra += 3
        }
        return text.utf16.count + extra
    }

    /// Returns the usable code viewport width inside one pane (left or right) of the side-by-side card.
    /// Uses the narrower of the two panes (which differ by at most 1pt due to the 1pt center divider)
    /// so scrolling to the maximum offset reveals the end of the longest line in both panes.
    public static func codeViewportWidth(
        containerWidth: CGFloat,
        cardHorizontalInset: CGFloat,
        gutterWidth: CGFloat
    ) -> CGFloat {
        let cardWidth = max(0, containerWidth - cardHorizontalInset * 2.0)
        let halfW = floor(cardWidth / 2.0)
        let leftCodeWidth = max(0, halfW - gutterWidth)
        let rightCodeWidth = max(0, (cardWidth - halfW - 1.0) - gutterWidth)
        return min(leftCodeWidth, rightCodeWidth)
    }

    /// Maximum horizontal scroll offset in points for the given content and pane viewport widths.
    public static func maxOffset(contentWidth: CGFloat, viewportWidth: CGFloat) -> CGFloat {
        max(0, ceil(contentWidth - viewportWidth))
    }

    /// Clamps a horizontal scroll offset into `0...max(0, maxOffset)`.
    public static func clampedOffset(_ offset: CGFloat, maxOffset: CGFloat) -> CGFloat {
        guard maxOffset > 0 else { return 0 }
        return max(0, min(offset, maxOffset))
    }

    /// Applies an AppKit `NSEvent.scrollingDeltaX` (where negative delta reveals content to the right)
    /// and clamps the resulting offset.
    public static func updatedOffset(
        current: CGFloat,
        deltaX: CGFloat,
        isPrecise: Bool,
        stepWidth: CGFloat,
        maxOffset: CGFloat
    ) -> CGFloat {
        guard maxOffset > 0 else { return 0 }
        let delta = isPrecise ? deltaX : (deltaX * stepWidth)
        return clampedOffset(current - delta, maxOffset: maxOffset)
    }

    /// Computes the horizontal `NSScroller.knobProportion` in `0.05...1.0`.
    public static func knobProportion(viewportWidth: CGFloat, contentWidth: CGFloat) -> CGFloat {
        guard contentWidth > 0, viewportWidth < contentWidth else { return 1.0 }
        return max(0.05, min(1.0, viewportWidth / contentWidth))
    }

    /// Converts a horizontal scroll offset into a normalized `NSScroller.doubleValue` (`0...1`).
    public static func scrollerValue(offset: CGFloat, maxOffset: CGFloat) -> Double {
        guard maxOffset > 0 else { return 0 }
        return Double(clampedOffset(offset, maxOffset: maxOffset) / maxOffset)
    }

    /// Converts a normalized `NSScroller.doubleValue` (`0...1`) back into a horizontal scroll offset.
    public static func offset(forScrollerValue value: Double, maxOffset: CGFloat) -> CGFloat {
        guard maxOffset > 0 else { return 0 }
        return clampedOffset(CGFloat(value) * maxOffset, maxOffset: maxOffset)
    }

    /// Maps a horizontal pointer position (`localX`, relative to the left edge of the card)
    /// to the corresponding side (`.old` / `.new`) and expanded UTF-16 column index,
    /// accounting for the fixed gutters and synchronized `horizontalScrollOffset`.
    public static func hitTestColumn(
        localX: CGFloat,
        cardWidth: CGFloat,
        gutterWidth: CGFloat,
        textLeftPadding: CGFloat,
        horizontalScrollOffset: CGFloat,
        advance: CGFloat
    ) -> (side: DiffSide, column: Int)? {
        guard cardWidth > 0, advance > 0, localX >= 0, localX <= cardWidth else { return nil }
        let halfW = floor(cardWidth / 2.0)

        if localX < halfW {
            let viewportX = localX - gutterWidth
            guard viewportX >= 0 else { return nil }
            let textX = viewportX - textLeftPadding + horizontalScrollOffset
            guard textX >= 0 else { return nil }
            return (.old, Int(floor(textX / advance)))
        } else if localX >= halfW + 1.0 {
            let viewportX = (localX - halfW - 1.0) - gutterWidth
            guard viewportX >= 0 else { return nil }
            let textX = viewportX - textLeftPadding + horizontalScrollOffset
            guard textX >= 0 else { return nil }
            return (.new, Int(floor(textX / advance)))
        } else {
            // On the 1pt center divider
            return nil
        }
    }
}
