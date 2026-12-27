import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import KhuaMobile

final class LocalImageLoaderTests: XCTestCase {
    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("khua-image-loader-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @MainActor
    private func writePNG(to url: URL, size: CGSize) throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let image = renderer.image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor.systemOrange.setFill()
            context.fill(CGRect(
                x: size.width * 0.25,
                y: size.height * 0.25,
                width: size.width * 0.5,
                height: size.height * 0.5
            ))
        }
        let data = try XCTUnwrap(image.pngData())
        try data.write(to: url)
    }

    @MainActor
    func testThumbnailAndFullImageDownsampleCacheAndMissingURL() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let pngURL = dir.appendingPathComponent("sample.PNG")
        try writePNG(to: pngURL, size: CGSize(width: 1000, height: 500))

        XCTAssertNil(LocalImageLoader.cachedThumbnail(for: pngURL))

        let loadedThumbnail = await LocalImageLoader.thumbnail(for: pngURL)
        let thumbnail = try XCTUnwrap(loadedThumbnail)
        let thumbnailMaxDimension = max(
            thumbnail.size.width * thumbnail.scale,
            thumbnail.size.height * thumbnail.scale
        )
        XCTAssertLessThanOrEqual(thumbnailMaxDimension, LocalImageLoader.thumbnailMaxPixelSize)
        XCTAssertEqual(thumbnailMaxDimension, LocalImageLoader.thumbnailMaxPixelSize, accuracy: 1)

        let cached = try XCTUnwrap(LocalImageLoader.cachedThumbnail(for: pngURL))
        XCTAssertEqual(cached.size, thumbnail.size)
        XCTAssertEqual(cached.scale, thumbnail.scale)

        let loadedFullImage = await LocalImageLoader.fullImage(for: pngURL)
        let fullImage = try XCTUnwrap(loadedFullImage)
        let fullMaxDimension = max(
            fullImage.size.width * fullImage.scale,
            fullImage.size.height * fullImage.scale
        )
        XCTAssertLessThanOrEqual(fullMaxDimension, LocalImageLoader.fullImageMaxPixelSize)
        XCTAssertEqual(fullMaxDimension, 1000, accuracy: 1)

        let smallURL = dir.appendingPathComponent("small.png")
        try writePNG(to: smallURL, size: CGSize(width: 120, height: 80))
        let loadedSmallThumbnail = await LocalImageLoader.thumbnail(for: smallURL)
        let smallThumbnail = try XCTUnwrap(loadedSmallThumbnail)
        let smallMaxDimension = max(
            smallThumbnail.size.width * smallThumbnail.scale,
            smallThumbnail.size.height * smallThumbnail.scale
        )
        XCTAssertEqual(smallMaxDimension, 120, accuracy: 1)

        let missingURL = dir.appendingPathComponent("missing.jpg")
        let missingThumbnail = await LocalImageLoader.thumbnail(for: missingURL)
        XCTAssertNil(missingThumbnail)
        XCTAssertNil(LocalImageLoader.cachedThumbnail(for: missingURL))
        let missingFullImage = await LocalImageLoader.fullImage(for: missingURL)
        XCTAssertNil(missingFullImage)
    }

    @MainActor
    func testFullImageDownsamplesOversizedImageAndAppliesEXIFOrientation() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let largeURL = dir.appendingPathComponent("oversized.png")
        try writePNG(to: largeURL, size: CGSize(width: 4600, height: 2300))
        let loadedLarge = await LocalImageLoader.fullImage(for: largeURL)
        let largeImage = try XCTUnwrap(loadedLarge)
        let largeMaxDimension = max(
            largeImage.size.width * largeImage.scale,
            largeImage.size.height * largeImage.scale
        )
        XCTAssertLessThanOrEqual(largeMaxDimension, LocalImageLoader.fullImageMaxPixelSize)
        XCTAssertEqual(largeMaxDimension, LocalImageLoader.fullImageMaxPixelSize, accuracy: 1)

        let orientedURL = dir.appendingPathComponent("oriented.jpg")
        try writeJPEGWithOrientation(to: orientedURL, size: CGSize(width: 1000, height: 500), orientation: 6)

        let loadedThumb = await LocalImageLoader.thumbnail(for: orientedURL)
        let thumb = try XCTUnwrap(loadedThumb)
        XCTAssertGreaterThan(thumb.size.height * thumb.scale, thumb.size.width * thumb.scale)

        let loadedFull = await LocalImageLoader.fullImage(for: orientedURL)
        let full = try XCTUnwrap(loadedFull)
        XCTAssertGreaterThan(full.size.height * full.scale, full.size.width * full.scale)
    }

    @MainActor
    func testCorruptedFileEvictionAndPreCancelledTask() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let badURL = dir.appendingPathComponent("corrupt.jpg")
        try Data("not an image".utf8).write(to: badURL)
        let badThumb = await LocalImageLoader.thumbnail(for: badURL)
        XCTAssertNil(badThumb)
        XCTAssertNil(LocalImageLoader.cachedThumbnail(for: badURL))
        let badFull = await LocalImageLoader.fullImage(for: badURL)
        XCTAssertNil(badFull)

        let validURL = dir.appendingPathComponent("evict.png")
        try writePNG(to: validURL, size: CGSize(width: 300, height: 200))
        let loaded = await LocalImageLoader.thumbnail(for: validURL)
        XCTAssertNotNil(loaded)
        XCTAssertNotNil(LocalImageLoader.cachedThumbnail(for: validURL))
        LocalImageLoader.removeCachedThumbnail(for: validURL)
        XCTAssertNil(LocalImageLoader.cachedThumbnail(for: validURL))

        let cancelledTask = Task {
            withUnsafeCurrentTask { task in
                task?.cancel()
            }
            let thumb = await LocalImageLoader.thumbnail(for: validURL)
            let full = await LocalImageLoader.fullImage(for: validURL)
            return (thumb, full)
        }
        let (cancelledThumb, cancelledFull) = await cancelledTask.value
        XCTAssertNil(cancelledThumb)
        XCTAssertNil(cancelledFull)
        XCTAssertNil(LocalImageLoader.cachedThumbnail(for: validURL))
    }

    @MainActor
    private func writeJPEGWithOrientation(to url: URL, size: CGSize, orientation: Int) throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let image = renderer.image { context in
            UIColor.systemGreen.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        let cgImage = try XCTUnwrap(image.cgImage)
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithURL(
                url as CFURL,
                UTType.jpeg.identifier as CFString,
                1,
                nil
            )
        )
        let props: [CFString: Any] = [kCGImagePropertyOrientation: orientation]
        CGImageDestinationAddImage(destination, cgImage, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }
}
