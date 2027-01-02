import Foundation
import UIKit
import XCTest
@testable import KhuaMobile

final class ThumbnailCacheTests: XCTestCase {
    @MainActor
    func testCacheRejectsStoreAfterInvalidateAndRemoveAll() throws {
        let dir = try MediaTestFixtures.makeTempDirectory(prefix: "khua-cache-race-tests")
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("sample.png")
        try MediaTestFixtures.writePNG(to: url)
        let fingerprint = try XCTUnwrap(ImageFileFingerprint.current(for: url))
        let image = try XCTUnwrap(UIImage(data: MediaTestFixtures.pngData()))

        let cache = ThumbnailCache()
        let generation = cache.generation(for: url)
        XCTAssertTrue(cache.store(image, for: url, fingerprint: fingerprint, generation: generation))
        XCTAssertNotNil(cache.image(for: url, fingerprint: fingerprint))

        // Simulates deleting/invalidating while a decode that started earlier is still in flight.
        cache.invalidate(url)
        XCTAssertNil(cache.image(for: url, fingerprint: fingerprint))
        XCTAssertFalse(cache.store(image, for: url, fingerprint: fingerprint, generation: generation))
        XCTAssertNil(cache.image(for: url, fingerprint: fingerprint))

        // Clearing the whole cache (memory warning / background) also rejects older in-flight stores.
        let generationAfterInvalidate = cache.generation(for: url)
        cache.removeAll()
        XCTAssertFalse(cache.store(
            image,
            for: url,
            fingerprint: fingerprint,
            generation: generationAfterInvalidate
        ))
        XCTAssertNil(cache.image(for: url, fingerprint: fingerprint))
    }

    @MainActor
    func testThumbnailCacheInvalidatesWhenFileIsReplaced() async throws {
        let dir = try MediaTestFixtures.makeTempDirectory(prefix: "khua-cache-replace-tests")
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("photo.png")
        try MediaTestFixtures.writePNG(to: url, size: CGSize(width: 64, height: 64), color: .systemRed)
        let firstFingerprint = try XCTUnwrap(ImageFileFingerprint.current(for: url))

        let loadedFirst = await LocalImageLoader.thumbnail(for: url)
        let firstThumbnail = try XCTUnwrap(loadedFirst)
        XCTAssertEqual(max(firstThumbnail.size.width, firstThumbnail.size.height), 64, accuracy: 1)
        XCTAssertNotNil(LocalImageLoader.cachedThumbnail(for: url))

        try MediaTestFixtures.writePNG(to: url, size: CGSize(width: 120, height: 120), color: .systemBlue)
        let secondFingerprint = try XCTUnwrap(ImageFileFingerprint.current(for: url))
        XCTAssertNotEqual(firstFingerprint, secondFingerprint)
        XCTAssertNil(LocalImageLoader.cachedThumbnail(for: url))

        let loadedSecond = await LocalImageLoader.thumbnail(for: url)
        let secondThumbnail = try XCTUnwrap(loadedSecond)
        XCTAssertEqual(max(secondThumbnail.size.width, secondThumbnail.size.height), 120, accuracy: 1)
        XCTAssertNotNil(LocalImageLoader.cachedThumbnail(for: url))
    }

    @MainActor
    func testMissingFileInvalidatesCachedThumbnail() async throws {
        let dir = try MediaTestFixtures.makeTempDirectory(prefix: "khua-cache-missing-tests")
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("ephemeral.png")
        try MediaTestFixtures.writePNG(to: url)
        let loaded = await LocalImageLoader.thumbnail(for: url)
        XCTAssertNotNil(loaded)
        XCTAssertNotNil(LocalImageLoader.cachedThumbnail(for: url))

        try FileManager.default.removeItem(at: url)
        XCTAssertNil(LocalImageLoader.cachedThumbnail(for: url))
        let missingThumbnail = await LocalImageLoader.thumbnail(for: url)
        XCTAssertNil(missingThumbnail)
        XCTAssertNil(LocalImageLoader.cachedThumbnail(for: url))
    }

    @MainActor
    func testCancelledTaskDoesNotReturnCachedThumbnail() async throws {
        let dir = try MediaTestFixtures.makeTempDirectory(prefix: "khua-cache-cancel-tests")
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("cached.png")
        try MediaTestFixtures.writePNG(to: url)
        let loaded = await LocalImageLoader.thumbnail(for: url)
        XCTAssertNotNil(loaded)
        XCTAssertNotNil(LocalImageLoader.cachedThumbnail(for: url))

        let cancelled = Task {
            withUnsafeCurrentTask { task in
                task?.cancel()
            }
            let thumb = await LocalImageLoader.thumbnail(for: url)
            let full = await LocalImageLoader.fullImage(for: url)
            return (thumb, full)
        }
        let (thumb, full) = await cancelled.value
        XCTAssertNil(thumb)
        XCTAssertNil(full)
        XCTAssertNotNil(LocalImageLoader.cachedThumbnail(for: url))
    }

    @MainActor
    func testClearCacheEvictsAllThumbnailsAndAllowsReload() async throws {
        let dir = try MediaTestFixtures.makeTempDirectory(prefix: "khua-cache-clear-tests")
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("clear.png")
        try MediaTestFixtures.writePNG(to: url)
        let loaded = await LocalImageLoader.thumbnail(for: url)
        XCTAssertNotNil(loaded)
        XCTAssertNotNil(LocalImageLoader.cachedThumbnail(for: url))

        LocalImageLoader.clearCache()
        XCTAssertNil(LocalImageLoader.cachedThumbnail(for: url))

        let loadedReloaded = await LocalImageLoader.thumbnail(for: url)
        let reloaded = try XCTUnwrap(loadedReloaded)
        XCTAssertGreaterThan(reloaded.size.width, 0)
        XCTAssertNotNil(LocalImageLoader.cachedThumbnail(for: url))
    }

    func testFingerprintRejectsMissingDirectoriesAndSymlinks() throws {
        let dir = try MediaTestFixtures.makeTempDirectory(prefix: "khua-fingerprint-tests")
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertNil(ImageFileFingerprint.current(for: dir.appendingPathComponent("missing.png")))
        XCTAssertNil(ImageFileFingerprint.current(for: dir))

        let target = dir.appendingPathComponent("target.png")
        try Data([0x01, 0x02, 0x03]).write(to: target)
        let link = dir.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertNil(ImageFileFingerprint.current(for: link))
        XCTAssertNotNil(ImageFileFingerprint.current(for: target))
    }
}
