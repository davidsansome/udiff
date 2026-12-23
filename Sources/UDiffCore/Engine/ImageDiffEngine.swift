import Foundation
#if canImport(ImageIO)
import CoreGraphics
import ImageIO
#elseif os(Windows)
import CWinImage
#endif

public struct ImagePixelSize: Hashable, Codable, Sendable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public var formatted: String {
        "\(width) × \(height)"
    }
}

public struct ImageDiffData: Sendable {
    public let oldData: Data?
    public let newData: Data?
    public let oldPixelSize: ImagePixelSize?
    public let newPixelSize: ImagePixelSize?
    public let oldDigest: String?
    public let newDigest: String?

    public init(
        oldData: Data?,
        newData: Data?,
        oldPixelSize: ImagePixelSize? = nil,
        newPixelSize: ImagePixelSize? = nil
    ) {
        self.oldData = oldData
        self.newData = newData
        self.oldPixelSize = oldPixelSize ?? oldData.flatMap(ImageDiffEngine.pixelSize(of:))
        self.newPixelSize = newPixelSize ?? newData.flatMap(ImageDiffEngine.pixelSize(of:))
        self.oldDigest = oldData.map(ImageDiffEngine.sha256Hex(of:))
        self.newDigest = newData.map(ImageDiffEngine.sha256Hex(of:))
    }

    public var totalByteCount: Int {
        (oldData?.count ?? 0) + (newData?.count ?? 0)
    }

    public var hasBothImages: Bool {
        oldData != nil && newData != nil
    }

    public var maxPixelSize: ImagePixelSize? {
        switch (oldPixelSize, newPixelSize) {
        case let (old?, new?):
            return ImagePixelSize(
                width: max(old.width, new.width),
                height: max(old.height, new.height)
            )
        case let (old?, nil):
            return old
        case let (nil, new?):
            return new
        case (nil, nil):
            return nil
        }
    }
}

public struct PixelDiffResult: @unchecked Sendable {
    #if canImport(ImageIO)
    public let image: CGImage
    #else
    /// Top-down premultiplied RGBA, `width * height * 4` bytes.
    public let pixels: [UInt8]
    #endif
    public let width: Int
    public let height: Int
    public let changedPixelCount: Int
    public let totalPixelCount: Int

    public var changedPercentage: Double {
        guard totalPixelCount > 0 else { return 0 }
        return (Double(changedPixelCount) / Double(totalPixelCount)) * 100.0
    }
}

public enum ImageDiffEngine {
    /// Maximum raw blob size (bytes) we load for a single image diff.
    public static let maxImageBytes: Int = 25 * 1024 * 1024

    /// Aggregate raw image bytes budget across a single loaded diff document.
    public static let maxTotalDocumentImageBytes: Int = 128 * 1024 * 1024

    /// Maximum pixel count (width * height) for pixel-by-pixel diffing (24 MP).
    public static let maxPixelDiffPixels: Int = 24_000_000

    public static func sha256Hex(of data: Data) -> String {
        UDiffPlatform.sha256(data).map { String(format: "%02x", $0) }.joined()
    }

    public static let supportedExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp",
        "tiff", "tif", "bmp", "heic", "heif",
        "icns", "ico", "avif", "jp2"
    ]

    public static func isImagePath(_ path: String) -> Bool {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return supportedExtensions.contains(ext)
    }

    public static func formatDisplayName(for path: String) -> String {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        switch ext {
        case "jpg", "jpeg": return "JPEG"
        case "tif", "tiff": return "TIFF"
        case "webp": return "WebP"
        case "png": return "PNG"
        case "gif": return "GIF"
        case "bmp": return "BMP"
        case "heic": return "HEIC"
        case "heif": return "HEIF"
        case "icns": return "ICNS"
        case "ico": return "ICO"
        case "avif": return "AVIF"
        case "jp2": return "JP2"
        default: return "Image"
        }
    }

    #if canImport(ImageIO)
    /// Reads image dimensions from metadata without decoding full pixel buffers.
    public static func pixelSize(of data: Data) -> ImagePixelSize? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let rawWidth = props[kCGImagePropertyPixelWidth] as? Int,
              let rawHeight = props[kCGImagePropertyPixelHeight] as? Int,
              rawWidth > 0, rawHeight > 0 else {
            return nil
        }

        // EXIF orientations 5...8 involve a 90° or 270° rotation, swapping width and height.
        let orientation = (props[kCGImagePropertyOrientation] as? UInt32) ?? 1
        if orientation >= 5 && orientation <= 8 {
            return ImagePixelSize(width: rawHeight, height: rawWidth)
        }
        return ImagePixelSize(width: rawWidth, height: rawHeight)
    }

    #endif

    /// Checks that an image's declared pixel dimensions are within `maxPixelDiffPixels` without decoding pixels.
    public static func isWithinPixelLimit(_ size: ImagePixelSize) -> Bool {
        guard size.width > 0, size.height > 0 else { return false }
        let (pixels, overflow) = size.width.multipliedReportingOverflow(by: size.height)
        return !overflow && pixels <= maxPixelDiffPixels
    }

    #if canImport(ImageIO)
    /// Decodes an image from raw bytes and normalizes EXIF orientation so the returned `CGImage` is upright.
    /// Rejects images whose declared pixel count exceeds `maxPixelDiffPixels` before allocating pixel buffers.
    public static func decodeCGImage(from data: Data) -> CGImage? {
        guard !data.isEmpty,
              let size = pixelSize(of: data),
              isWithinPixelLimit(size),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }

        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = (props?[kCGImagePropertyOrientation] as? UInt32) ?? 1
        guard orientation != 1 else { return image }

        return normalizeOrientation(image, exifOrientation: orientation) ?? image
    }

    /// Computes a pixel-diff image containing ONLY pixels that differ between `oldData` and `newData`.
    /// Unchanged pixels are fully transparent (`0, 0, 0, 0`).
    /// Changed pixels render the new pixel (or a red-tinted old pixel if a pixel was erased to transparent).
    public static func computePixelDiff(oldData: Data?, newData: Data?) -> PixelDiffResult? {
        let oldSize = oldData.flatMap(pixelSize(of:))
        let newSize = newData.flatMap(pixelSize(of:))
        if let oldSize, !isWithinPixelLimit(oldSize) { return nil }
        if let newSize, !isWithinPixelLimit(newSize) { return nil }
        let maxW = max(oldSize?.width ?? 0, newSize?.width ?? 0)
        let maxH = max(oldSize?.height ?? 0, newSize?.height ?? 0)
        guard isWithinPixelLimit(ImagePixelSize(width: maxW, height: maxH)) else { return nil }

        let oldImage = oldData.flatMap(decodeCGImage(from:))
        let newImage = newData.flatMap(decodeCGImage(from:))
        return computePixelDiff(oldImage: oldImage, newImage: newImage)
    }

    public static func computePixelDiff(oldImage: CGImage?, newImage: CGImage?) -> PixelDiffResult? {
        guard oldImage != nil || newImage != nil else { return nil }

        let oldW = oldImage?.width ?? 0
        let oldH = oldImage?.height ?? 0
        let newW = newImage?.width ?? 0
        let newH = newImage?.height ?? 0

        let width = max(oldW, newW)
        let height = max(oldH, newH)
        guard width > 0, height > 0 else { return nil }

        let (pixelCount, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, pixelCount <= maxPixelDiffPixels else { return nil }

        let byteCount = pixelCount * 4
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)

        var oldPixels = [UInt8](repeating: 0, count: byteCount)
        var newPixels = [UInt8](repeating: 0, count: byteCount)

        if let oldImage {
            renderTopLeftAligned(
                image: oldImage,
                into: &oldPixels,
                canvasWidth: width,
                canvasHeight: height,
                colorSpace: colorSpace,
                bitmapInfo: bitmapInfo
            )
        }
        if let newImage {
            renderTopLeftAligned(
                image: newImage,
                into: &newPixels,
                canvasWidth: width,
                canvasHeight: height,
                colorSpace: colorSpace,
                bitmapInfo: bitmapInfo
            )
        }

        var (diffPixels, changedCount) = diffRGBA(old: oldPixels, new: newPixels, pixelCount: pixelCount)

        let diffImage: CGImage? = diffPixels.withUnsafeMutableBytes { rawBuf in
            guard let ctx = CGContext(
                data: rawBuf.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo.rawValue
            ) else {
                return nil
            }
            return ctx.makeImage()
        }

        guard let diffImage else { return nil }
        return PixelDiffResult(
            image: diffImage,
            width: width,
            height: height,
            changedPixelCount: changedCount,
            totalPixelCount: pixelCount
        )
    }

    private static func renderTopLeftAligned(
        image: CGImage,
        into buffer: inout [UInt8],
        canvasWidth: Int,
        canvasHeight: Int,
        colorSpace: CGColorSpace,
        bitmapInfo: CGBitmapInfo
    ) {
        buffer.withUnsafeMutableBytes { rawBuf in
            guard let ctx = CGContext(
                data: rawBuf.baseAddress,
                width: canvasWidth,
                height: canvasHeight,
                bitsPerComponent: 8,
                bytesPerRow: canvasWidth * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo.rawValue
            ) else {
                return
            }
            ctx.interpolationQuality = .none
            // CGContext origin is bottom-left; draw at y = canvasHeight - image.height for top-left alignment.
            let drawRect = CGRect(
                x: 0,
                y: CGFloat(canvasHeight - image.height),
                width: CGFloat(image.width),
                height: CGFloat(image.height)
            )
            ctx.draw(image, in: drawRect)
        }
    }

    private static func normalizeOrientation(_ image: CGImage, exifOrientation: UInt32) -> CGImage? {
        let w = CGFloat(image.width)
        let h = CGFloat(image.height)
        let swapAxes = exifOrientation >= 5 && exifOrientation <= 8
        let outW = Int(swapAxes ? h : w)
        let outH = Int(swapAxes ? w : h)
        guard outW > 0, outH > 0 else { return nil }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: outW * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            return nil
        }

        let transform: CGAffineTransform
        switch exifOrientation {
        case 2: // Flip horizontal: (x, y) -> (w - x, y)
            transform = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: w, ty: 0)
        case 3: // Rotate 180: (x, y) -> (w - x, h - y)
            transform = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h)
        case 4: // Flip vertical: (x, y) -> (x, h - y)
            transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: h)
        case 5: // Transpose (flip across main diagonal): (x, y) -> (h - y, w - x)
            transform = CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: h, ty: w)
        case 6: // Rotate 90 CW: (x, y) -> (y, w - x)
            transform = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w)
        case 7: // Transverse (flip across anti-diagonal): (x, y) -> (y, x)
            transform = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        case 8: // Rotate 90 CCW: (x, y) -> (h - y, x)
            transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0)
        default:
            transform = .identity
        }

        ctx.concatenate(transform)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }
    #elseif os(Windows)
    /// A decoded image as top-down premultiplied RGBA.
    public struct DecodedImage: Sendable {
        public let width: Int
        public let height: Int
        public let pixels: [UInt8]
    }

    /// Reads upright image dimensions from metadata without decoding full pixel buffers.
    public static func pixelSize(of data: Data) -> ImagePixelSize? {
        var width: UInt32 = 0
        var height: UInt32 = 0
        let ok = data.withUnsafeBytes {
            udiff_wic_size($0.bindMemory(to: UInt8.self).baseAddress, $0.count, &width, &height)
        }
        guard ok != 0 else { return nil }
        return ImagePixelSize(width: Int(width), height: Int(height))
    }

    /// Decodes an upright image, rejecting anything larger than `maxPixelDiffPixels` before allocating.
    public static func decodeImage(from data: Data) -> DecodedImage? {
        guard let size = pixelSize(of: data), isWithinPixelLimit(size) else { return nil }
        var pixels = [UInt8](repeating: 0, count: size.width * size.height * 4)
        let ok = data.withUnsafeBytes {
            udiff_wic_decode($0.bindMemory(to: UInt8.self).baseAddress, $0.count, &pixels, pixels.count)
        }
        return ok != 0 ? DecodedImage(width: size.width, height: size.height, pixels: pixels) : nil
    }

    /// Computes a pixel-diff image containing ONLY pixels that differ between `oldData` and `newData`.
    public static func computePixelDiff(oldData: Data?, newData: Data?) -> PixelDiffResult? {
        let old = oldData.flatMap(decodeImage(from:))
        let new = newData.flatMap(decodeImage(from:))
        // An image that exists but can't be decoded must not be reported as fully added or removed.
        if (oldData != nil && old == nil) || (newData != nil && new == nil) { return nil }
        let width = max(old?.width ?? 0, new?.width ?? 0)
        let height = max(old?.height ?? 0, new?.height ?? 0)
        guard isWithinPixelLimit(ImagePixelSize(width: width, height: height)) else { return nil }

        let (pixels, changed) = diffRGBA(
            old: padded(old, width: width, height: height),
            new: padded(new, width: width, height: height),
            pixelCount: width * height
        )
        return PixelDiffResult(
            pixels: pixels,
            width: width,
            height: height,
            changedPixelCount: changed,
            totalPixelCount: width * height
        )
    }

    /// Places an image at the top-left of a transparent canvas.
    private static func padded(_ image: DecodedImage?, width: Int, height: Int) -> [UInt8] {
        guard let image else { return [UInt8](repeating: 0, count: width * height * 4) }
        if image.width == width && image.height == height { return image.pixels }
        var out = [UInt8](repeating: 0, count: width * height * 4)
        let rowBytes = image.width * 4
        for y in 0..<image.height {
            let src = y * rowBytes
            let dst = y * width * 4
            out.replaceSubrange(dst..<(dst + rowBytes), with: image.pixels[src..<(src + rowBytes)])
        }
        return out
    }
    #endif

    /// Diffs two premultiplied RGBA canvases of the same size.
    private static func diffRGBA(
        old oldPixels: [UInt8],
        new newPixels: [UInt8],
        pixelCount: Int
    ) -> (pixels: [UInt8], changedCount: Int) {
        var diffPixels = [UInt8](repeating: 0, count: pixelCount * 4)
        var changedCount = 0

        oldPixels.withUnsafeBytes { oldRaw in
            newPixels.withUnsafeBytes { newRaw in
                diffPixels.withUnsafeMutableBytes { diffRaw in
                    let oldU32 = oldRaw.bindMemory(to: UInt32.self)
                    let newU32 = newRaw.bindMemory(to: UInt32.self)
                    let diffU32 = diffRaw.bindMemory(to: UInt32.self)
                    let oldU8 = oldRaw.bindMemory(to: UInt8.self)
                    let newU8 = newRaw.bindMemory(to: UInt8.self)
                    let diffU8 = diffRaw.bindMemory(to: UInt8.self)

                    for i in 0..<pixelCount {
                        if oldU32[i] == newU32[i] {
                            continue
                        }
                        let base = i * 4
                        let a1 = oldU8[base + 3]
                        let a2 = newU8[base + 3]
                        // Both fully transparent => visually identical
                        if a1 == 0 && a2 == 0 {
                            continue
                        }

                        changedCount += 1
                        if a2 > 0 {
                            diffU32[i] = newU32[i]
                        } else {
                            // Pixel was erased/removed (present in old, transparent in new):
                            // tint red while preserving premultiplied alpha invariant (rgb <= a).
                            let r1 = Int(oldU8[base])
                            let g1 = Int(oldU8[base + 1])
                            let b1 = Int(oldU8[base + 2])
                            let alpha = Int(a1)
                            diffU8[base] = UInt8(min(alpha, r1 / 3 + (alpha * 2) / 3))
                            diffU8[base + 1] = UInt8(g1 / 3)
                            diffU8[base + 2] = UInt8(b1 / 3)
                            diffU8[base + 3] = a1
                        }
                    }
                }
            }
        }
        return (diffPixels, changedCount)
    }
}
