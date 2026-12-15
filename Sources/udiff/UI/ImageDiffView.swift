import AppKit
import SwiftUI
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

// MARK: - Layout Metrics (Shared between NSTableView heightOfRow & SwiftUI View)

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

// MARK: - Decoded Image & Pixel Diff Cache

@MainActor
final class ImageDiffRenderCache {
    static let shared = ImageDiffRenderCache()

    private final class DecodedImageBox: NSObject {
        let image: NSImage
        init(_ image: NSImage) { self.image = image }
    }

    private final class PixelDiffBox: NSObject {
        let image: NSImage
        let result: PixelDiffResult
        init(image: NSImage, result: PixelDiffResult) {
            self.image = image
            self.result = result
        }
    }

    private let imageCache: NSCache<NSString, DecodedImageBox> = {
        let c = NSCache<NSString, DecodedImageBox>()
        c.countLimit = 80
        c.totalCostLimit = 128 * 1024 * 1024
        return c
    }()

    private let pixelDiffCache: NSCache<NSString, PixelDiffBox> = {
        let c = NSCache<NSString, PixelDiffBox>()
        c.countLimit = 40
        c.totalCostLimit = 128 * 1024 * 1024
        return c
    }()

    nonisolated static let pixelDiffQueue = DispatchQueue(
        label: "udiff.imagediff.pixeldiff",
        qos: .userInitiated
    )

    func decodedImage(for data: Data?, digest: String?) -> NSImage? {
        guard let data, let digest else { return nil }
        let key = digest as NSString
        if let cached = imageCache.object(forKey: key) {
            return cached.image
        }
        guard let cgImage = ImageDiffEngine.decodeCGImage(from: data) else {
            return nil
        }
        let nsImage = NSImage(
            cgImage: cgImage,
            size: NSSize(width: cgImage.width, height: cgImage.height)
        )
        let cost = max(1, cgImage.width * cgImage.height * 4)
        imageCache.setObject(DecodedImageBox(nsImage), forKey: key, cost: cost)
        return nsImage
    }

    func cachedPixelDiff(cacheKey: String) -> (image: NSImage, result: PixelDiffResult)? {
        guard let box = pixelDiffCache.object(forKey: cacheKey as NSString) else { return nil }
        return (box.image, box.result)
    }

    func storePixelDiff(cacheKey: String, result: PixelDiffResult) -> NSImage {
        let nsImage = NSImage(
            cgImage: result.image,
            size: NSSize(width: result.width, height: result.height)
        )
        let cost = max(1, result.width * result.height * 4)
        pixelDiffCache.setObject(PixelDiffBox(image: nsImage, result: result), forKey: cacheKey as NSString, cost: cost)
        return nsImage
    }
}

// MARK: - Checkerboard Transparency Backdrop

private struct CheckerboardView: View {
    @Environment(\.colorScheme) private var colorScheme
    let squareSize: CGFloat = 8

    var body: some View {
        Canvas { context, size in
            let lightColor: Color = colorScheme == .dark
                ? Color(white: 0.165)
                : Color(white: 0.985)
            let darkColor: Color = colorScheme == .dark
                ? Color(white: 0.125)
                : Color(white: 0.925)

            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(lightColor))

            let cols = Int(ceil(size.width / squareSize))
            let rows = Int(ceil(size.height / squareSize))
            var darkPath = Path()
            for r in 0..<rows {
                let startCol = (r % 2 == 0) ? 1 : 0
                var c = startCol
                while c < cols {
                    darkPath.addRect(CGRect(
                        x: CGFloat(c) * squareSize,
                        y: CGFloat(r) * squareSize,
                        width: squareSize,
                        height: squareSize
                    ))
                    c += 2
                }
            }
            context.fill(darkPath, with: .color(darkColor))
        }
    }
}

// MARK: - Image Diff Card Content View (Embedded in NativeDiffTableView & SideBySideDiffView)

struct ImageDiffCardContentView: View {
    let file: FileDiff
    let imageDiff: ImageDiffData
    let mode: ImageDiffMode
    let compareShowsNew: Bool
    let onToggleCompareSide: (Bool) -> Void
    var cardWidth: CGFloat = 900
    var includeCardChrome: Bool = true
    var cardHorizontalInset: CGFloat = 10.0

    @State private var pixelDiffImage: NSImage?
    @State private var pixelDiffResult: PixelDiffResult?
    @State private var isComputingPixelDiff: Bool = false
    @State private var pixelDiffFailed: Bool = false

    private var oldImage: NSImage? {
        ImageDiffRenderCache.shared.decodedImage(for: imageDiff.oldData, digest: imageDiff.oldDigest)
    }

    private var newImage: NSImage? {
        ImageDiffRenderCache.shared.decodedImage(for: imageDiff.newData, digest: imageDiff.newDigest)
    }

    private var pixelDiffCacheKey: String {
        "\(imageDiff.oldDigest ?? "nil")|\(imageDiff.newDigest ?? "nil")"
    }

    private var pixelDiffTaskID: String {
        "\(mode.rawValue)|\(pixelDiffCacheKey)"
    }

    var body: some View {
        Group {
            if includeCardChrome {
                contentBody
                    .background(Color(nsColor: .textBackgroundColor))
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(Color(nsColor: UDiffTheme.cardBorder))
                            .frame(width: 1)
                    }
                    .overlay(alignment: .trailing) {
                        Rectangle()
                            .fill(Color(nsColor: UDiffTheme.cardBorder))
                            .frame(width: 1)
                    }
                    .padding(.horizontal, cardHorizontalInset)
                    .background(Color(nsColor: UDiffTheme.canvasBg))
            } else {
                contentBody
                    .background(Color(nsColor: .textBackgroundColor))
            }
        }
        .task(id: pixelDiffTaskID) {
            guard mode == .pixelDiff else { return }
            await loadPixelDiffIfNeeded()
        }
    }

    @ViewBuilder
    private var contentBody: some View {
        switch mode {
        case .sideBySide:
            sideBySideView
        case .pixelDiff:
            pixelDiffView
        case .compare:
            compareView
        }
    }

    // MARK: - Mode 1: Side by Side

    private var sideBySideView: some View {
        HStack(alignment: .top, spacing: 0) {
            sidePane(
                label: "Before",
                dotColor: .red,
                image: oldImage,
                pixelSize: imageDiff.oldPixelSize,
                byteCount: imageDiff.oldData?.count,
                emptyMessage: "No previous image (file added)"
            )

            Rectangle()
                .fill(Color(nsColor: .separatorColor).opacity(0.6))
                .frame(width: 1)

            sidePane(
                label: "After",
                dotColor: .green,
                image: newImage,
                pixelSize: imageDiff.newPixelSize,
                byteCount: imageDiff.newData?.count,
                emptyMessage: "Image deleted"
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder
    private func sidePane(
        label: String,
        dotColor: Color,
        image: NSImage?,
        pixelSize: ImagePixelSize?,
        byteCount: Int?,
        emptyMessage: String
    ) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Circle()
                    .fill(dotColor.opacity(0.85))
                    .frame(width: 7, height: 7)
                Text(label)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let pixelSize {
                    Text(pixelSize.formatted)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                if let byteCount {
                    Text(Self.formatByteCount(byteCount))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: ImageDiffLayout.sideBySideBarHeight)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))

            Divider().opacity(0.6)

            let paneWidth = max(120, (cardWidth - 1) / 2 - ImageDiffLayout.horizontalPadding * 2)
            let fitted = ImageDiffLayout.fittedSize(
                pixelSize: pixelSize,
                maxWidth: paneWidth,
                maxHeight: ImageDiffLayout.maxSideBySideImageHeight
            )
            let areaHeight = ImageDiffLayout.imageAreaHeight(for: imageDiff, mode: .sideBySide, cardWidth: cardWidth)

            ZStack {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: fitted.width, height: fitted.height)
                        .background(CheckerboardView())
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .stroke(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 1)
                        )
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "photo")
                            .font(.system(size: 20, weight: .light))
                            .foregroundStyle(.tertiary)
                        Text(emptyMessage)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: areaHeight + ImageDiffLayout.verticalPadding)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: - Mode 2: Pixel Diff

    private var pixelDiffView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Circle()
                    .fill(Color.purple.opacity(0.85))
                    .frame(width: 7, height: 7)
                Text("Pixel Diff")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)

                if let result = pixelDiffResult {
                    if result.changedPixelCount == 0 {
                        Text("Identical pixels")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                    } else {
                        let formattedCount = NumberFormatter.localizedString(
                            from: NSNumber(value: result.changedPixelCount),
                            number: .decimal
                        )
                        let pctText = result.changedPercentage < 0.05 && result.changedPixelCount > 0
                            ? "<0.1%"
                            : String(format: "%.1f%%", result.changedPercentage)
                        Text("\(formattedCount) changed px (\(pctText))")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.purple)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.purple.opacity(0.12), in: Capsule())
                    }
                } else if isComputingPixelDiff {
                    ProgressView()
                        .controlSize(.mini)
                }

                Spacer()

                Text(dimensionTransitionText)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .frame(height: ImageDiffLayout.singlePaneBarHeight)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))

            Divider().opacity(0.6)

            let paneWidth = max(200, cardWidth - ImageDiffLayout.horizontalPadding * 2)
            let areaHeight = ImageDiffLayout.imageAreaHeight(for: imageDiff, mode: .pixelDiff, cardWidth: cardWidth)

            ZStack {
                if let diffImage = pixelDiffImage, let result = pixelDiffResult {
                    let fitted = ImageDiffLayout.fittedSize(
                        pixelSize: ImagePixelSize(width: result.width, height: result.height),
                        maxWidth: paneWidth,
                        maxHeight: ImageDiffLayout.maxSinglePaneImageHeight
                    )
                    ZStack {
                        CheckerboardView()
                        Image(nsImage: diffImage)
                            .resizable()
                            .interpolation(.none)
                        if result.changedPixelCount == 0 {
                            Text("Images are pixel-identical")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(.regularMaterial, in: Capsule())
                        }
                    }
                    .frame(width: fitted.width, height: fitted.height)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .stroke(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 1)
                    )
                } else if pixelDiffFailed {
                    Text("Unable to compute pixel diff for this image.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView("Computing pixel diff…")
                        .controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: areaHeight + ImageDiffLayout.verticalPadding)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: - Mode 3: Compare (Quick Toggle Old / New)

    private var compareView: some View {
        let activeImage = compareShowsNew ? newImage : oldImage
        let activePixelSize = compareShowsNew ? imageDiff.newPixelSize : imageDiff.oldPixelSize
        let activeBytes = compareShowsNew ? imageDiff.newData?.count : imageDiff.oldData?.count
        let accentColor: Color = compareShowsNew ? .green : .red

        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                HStack(spacing: 2) {
                    compareToggleButton(title: "Before", dotColor: .red, isSelected: !compareShowsNew) {
                        onToggleCompareSide(false)
                    }
                    compareToggleButton(title: "After", dotColor: .green, isSelected: compareShowsNew) {
                        onToggleCompareSide(true)
                    }
                }
                .padding(2)
                .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                if let activePixelSize {
                    Text(activePixelSize.formatted)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                if let activeBytes {
                    Text(Self.formatByteCount(activeBytes))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }

                Spacer()

                Text("Click image to toggle")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .frame(height: ImageDiffLayout.singlePaneBarHeight)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))

            Divider().opacity(0.6)

            let paneWidth = max(200, cardWidth - ImageDiffLayout.horizontalPadding * 2)
            let areaHeight = ImageDiffLayout.imageAreaHeight(for: imageDiff, mode: .compare, cardWidth: cardWidth)
            let canvasPixelSize = imageDiff.maxPixelSize ?? activePixelSize ?? ImagePixelSize(width: 240, height: 140)
            let canvasFitted = ImageDiffLayout.fittedSize(
                pixelSize: canvasPixelSize,
                maxWidth: paneWidth,
                maxHeight: ImageDiffLayout.maxSinglePaneImageHeight
            )
            let scale = canvasFitted.width / CGFloat(max(1, canvasPixelSize.width))

            ZStack {
                ZStack(alignment: .topLeading) {
                    CheckerboardView()

                    if let activeImage, let activePixelSize {
                        Image(nsImage: activeImage)
                            .resizable()
                            .interpolation(.high)
                            .frame(
                                width: max(1, CGFloat(activePixelSize.width) * scale),
                                height: max(1, CGFloat(activePixelSize.height) * scale)
                            )
                    } else {
                        VStack(spacing: 6) {
                            Image(systemName: "photo")
                                .font(.system(size: 20, weight: .light))
                                .foregroundStyle(.tertiary)
                            Text(compareShowsNew ? "Image deleted" : "No previous image (file added)")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(width: canvasFitted.width, height: canvasFitted.height)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .stroke(accentColor.opacity(0.65), lineWidth: 1.5)
                )
                .overlay(alignment: .topTrailing) {
                    Text(compareShowsNew ? "AFTER" : "BEFORE")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(accentColor.opacity(0.85), in: Capsule())
                        .padding(6)
                        .allowsHitTesting(false)
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    onToggleCompareSide(!compareShowsNew)
                }
                .help("Click to switch between Before and After")
            }
            .frame(maxWidth: .infinity)
            .frame(height: areaHeight + ImageDiffLayout.verticalPadding)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func compareToggleButton(
        title: String,
        dotColor: Color,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Circle()
                    .fill(dotColor.opacity(isSelected ? 0.95 : 0.45))
                    .frame(width: 6, height: 6)
                Text(title)
                    .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
            .background(
                isSelected ? Color(nsColor: .controlBackgroundColor) : Color.clear,
                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
            )
            .shadow(color: isSelected ? Color.black.opacity(0.08) : .clear, radius: 1, y: 0.5)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Helpers

    private var dimensionTransitionText: String {
        switch (imageDiff.oldPixelSize, imageDiff.newPixelSize) {
        case let (old?, new?):
            if old == new { return old.formatted }
            return "\(old.formatted) → \(new.formatted)"
        case let (old?, nil):
            return "\(old.formatted) (deleted)"
        case let (nil, new?):
            return "\(new.formatted) (added)"
        case (nil, nil):
            return ""
        }
    }

    private final class AtomicCancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }

    @MainActor
    private func loadPixelDiffIfNeeded() async {
        let key = pixelDiffCacheKey
        if let cached = ImageDiffRenderCache.shared.cachedPixelDiff(cacheKey: key) {
            pixelDiffImage = cached.image
            pixelDiffResult = cached.result
            isComputingPixelDiff = false
            pixelDiffFailed = false
            return
        }

        pixelDiffImage = nil
        pixelDiffResult = nil
        pixelDiffFailed = false
        isComputingPixelDiff = true

        let oldData = imageDiff.oldData
        let newData = imageDiff.newData
        let cancelFlag = AtomicCancelFlag()
        let computed: PixelDiffResult? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                ImageDiffRenderCache.pixelDiffQueue.async {
                    if cancelFlag.isCancelled {
                        continuation.resume(returning: nil)
                        return
                    }
                    let result = ImageDiffEngine.computePixelDiff(oldData: oldData, newData: newData)
                    continuation.resume(returning: result)
                }
            }
        } onCancel: {
            cancelFlag.cancel()
        }

        guard !Task.isCancelled else { return }
        isComputingPixelDiff = false
        if let computed {
            let nsImage = ImageDiffRenderCache.shared.storePixelDiff(cacheKey: key, result: computed)
            pixelDiffImage = nsImage
            pixelDiffResult = computed
        } else {
            pixelDiffFailed = true
        }
    }

    private static func formatByteCount(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
