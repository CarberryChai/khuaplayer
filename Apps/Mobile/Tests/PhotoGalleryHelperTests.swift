import Foundation
import XCTest
@testable import KhuaMobile

final class PhotoGalleryHelperTests: XCTestCase {
    private func makeItem(_ name: String, kind: LocalMediaKind = .image) -> LocalMediaItem {
        let url = URL(fileURLWithPath: "/tmp/khua-gallery-tests/\(name)")
        return LocalMediaItem(
            id: url,
            url: url,
            name: name,
            size: 128,
            allocatedSize: 4096,
            modifiedDate: nil,
            kind: kind
        )
    }

    @MainActor
    private func makeStore() throws -> (LocalLibraryStore, URL) {
        let root = try MediaTestFixtures.makeTempDirectory(prefix: "khua-gallery-import-tests")
        let vault = root.appendingPathComponent("Vault", isDirectory: true)
        let staging = root.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        return (LocalLibraryStore(vaultURL: vault, stagingURL: staging), root)
    }

    func testResolvedIndexKeepsLastKnownIndexWhenScrollPositionIsNil() {
        let items = (0..<4).map { makeItem("photo-\($0).png") }

        XCTAssertEqual(
            PhotoGalleryMath.resolvedIndex(currentItemID: items[2].id, items: items, lastKnownIndex: 0),
            2
        )
        // A nil scroll position must not jump back to initialIndex; it keeps the last valid page.
        XCTAssertEqual(
            PhotoGalleryMath.resolvedIndex(currentItemID: nil, items: items, lastKnownIndex: 2),
            2
        )
        XCTAssertEqual(
            PhotoGalleryMath.resolvedIndex(
                currentItemID: URL(fileURLWithPath: "/tmp/missing.png"),
                items: items,
                lastKnownIndex: 3
            ),
            3
        )
        XCTAssertEqual(
            PhotoGalleryMath.resolvedIndex(currentItemID: nil, items: items, lastKnownIndex: 99),
            3
        )
        XCTAssertEqual(
            PhotoGalleryMath.resolvedIndex(currentItemID: nil, items: items, lastKnownIndex: -5),
            0
        )
        XCTAssertEqual(PhotoGalleryMath.resolvedIndex(currentItemID: nil, items: [], lastKnownIndex: 2), 0)
        XCTAssertEqual(PhotoGalleryMath.clampedIndex(5, count: 3), 2)
        XCTAssertEqual(PhotoGalleryMath.clampedIndex(-1, count: 3), 0)
        XCTAssertEqual(PhotoGalleryMath.clampedIndex(0, count: 0), 0)
    }

    func testDismissGestureShouldBeginUsesTranslationAndVelocity() {
        XCTAssertTrue(PhotoDismissGesturePolicy.shouldBegin(
            translation: CGPoint(x: 0, y: 20),
            velocity: CGPoint(x: 0, y: 0)
        ))
        XCTAssertFalse(PhotoDismissGesturePolicy.shouldBegin(
            translation: CGPoint(x: 30, y: 10),
            velocity: CGPoint(x: 0, y: 0)
        ))
        XCTAssertFalse(PhotoDismissGesturePolicy.shouldBegin(
            translation: CGPoint(x: 0, y: -20),
            velocity: CGPoint(x: 0, y: 0)
        ))
        XCTAssertTrue(PhotoDismissGesturePolicy.shouldBegin(
            translation: .zero,
            velocity: CGPoint(x: 0, y: 120)
        ))
        XCTAssertFalse(PhotoDismissGesturePolicy.shouldBegin(
            translation: .zero,
            velocity: CGPoint(x: 120, y: 20)
        ))
        XCTAssertFalse(PhotoDismissGesturePolicy.shouldBegin(
            translation: CGPoint(x: 10, y: 10),
            velocity: .zero
        ))
    }

    func testDismissDecisionThresholds() {
        let height: CGFloat = 800
        XCTAssertTrue(PhotoDismissGesturePolicy.shouldDismiss(
            translationY: 130,
            velocityY: 0,
            fullHeight: height
        ))
        XCTAssertTrue(PhotoDismissGesturePolicy.shouldDismiss(
            translationY: 100,
            velocityY: 200,
            fullHeight: height
        ))
        XCTAssertFalse(PhotoDismissGesturePolicy.shouldDismiss(
            translationY: 100,
            velocityY: 0,
            fullHeight: height
        ))
        XCTAssertFalse(PhotoDismissGesturePolicy.shouldDismiss(
            translationY: 50,
            velocityY: -200,
            fullHeight: height
        ))
        XCTAssertFalse(PhotoDismissGesturePolicy.shouldDismiss(
            translationY: 200,
            velocityY: -500,
            fullHeight: height
        ))
        // Small screens still use the minimum 110pt threshold.
        XCTAssertFalse(PhotoDismissGesturePolicy.shouldDismiss(
            translationY: 100,
            velocityY: 0,
            fullHeight: 300
        ))
        XCTAssertTrue(PhotoDismissGesturePolicy.shouldDismiss(
            translationY: 120,
            velocityY: 0,
            fullHeight: 300
        ))
    }

    func testDoubleTapTargetScaleClampsExtremeAspectRatios() {
        // Panorama: minScale is tiny while fillScale is huge; double tap must stay within 4x minScale.
        let panorama = PhotoZoomMath.doubleTapTargetScale(
            minScale: 0.1,
            fillScale: 5.0,
            maximumZoomScale: 5.0
        )
        XCTAssertEqual(panorama, 0.4, accuracy: 0.0001)

        let normal = PhotoZoomMath.doubleTapTargetScale(
            minScale: 0.5,
            fillScale: 1.0,
            maximumZoomScale: 2.0
        )
        XCTAssertEqual(normal, 1.25, accuracy: 0.0001)

        let capped = PhotoZoomMath.doubleTapTargetScale(
            minScale: 0.5,
            fillScale: 5.0,
            maximumZoomScale: 1.5
        )
        XCTAssertEqual(capped, 1.5, accuracy: 0.0001)

        let minimum = PhotoZoomMath.doubleTapTargetScale(
            minScale: 0.8,
            fillScale: 0.1,
            maximumZoomScale: 0.5
        )
        XCTAssertLessThanOrEqual(minimum, 0.8)
        XCTAssertGreaterThanOrEqual(minimum, 0.5)
    }

    func testPageLoadPolicyOnlyLoadsFullImageForActivePage() {
        XCTAssertTrue(PhotoPageLoadPolicy.loadsFullImage(isActive: true))
        XCTAssertFalse(PhotoPageLoadPolicy.loadsFullImage(isActive: false))
        XCTAssertTrue(PhotoPageLoadPolicy.preloadsThumbnail(isNearActive: true))
        XCTAssertFalse(PhotoPageLoadPolicy.preloadsThumbnail(isNearActive: false))
    }

    @MainActor
    func testPhotoTransferStagingPreservesSanitizedPreferredFilename() throws {
        let root = try MediaTestFixtures.makeTempDirectory(prefix: "khua-staging-tests")
        defer { try? FileManager.default.removeItem(at: root) }

        let original = root.appendingPathComponent("IMG_0001.PNG")
        try MediaTestFixtures.writePNG(to: original)
        let staged = try PhotoTransferStaging.stage(original, fallbackExtension: "jpg")
        defer { try? FileManager.default.removeItem(at: staged.tempURL) }
        XCTAssertEqual(staged.preferredFilename, "IMG_0001.PNG")
        XCTAssertEqual(staged.tempURL.pathExtension, "PNG")
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.tempURL.path))

        let hidden = root.appendingPathComponent(".hidden.PNG")
        try MediaTestFixtures.writePNG(to: hidden)
        let hiddenStaged = try PhotoTransferStaging.stage(hidden, fallbackExtension: "jpg")
        defer { try? FileManager.default.removeItem(at: hiddenStaged.tempURL) }
        XCTAssertEqual(hiddenStaged.preferredFilename, "hidden.PNG")

        let noExtension = root.appendingPathComponent("noextension")
        try MediaTestFixtures.writePNG(to: noExtension)
        let fallbackStaged = try PhotoTransferStaging.stage(noExtension, fallbackExtension: "jpg")
        defer { try? FileManager.default.removeItem(at: fallbackStaged.tempURL) }
        XCTAssertEqual(fallbackStaged.preferredFilename, "noextension.jpg")
        XCTAssertEqual(fallbackStaged.tempURL.pathExtension, "jpg")
    }

    @MainActor
    func testStagedPhotoTransferKeepsOriginalFilenameInVault() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let source = root.appendingPathComponent("Vacation Photo.png")
        try MediaTestFixtures.writePNG(to: source)
        let staged = try PhotoTransferStaging.stage(source, fallbackExtension: "jpg")
        defer { try? FileManager.default.removeItem(at: staged.tempURL) }

        let imported = try store.ingestMove(
            from: staged.tempURL,
            preferredFilename: staged.preferredFilename,
            expectedKind: .image
        )
        XCTAssertEqual(imported.name, "Vacation Photo.png")
        XCTAssertEqual(store.imageItems.map(\.name), ["Vacation Photo.png"])
    }

    @MainActor
    func testFileImportBatchProcessesAllFilesAndReportsPartialFailures() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let first = root.appendingPathComponent("first.png")
        let invalid = root.appendingPathComponent("notes.txt")
        let second = root.appendingPathComponent("second.png")
        try MediaTestFixtures.writePNG(to: first)
        try Data("hello".utf8).write(to: invalid)
        try MediaTestFixtures.writePNG(to: second)

        let outcome = FileImportBatch.importURLs([first, invalid, second], expectedKind: .image, into: store)
        XCTAssertEqual(outcome.importedNames, ["first.png", "second.png"])
        XCTAssertEqual(outcome.failures.map(\.filename), ["notes.txt"])
        let summary = try XCTUnwrap(outcome.summaryMessage)
        XCTAssertTrue(summary.contains("已导入 2 项"))
        XCTAssertTrue(summary.contains("1 项失败"))
        XCTAssertTrue(summary.contains("notes.txt"))
        XCTAssertEqual(store.imageItems.map(\.name), ["first.png", "second.png"])

        let allFailed = FileImportBatch.importURLs([invalid], expectedKind: .image, into: store)
        XCTAssertTrue(allFailed.importedNames.isEmpty)
        XCTAssertEqual(allFailed.failures.count, 1)
        XCTAssertTrue(try XCTUnwrap(allFailed.summaryMessage).hasPrefix("导入失败"))

        let third = root.appendingPathComponent("third.png")
        try MediaTestFixtures.writePNG(to: third)
        let allSucceeded = FileImportBatch.importURLs([third], expectedKind: .image, into: store)
        XCTAssertEqual(allSucceeded.importedNames, ["third.png"])
        XCTAssertTrue(allSucceeded.failures.isEmpty)
        XCTAssertNil(allSucceeded.summaryMessage)
    }

    @MainActor
    func testIncomingFileHandlerRoutesImagesAndVideosWithoutPlayingImages() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let imageURL = root.appendingPathComponent("incoming.png")
        try MediaTestFixtures.writePNG(to: imageURL)
        let imageOutcome = IncomingFileHandler.importFile(at: imageURL, into: store)
        guard case .importedImage(let importedImage) = imageOutcome else {
            return XCTFail("Expected image import outcome, got \(imageOutcome)")
        }
        XCTAssertEqual(importedImage.kind, .image)
        XCTAssertEqual(store.imageItems.map(\.name), ["incoming.png"])
        XCTAssertTrue(store.videoItems.isEmpty)

        let videoURL = root.appendingPathComponent("incoming.mp4")
        try MediaTestFixtures.writeMinimalVideo(to: videoURL)
        let videoOutcome = IncomingFileHandler.importFile(at: videoURL, into: store)
        guard case .playVideo(let importedVideo) = videoOutcome else {
            return XCTFail("Expected video playback outcome, got \(videoOutcome)")
        }
        XCTAssertEqual(importedVideo.kind, .video)
        XCTAssertEqual(store.videoItems.map(\.name), ["incoming.mp4"])

        let invalidURL = root.appendingPathComponent("incoming.txt")
        try Data("hello".utf8).write(to: invalidURL)
        let failedOutcome = IncomingFileHandler.importFile(at: invalidURL, into: store)
        guard case .failed(let message) = failedOutcome else {
            return XCTFail("Expected failure outcome, got \(failedOutcome)")
        }
        XCTAssertFalse(message.isEmpty)
        XCTAssertEqual(store.items.count, 2)
    }
}
