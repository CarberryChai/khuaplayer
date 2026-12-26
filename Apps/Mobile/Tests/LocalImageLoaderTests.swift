import UIKit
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
}
