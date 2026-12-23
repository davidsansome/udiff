import Foundation
#if canImport(ImageIO)
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
#endif
import XCTest
@testable import UDiffCore

final class ImageDiffTests: XCTestCase {
    // MARK: - Helpers

    private enum TestImageError: Error {
        case cgImageCreationFailed
        case destinationCreationFailed
    }

    #if canImport(ImageIO)
    private func makePNG(
        width: Int,
        height: Int,
        orientation: UInt32? = nil,
        pixel: (_ x: Int, _ y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8)
    ) throws -> Data {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let (r, g, b, a) = pixel(x, y)
                let idx = (y * width + x) * 4
                // Premultiply RGB by alpha
                let alpha = Int(a)
                bytes[idx] = UInt8((Int(r) * alpha + 127) / 255)
                bytes[idx + 1] = UInt8((Int(g) * alpha + 127) / 255)
                bytes[idx + 2] = UInt8((Int(b) * alpha + 127) / 255)
                bytes[idx + 3] = a
            }
        }
        let cgImage: CGImage = try bytes.withUnsafeMutableBytes { rawBuf in
            guard let ctx = CGContext(
                data: rawBuf.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo.rawValue
            ), let img = ctx.makeImage() else {
                throw TestImageError.cgImageCreationFailed
            }
            return img
        }

        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutableData,
            UTType.tiff.identifier as CFString, // TIFF natively preserves EXIF orientation tag cleanly
            1,
            nil
        ), orientation != nil else {
            let pngData = NSMutableData()
            guard let pngDest = CGImageDestinationCreateWithData(
                pngData,
                UTType.png.identifier as CFString,
                1,
                nil
            ) else {
                throw TestImageError.destinationCreationFailed
            }
            CGImageDestinationAddImage(pngDest, cgImage, nil)
            XCTAssertTrue(CGImageDestinationFinalize(pngDest))
            return pngData as Data
        }
        let props: [CFString: Any] = [kCGImagePropertyOrientation: orientation!]
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return mutableData as Data
    }

    private func readRGBA(from image: CGImage) -> [UInt8] {
        let w = image.width
        let h = image.height
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        bytes.withUnsafeMutableBytes { rawBuf in
            if let ctx = CGContext(
                data: rawBuf.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo.rawValue
            ) {
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }
        return bytes
    }

    private func diffRGBA(_ result: PixelDiffResult) -> [UInt8] { readRGBA(from: result.image) }

    private func decode(_ data: Data) -> (width: Int, height: Int, rgba: [UInt8])? {
        ImageDiffEngine.decodeCGImage(from: data).map { ($0.width, $0.height, readRGBA(from: $0)) }
    }
    #else
    /// Writes an uncompressed RGBA TIFF. The name is shared with the Apple helper; decoding goes by
    /// content rather than extension, so the container doesn't matter to these tests.
    private func makePNG(
        width: Int,
        height: Int,
        orientation: UInt32? = nil,
        pixel: (_ x: Int, _ y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8)
    ) throws -> Data {
        func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)] }
        func le32(_ v: Int) -> [UInt8] { le16(v & 0xFFFF) + le16(v >> 16) }
        let byteCount = width * height * 4
        let entryCount = 12
        let bitsOffset = 8 + 2 + entryCount * 12 + 4
        let pixelOffset = bitsOffset + 8
        func short(_ tag: Int, _ v: Int) -> [UInt8] { le16(tag) + le16(3) + le32(1) + le16(v) + [0, 0] }
        func long(_ tag: Int, _ v: Int) -> [UInt8] { le16(tag) + le16(4) + le32(1) + le32(v) }

        var out: [UInt8] = [0x49, 0x49, 42, 0] + le32(8) + le16(entryCount)
        out += long(256, width) + long(257, height)
        out += le16(258) + le16(3) + le32(4) + le32(bitsOffset) // BitsPerSample: 8,8,8,8
        out += short(259, 1) + short(262, 2) // uncompressed RGB
        out += long(273, pixelOffset)
        out += short(274, Int(orientation ?? 1)) + short(277, 4)
        out += long(278, height) + long(279, byteCount)
        out += short(284, 1) + short(338, 2) // interleaved, straight alpha
        out += le32(0)
        for _ in 0..<4 { out += le16(8) }
        for y in 0..<height {
            for x in 0..<width {
                let (r, g, b, a) = pixel(x, y)
                out += [r, g, b, a]
            }
        }
        return Data(out)
    }

    private func diffRGBA(_ result: PixelDiffResult) -> [UInt8] { result.pixels }

    private func decode(_ data: Data) -> (width: Int, height: Int, rgba: [UInt8])? {
        ImageDiffEngine.decodeImage(from: data).map { ($0.width, $0.height, $0.pixels) }
    }
    #endif

    // MARK: - Path Detection & Metadata

    func testImagePathDetectionAndFormatDisplayNames() {
        XCTAssertTrue(ImageDiffEngine.isImagePath("assets/logo.png"))
        XCTAssertTrue(ImageDiffEngine.isImagePath("PHOTO.JPEG"))
        XCTAssertTrue(ImageDiffEngine.isImagePath("banner.webp"))
        XCTAssertTrue(ImageDiffEngine.isImagePath("shot.heic"))
        XCTAssertFalse(ImageDiffEngine.isImagePath("Sources/App.swift"))
        XCTAssertFalse(ImageDiffEngine.isImagePath("archive.bin"))
        XCTAssertFalse(ImageDiffEngine.isImagePath("README.md"))

        XCTAssertEqual(ImageDiffEngine.formatDisplayName(for: "icon.png"), "PNG")
        XCTAssertEqual(ImageDiffEngine.formatDisplayName(for: "photo.jpg"), "JPEG")
        XCTAssertEqual(ImageDiffEngine.formatDisplayName(for: "hero.webp"), "WebP")
        XCTAssertEqual(ImageDiffEngine.formatDisplayName(for: "scan.tif"), "TIFF")
    }

    func testPixelSizeReading() throws {
        let png = try makePNG(width: 12, height: 7) { _, _ in (255, 0, 0, 255) }
        let size = try XCTUnwrap(ImageDiffEngine.pixelSize(of: png))
        XCTAssertEqual(size, ImagePixelSize(width: 12, height: 7))
        XCTAssertEqual(size.formatted, "12 × 7")

        XCTAssertNil(ImageDiffEngine.pixelSize(of: Data("not an image".utf8)))
        XCTAssertNil(ImageDiffEngine.pixelSize(of: Data()))
    }

    // MARK: - Pixel Diff Engine

    func testPixelDiffIdenticalImagesProducesAllTransparent() throws {
        let img = try makePNG(width: 8, height: 8) { x, y in
            (UInt8(x * 30), UInt8(y * 30), 120, 255)
        }
        let result = try XCTUnwrap(ImageDiffEngine.computePixelDiff(oldData: img, newData: img))
        XCTAssertEqual(result.width, 8)
        XCTAssertEqual(result.height, 8)
        XCTAssertEqual(result.changedPixelCount, 0)
        XCTAssertEqual(result.totalPixelCount, 64)
        XCTAssertEqual(result.changedPercentage, 0, accuracy: 0.0001)

        let rgba = diffRGBA(result)
        XCTAssertTrue(rgba.allSatisfy { $0 == 0 }, "Identical images must yield all-transparent diff pixels")
    }

    func testPixelDiffShowsOnlyDifferingPixels() throws {
        let oldPNG = try makePNG(width: 4, height: 4) { _, _ in (20, 40, 60, 255) }
        let newPNG = try makePNG(width: 4, height: 4) { x, y in
            if x == 1 && y == 2 {
                return (240, 10, 200, 255)
            }
            if x == 3 && y == 0 {
                return (0, 0, 0, 0) // erased pixel
            }
            return (20, 40, 60, 255)
        }

        let result = try XCTUnwrap(ImageDiffEngine.computePixelDiff(oldData: oldPNG, newData: newPNG))
        XCTAssertEqual(result.width, 4)
        XCTAssertEqual(result.height, 4)
        XCTAssertEqual(result.changedPixelCount, 2)
        XCTAssertEqual(result.totalPixelCount, 16)

        let rgba = diffRGBA(result)
        // Unchanged pixel (0,0) -> transparent
        XCTAssertEqual(rgba[0], 0)
        XCTAssertEqual(rgba[1], 0)
        XCTAssertEqual(rgba[2], 0)
        XCTAssertEqual(rgba[3], 0)

        // Changed opaque pixel (1,2) -> new pixel color (240, 10, 200, 255)
        let changedIdx = (2 * 4 + 1) * 4
        XCTAssertEqual(rgba[changedIdx], 240)
        XCTAssertEqual(rgba[changedIdx + 1], 10)
        XCTAssertEqual(rgba[changedIdx + 2], 200)
        XCTAssertEqual(rgba[changedIdx + 3], 255)

        // Erased pixel (3,0) -> non-transparent red-tinted marker
        let erasedIdx = (0 * 4 + 3) * 4
        XCTAssertEqual(rgba[erasedIdx + 3], 255)
        XCTAssertGreaterThan(rgba[erasedIdx], rgba[erasedIdx + 1])
        XCTAssertGreaterThan(rgba[erasedIdx], rgba[erasedIdx + 2])
    }

    func testPixelDiffHandlesDifferentDimensionsTopLeftAligned() throws {
        let oldPNG = try makePNG(width: 4, height: 4) { _, _ in (100, 100, 100, 255) }
        let newPNG = try makePNG(width: 6, height: 5) { x, y in
            if x < 4 && y < 4 {
                return (100, 100, 100, 255) // identical in top-left 4x4
            }
            return (0, 200, 80, 255) // newly added border region
        }

        let result = try XCTUnwrap(ImageDiffEngine.computePixelDiff(oldData: oldPNG, newData: newPNG))
        XCTAssertEqual(result.width, 6)
        XCTAssertEqual(result.height, 5)
        XCTAssertEqual(result.totalPixelCount, 30)
        XCTAssertEqual(result.changedPixelCount, 30 - 16)

        let rgba = diffRGBA(result)
        // Top-left (0,0) is unchanged -> transparent
        XCTAssertEqual(rgba[3], 0)
        // Added pixel at (5,0) -> green
        let rightIdx = 5 * 4
        XCTAssertEqual(rgba[rightIdx + 1], 200)
        XCTAssertEqual(rgba[rightIdx + 3], 255)
        // Added pixel at (0,4) (bottom row) -> green
        let bottomIdx = (4 * 6 + 0) * 4
        XCTAssertEqual(rgba[bottomIdx + 1], 200)
        XCTAssertEqual(rgba[bottomIdx + 3], 255)
    }

    func testPixelDiffSingleSideAddedAndDeleted() throws {
        let png = try makePNG(width: 3, height: 3) { _, _ in (50, 150, 250, 255) }

        let addedResult = try XCTUnwrap(ImageDiffEngine.computePixelDiff(oldData: nil, newData: png))
        XCTAssertEqual(addedResult.changedPixelCount, 9)

        let deletedResult = try XCTUnwrap(ImageDiffEngine.computePixelDiff(oldData: png, newData: nil))
        XCTAssertEqual(deletedResult.changedPixelCount, 9)
    }

    // MARK: - GitLoader Integration (Commits, Working Tree, Untracked, Fallbacks)

    func testGitLoaderLoadsImagesAcrossCommitAndWorkingTree() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("udiff-img-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let repoPath = tmpDir.path
        _ = try DiffLoader.runGit(["init"], cwd: repoPath)
        _ = try DiffLoader.runGit(["config", "user.email", "test@example.com"], cwd: repoPath)
        _ = try DiffLoader.runGit(["config", "user.name", "Test User"], cwd: repoPath)

        let v1PNG = try makePNG(width: 10, height: 8) { _, _ in (200, 40, 40, 255) }
        let v2PNG = try makePNG(width: 10, height: 8) { x, _ in
            x < 5 ? (200, 40, 40, 255) : (40, 200, 40, 255)
        }
        let v3PNG = try makePNG(width: 12, height: 10) { _, _ in (40, 80, 220, 255) }
        let addedPNG = try makePNG(width: 6, height: 6) { _, _ in (250, 200, 0, 255) }

        // Commit 1: logo.png + old.png
        try v1PNG.write(to: tmpDir.appendingPathComponent("logo.png"))
        try v1PNG.write(to: tmpDir.appendingPathComponent("old.png"))
        _ = try DiffLoader.runGit(["add", "."], cwd: repoPath)
        _ = try DiffLoader.runGit(["commit", "-m", "Add initial images"], cwd: repoPath)

        // Commit 2: modify logo.png, add new.png, delete old.png, add corrupt.png (LFS-like text)
        try v2PNG.write(to: tmpDir.appendingPathComponent("logo.png"))
        try addedPNG.write(to: tmpDir.appendingPathComponent("new.png"))
        try fm.removeItem(at: tmpDir.appendingPathComponent("old.png"))
        try Data("version https://git-lfs.github.com/spec/v1\n".utf8).write(to: tmpDir.appendingPathComponent("lfs.png"))
        _ = try DiffLoader.runGit(["add", "-A"], cwd: repoPath)
        _ = try DiffLoader.runGit(["commit", "-m", "Update images"], cwd: repoPath)

        let commitDoc = try DiffLoader.loadLocalGit(repoPath: repoPath, revSpec: "HEAD", customTitle: nil)

        let logoFile = try XCTUnwrap(commitDoc.files.first(where: { $0.newPath == "logo.png" }))
        XCTAssertTrue(logoFile.isImage)
        XCTAssertEqual(logoFile.status, .modified)
        XCTAssertEqual(logoFile.typeBadgeLabel, "PNG")
        let logoDiff = try XCTUnwrap(logoFile.imageDiff)
        XCTAssertEqual(logoDiff.oldPixelSize, ImagePixelSize(width: 10, height: 8))
        XCTAssertEqual(logoDiff.newPixelSize, ImagePixelSize(width: 10, height: 8))
        XCTAssertNotNil(logoDiff.oldData)
        XCTAssertNotNil(logoDiff.newData)
        XCTAssertNotNil(logoDiff.oldDigest)
        XCTAssertNotNil(logoDiff.newDigest)
        XCTAssertNotEqual(logoDiff.oldDigest, logoDiff.newDigest)
        let logoPixelDiff = try XCTUnwrap(ImageDiffEngine.computePixelDiff(oldData: logoDiff.oldData, newData: logoDiff.newData))
        XCTAssertEqual(logoPixelDiff.changedPixelCount, 40) // right half of 10x8

        let newFile = try XCTUnwrap(commitDoc.files.first(where: { $0.newPath == "new.png" }))
        XCTAssertTrue(newFile.isImage)
        XCTAssertEqual(newFile.status, .added)
        XCTAssertNil(newFile.imageDiff?.oldData)
        XCTAssertEqual(newFile.imageDiff?.newPixelSize, ImagePixelSize(width: 6, height: 6))

        let deletedFile = try XCTUnwrap(commitDoc.files.first(where: { $0.oldPath == "old.png" }))
        XCTAssertTrue(deletedFile.isImage)
        XCTAssertEqual(deletedFile.status, .deleted)
        XCTAssertEqual(deletedFile.imageDiff?.oldPixelSize, ImagePixelSize(width: 10, height: 8))
        XCTAssertNil(deletedFile.imageDiff?.newData)

        let lfsFile = try XCTUnwrap(commitDoc.files.first(where: { $0.newPath == "lfs.png" }))
        XCTAssertFalse(lfsFile.isImage, "Non-image text file with .png extension should fall back cleanly")
        XCTAssertNil(lfsFile.imageDiff)

        // Working tree: modify logo.png + add untracked.png + add non-image data.bin
        try v3PNG.write(to: tmpDir.appendingPathComponent("logo.png"))
        try addedPNG.write(to: tmpDir.appendingPathComponent("untracked.png"))
        try Data([0x00, 0x01, 0x02, 0x03]).write(to: tmpDir.appendingPathComponent("data.bin"))

        let wtDoc = try DiffLoader.loadLocalGit(repoPath: repoPath, revSpec: nil, customTitle: nil)
        XCTAssertEqual(wtDoc.title, "Working Tree")

        let wtLogo = try XCTUnwrap(wtDoc.files.first(where: { $0.newPath == "logo.png" }))
        XCTAssertTrue(wtLogo.isImage)
        XCTAssertEqual(wtLogo.imageDiff?.oldPixelSize, ImagePixelSize(width: 10, height: 8))
        XCTAssertEqual(wtLogo.imageDiff?.newPixelSize, ImagePixelSize(width: 12, height: 10))

        let wtUntracked = try XCTUnwrap(wtDoc.files.first(where: { $0.newPath == "untracked.png" }))
        XCTAssertTrue(wtUntracked.isImage)
        XCTAssertNil(wtUntracked.imageDiff?.oldData)
        XCTAssertEqual(wtUntracked.imageDiff?.newPixelSize, ImagePixelSize(width: 6, height: 6))

        let wtBin = try XCTUnwrap(wtDoc.files.first(where: { $0.newPath == "data.bin" }))
        XCTAssertFalse(wtBin.isImage)
        XCTAssertEqual(wtBin.status, .binary)
    }

    func testDecodeNormalizesAllExifOrientations() throws {
        // Construct a 3x2 raw image with distinct corner colors:
        // Raw top-left (0,0) = Red, top-right (2,0) = Green,
        // bottom-left (0,1) = Blue, bottom-right (2,1) = Yellow
        func makeRaw(orientation: UInt32) throws -> Data {
            try makePNG(width: 3, height: 2, orientation: orientation) { x, y in
                if x == 0 && y == 0 { return (255, 0, 0, 255) }     // raw TL = Red
                if x == 2 && y == 0 { return (0, 255, 0, 255) }     // raw TR = Green
                if x == 0 && y == 1 { return (0, 0, 255, 255) }     // raw BL = Blue
                if x == 2 && y == 1 { return (255, 255, 0, 255) }   // raw BR = Yellow
                return (100, 100, 100, 255)
            }
        }

        // Expected upright (width, height, top-left RGB, bottom-right RGB) for each EXIF 1..8
        let cases: [(UInt32, Int, Int, (UInt8, UInt8, UInt8), (UInt8, UInt8, UInt8))] = [
            (1, 3, 2, (255, 0, 0), (255, 255, 0)),     // Normal: TL=R, BR=Y
            (2, 3, 2, (0, 255, 0), (0, 0, 255)),       // Flip H: TL=G, BR=B
            (3, 3, 2, (255, 255, 0), (255, 0, 0)),     // Rot 180: TL=Y, BR=R
            (4, 3, 2, (0, 0, 255), (0, 255, 0)),       // Flip V: TL=B, BR=G
            (5, 2, 3, (255, 0, 0), (255, 255, 0)),     // Transpose: TL=R, BR=Y
            (6, 2, 3, (0, 0, 255), (0, 255, 0)),       // Rot 90 CW: TL=B, BR=G
            (7, 2, 3, (255, 255, 0), (255, 0, 0)),     // Transverse: TL=Y, BR=R
            (8, 2, 3, (0, 255, 0), (0, 0, 255))        // Rot 90 CCW: TL=G, BR=B
        ]

        for (orientation, expectedW, expectedH, expectedTL, expectedBR) in cases {
            let data = try makeRaw(orientation: orientation)
            let size = try XCTUnwrap(ImageDiffEngine.pixelSize(of: data))
            XCTAssertEqual(size, ImagePixelSize(width: expectedW, height: expectedH), "orientation \(orientation)")

            let decoded = try XCTUnwrap(decode(data))
            XCTAssertEqual(decoded.width, expectedW, "orientation \(orientation) width")
            XCTAssertEqual(decoded.height, expectedH, "orientation \(orientation) height")

            let rgba = decoded.rgba
            // Top-left pixel (0, 0) in bitmap buffer
            XCTAssertEqual(rgba[0], expectedTL.0, "orientation \(orientation) TL.r")
            XCTAssertEqual(rgba[1], expectedTL.1, "orientation \(orientation) TL.g")
            XCTAssertEqual(rgba[2], expectedTL.2, "orientation \(orientation) TL.b")
            // Bottom-right pixel (expectedW - 1, expectedH - 1)
            let brIdx = ((expectedH - 1) * expectedW + (expectedW - 1)) * 4
            XCTAssertEqual(rgba[brIdx], expectedBR.0, "orientation \(orientation) BR.r")
            XCTAssertEqual(rgba[brIdx + 1], expectedBR.1, "orientation \(orientation) BR.g")
            XCTAssertEqual(rgba[brIdx + 2], expectedBR.2, "orientation \(orientation) BR.b")
        }
    }
}
