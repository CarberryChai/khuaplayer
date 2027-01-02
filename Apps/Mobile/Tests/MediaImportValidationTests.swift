import Foundation
import XCTest
@testable import KhuaMobile

final class MediaImportValidationTests: XCTestCase {
    @MainActor
    private func makeStore() throws -> (LocalLibraryStore, URL) {
        let root = try MediaTestFixtures.makeTempDirectory(prefix: "khua-validation-tests")
        let vault = root.appendingPathComponent("Vault", isDirectory: true)
        let staging = root.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        return (LocalLibraryStore(vaultURL: vault, stagingURL: staging), root)
    }

    @MainActor
    func testImportAcceptsValidMediaAndExpectedKinds() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let imageURL = root.appendingPathComponent("photo.png")
        try MediaTestFixtures.writePNG(to: imageURL)
        let importedImage = try store.importCopy(from: imageURL, expectedKind: .image)
        XCTAssertEqual(importedImage.kind, .image)
        XCTAssertEqual(importedImage.name, "photo.png")
        XCTAssertEqual(store.imageItems.map(\.name), ["photo.png"])
        XCTAssertEqual(store.storageFootprint.imageCount, 1)

        let videoURL = root.appendingPathComponent("clip.mp4")
        try MediaTestFixtures.writeMinimalVideo(to: videoURL)
        let importedVideo = try store.importCopy(from: videoURL, expectedKind: .video)
        XCTAssertEqual(importedVideo.kind, .video)
        XCTAssertEqual(importedVideo.name, "clip.mp4")
        XCTAssertEqual(store.videoItems.map(\.name), ["clip.mp4"])
        XCTAssertEqual(store.storageFootprint.videoCount, 1)

        let stagedURL = root.appendingPathComponent("khua-import-\(UUID().uuidString).png")
        try MediaTestFixtures.writePNG(to: stagedURL)
        let moved = try store.ingestMove(
            from: stagedURL,
            preferredFilename: "IMG_0001.PNG",
            expectedKind: .image
        )
        XCTAssertEqual(moved.name, "IMG_0001.PNG")
        XCTAssertEqual(moved.kind, .image)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedURL.path))
        XCTAssertEqual(store.imageItems.map(\.name), ["IMG_0001.PNG", "photo.png"])
    }

    @MainActor
    func testImportRejectsPreferredFilenameExtensionMismatch() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let sourceURL = root.appendingPathComponent("temp.png")
        try MediaTestFixtures.writePNG(to: sourceURL)

        XCTAssertThrowsError(
            try store.ingestMove(
                from: sourceURL,
                preferredFilename: "renamed.jpg",
                expectedKind: .image
            )
        ) { error in
            XCTAssertEqual(
                error as? LocalLibraryError,
                .filenameMismatch(preferredExtension: "jpg", sourceExtension: "png")
            )
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceURL.path))
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.vaultURL.path).isEmpty)

        XCTAssertThrowsError(
            try store.importCopy(from: sourceURL, preferredFilename: "renamed.mp4")
        ) { error in
            XCTAssertEqual(
                error as? LocalLibraryError,
                .filenameMismatch(preferredExtension: "mp4", sourceExtension: "png")
            )
        }
        XCTAssertTrue(store.items.isEmpty)
    }

    @MainActor
    func testImportRejectsContentThatDoesNotMatchDeclaredKind() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let fakeImage = root.appendingPathComponent("fake.jpg")
        try Data("not an image".utf8).write(to: fakeImage)
        XCTAssertThrowsError(try store.importCopy(from: fakeImage, expectedKind: .image)) { error in
            XCTAssertEqual(error as? LocalLibraryError, .invalidMediaContent(.image))
        }

        let videoNamedImage = root.appendingPathComponent("video.jpg")
        try MediaTestFixtures.writeMinimalVideo(to: videoNamedImage)
        XCTAssertThrowsError(try store.ingestMove(from: videoNamedImage, expectedKind: .image)) { error in
            XCTAssertEqual(error as? LocalLibraryError, .invalidMediaContent(.image))
        }

        let imageNamedVideo = root.appendingPathComponent("photo.mp4")
        try MediaTestFixtures.writePNG(to: imageNamedVideo)
        XCTAssertThrowsError(try store.importCopy(from: imageNamedVideo, expectedKind: .video)) { error in
            XCTAssertEqual(error as? LocalLibraryError, .invalidMediaContent(.video))
        }

        let wrongContainer = root.appendingPathComponent("movie.mp4")
        var mkvHeader = Data([0x1A, 0x45, 0xDF, 0xA3])
        mkvHeader.append(Data(repeating: 0x00, count: 64))
        try mkvHeader.write(to: wrongContainer)
        XCTAssertThrowsError(try store.importCopy(from: wrongContainer, expectedKind: .video)) { error in
            XCTAssertEqual(error as? LocalLibraryError, .invalidMediaContent(.video))
        }

        let emptyImage = root.appendingPathComponent("empty.png")
        try Data().write(to: emptyImage)
        XCTAssertThrowsError(try store.importCopy(from: emptyImage, expectedKind: .image)) { error in
            XCTAssertEqual(error as? LocalLibraryError, .invalidMediaContent(.image))
        }

        XCTAssertTrue(store.items.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.vaultURL.path).isEmpty)
    }

    @MainActor
    func testImportRejectsHiddenFilenames() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let hiddenSource = root.appendingPathComponent(".secret.png")
        try MediaTestFixtures.writePNG(to: hiddenSource)
        XCTAssertThrowsError(try store.ingestMove(from: hiddenSource, expectedKind: .image)) { error in
            XCTAssertEqual(error as? LocalLibraryError, .invalidFilename(".secret.png"))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: hiddenSource.path))

        let visibleSource = root.appendingPathComponent("visible.png")
        try MediaTestFixtures.writePNG(to: visibleSource)
        for preferred in [".hidden.png", "..jpg", ".", "..", "folder/.hidden.png"] {
            XCTAssertThrowsError(
                try store.importCopy(
                    from: visibleSource,
                    preferredFilename: preferred,
                    expectedKind: .image
                )
            ) { error in
                XCTAssertEqual(
                    error as? LocalLibraryError,
                    .invalidFilename((preferred as NSString).lastPathComponent)
                )
            }
        }
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.vaultURL.path).isEmpty)
    }

    @MainActor
    func testImportRejectsDirectoriesAndSymlinks() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let directoryURL = root.appendingPathComponent("folder.mp4")
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        XCTAssertThrowsError(try store.ingestMove(from: directoryURL)) { error in
            XCTAssertEqual(error as? LocalLibraryError, .notRegularFile)
        }
        XCTAssertThrowsError(try store.importCopy(from: directoryURL)) { error in
            XCTAssertEqual(error as? LocalLibraryError, .notRegularFile)
        }

        let targetURL = root.appendingPathComponent("target.png")
        try MediaTestFixtures.writePNG(to: targetURL)
        let linkURL = root.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: targetURL)
        XCTAssertThrowsError(try store.ingestMove(from: linkURL, expectedKind: .image)) { error in
            XCTAssertEqual(error as? LocalLibraryError, .notRegularFile)
        }
        XCTAssertThrowsError(try store.importCopy(from: linkURL, expectedKind: .image)) { error in
            XCTAssertEqual(error as? LocalLibraryError, .notRegularFile)
        }

        XCTAssertTrue(store.items.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: targetURL.path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.vaultURL.path).isEmpty)
    }

    @MainActor
    func testDeleteRejectsPathsOutsideVault() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let outsideURL = root.appendingPathComponent("outside.png")
        try MediaTestFixtures.writePNG(to: outsideURL)
        let externalItem = LocalMediaItem(
            id: outsideURL,
            url: outsideURL,
            name: outsideURL.lastPathComponent,
            size: 64,
            allocatedSize: 64,
            modifiedDate: nil,
            kind: .image
        )
        XCTAssertFalse(store.delete(externalItem))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideURL.path))
        XCTAssertNotNil(store.lastError)

        let insideURL = root.appendingPathComponent("inside.png")
        try MediaTestFixtures.writePNG(to: insideURL)
        let insideItem = try store.importCopy(from: insideURL, expectedKind: .image)
        XCTAssertTrue(store.delete(insideItem))
        XCTAssertFalse(FileManager.default.fileExists(atPath: insideItem.url.path))
        XCTAssertTrue(store.imageItems.isEmpty)
        XCTAssertNil(store.lastError)
    }

    @MainActor
    func testImageKindSupportsJFIFUppercaseAndDynamicTypes() throws {
        XCTAssertEqual(LocalMediaKind(pathExtension: "JFIF"), .image)
        XCTAssertEqual(LocalMediaKind(pathExtension: "pjpeg"), .image)
        XCTAssertEqual(LocalMediaKind(pathExtension: "PJP"), .image)
        XCTAssertEqual(LocalMediaKind(pathExtension: "JPG"), .image)
        XCTAssertEqual(LocalMediaKind(pathExtension: "HEIC"), .image)
        XCTAssertEqual(LocalMediaKind(pathExtension: "CR2"), .image)
        XCTAssertEqual(LocalMediaKind(pathExtension: "MP4"), .video)
        XCTAssertNil(LocalMediaKind(pathExtension: "xyz"))
        XCTAssertNil(LocalMediaKind(pathExtension: ""))

        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let jfifURL = root.appendingPathComponent("camera.JFIF")
        try MediaTestFixtures.jpegData().write(to: jfifURL)
        let imported = try store.importCopy(from: jfifURL, expectedKind: .image)
        XCTAssertEqual(imported.kind, .image)
        XCTAssertEqual(imported.name, "camera.JFIF")
        XCTAssertEqual(store.imageItems.map(\.name), ["camera.JFIF"])
    }

    @MainActor
    func testDuplicateFilenamesReceiveUniqueSuffixes() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let firstSource = root.appendingPathComponent("first.png")
        let secondSource = root.appendingPathComponent("second.png")
        try MediaTestFixtures.writePNG(to: firstSource)
        try MediaTestFixtures.writePNG(to: secondSource)

        let first = try store.importCopy(from: firstSource, preferredFilename: "same.png", expectedKind: .image)
        let second = try store.importCopy(from: secondSource, preferredFilename: "same.png", expectedKind: .image)
        XCTAssertEqual(first.name, "same.png")
        XCTAssertEqual(second.name, "same-1.png")
        XCTAssertEqual(store.imageItems.map(\.name), ["same-1.png", "same.png"])
    }

    @MainActor
    func testBackgroundRefreshPicksUpExternalChangesAndDeferredInitStartsEmpty() async throws {
        let root = try MediaTestFixtures.makeTempDirectory(prefix: "khua-bg-refresh-tests")
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = root.appendingPathComponent("Vault", isDirectory: true)
        let staging = root.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

        try MediaTestFixtures.writePNG(to: vault.appendingPathComponent("existing.png"))

        let deferredStore = LocalLibraryStore(vaultURL: vault, stagingURL: staging, scanSynchronously: false)
        XCTAssertTrue(deferredStore.items.isEmpty)
        await deferredStore.refreshInBackground()
        XCTAssertEqual(deferredStore.imageItems.map(\.name), ["existing.png"])
        XCTAssertEqual(deferredStore.storageFootprint.imageCount, 1)

        try MediaTestFixtures.writePNG(to: vault.appendingPathComponent("external.png"))
        await deferredStore.refreshInBackground()
        XCTAssertEqual(deferredStore.imageItems.map(\.name), ["existing.png", "external.png"])
        XCTAssertEqual(deferredStore.storageFootprint.imageCount, 2)

        let syncStore = LocalLibraryStore(vaultURL: vault, stagingURL: staging)
        XCTAssertEqual(syncStore.imageItems.map(\.name), ["existing.png", "external.png"])
    }

    @MainActor
    func testImportCopyRemovesInboxSource() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let docsDir = try XCTUnwrap(
            FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        )
        let inboxDir = docsDir.appendingPathComponent("Inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inboxDir, withIntermediateDirectories: true)
        let inboxURL = inboxDir.appendingPathComponent("khua-test-\(UUID().uuidString).png")
        try MediaTestFixtures.writePNG(to: inboxURL)
        defer { try? FileManager.default.removeItem(at: inboxURL) }

        let imported = try store.importCopy(from: inboxURL, expectedKind: .image)
        XCTAssertEqual(imported.name, inboxURL.lastPathComponent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: inboxURL.path))
    }
}
