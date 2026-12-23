import Foundation
import UDiffCore

enum ImageDiffMode: String, CaseIterable, Identifiable, Hashable, Sendable {
    case sideBySide
    case pixelDiff
    case compare

    var id: String { rawValue }

    var title: String {
        switch self {
        case .sideBySide: return "Side by Side"
        case .pixelDiff: return "Pixel Diff"
        case .compare: return "Compare"
        }
    }
}

// MARK: - Layout Metrics (Shared by row-height calculation and drawing)

enum ImageDiffLayout {
    static let sideBySideBarHeight: CGFloat = 30
    static let singlePaneBarHeight: CGFloat = 36
    static let verticalPadding: CGFloat = 28
    static let horizontalPadding: CGFloat = 14
    static let minSideBySideImageHeight: CGFloat = 120
    static let maxSideBySideImageHeight: CGFloat = 440
    static let minSinglePaneImageHeight: CGFloat = 140
    static let maxSinglePaneImageHeight: CGFloat = 500

    static func fittedSize(pixelSize: ImagePixelSize?, maxWidth: CGFloat, maxHeight: CGFloat) -> CGSize {
        guard let pixelSize, pixelSize.width > 0, pixelSize.height > 0 else {
            return CGSize(width: min(maxWidth, 240), height: min(maxHeight, 140))
        }
        let w = CGFloat(pixelSize.width)
        let h = CGFloat(pixelSize.height)
        let scale = min(1.0, min(maxWidth / w, maxHeight / h))
        return CGSize(width: max(1, floor(w * scale)), height: max(1, floor(h * scale)))
    }

    static func imageAreaHeight(for imageDiff: ImageDiffData, mode: ImageDiffMode, cardWidth: CGFloat) -> CGFloat {
        switch mode {
        case .sideBySide:
            let paneWidth = max(120, (cardWidth - 1) / 2 - horizontalPadding * 2)
            let oldH = imageDiff.oldPixelSize.map {
                fittedSize(pixelSize: $0, maxWidth: paneWidth, maxHeight: maxSideBySideImageHeight).height
            } ?? 0
            let newH = imageDiff.newPixelSize.map {
                fittedSize(pixelSize: $0, maxWidth: paneWidth, maxHeight: maxSideBySideImageHeight).height
            } ?? 0
            return max(minSideBySideImageHeight, min(maxSideBySideImageHeight, max(oldH, newH)))

        case .pixelDiff, .compare:
            let paneWidth = max(200, cardWidth - horizontalPadding * 2)
            let fitted = fittedSize(pixelSize: imageDiff.maxPixelSize, maxWidth: paneWidth, maxHeight: maxSinglePaneImageHeight)
            return max(minSinglePaneImageHeight, min(maxSinglePaneImageHeight, fitted.height))
        }
    }

    static func rowHeight(for imageDiff: ImageDiffData, mode: ImageDiffMode, cardWidth: CGFloat) -> CGFloat {
        let barHeight = (mode == .sideBySide) ? sideBySideBarHeight : singlePaneBarHeight
        return barHeight + 1 + verticalPadding + imageAreaHeight(for: imageDiff, mode: mode, cardWidth: cardWidth)
    }
}
