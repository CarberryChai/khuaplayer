import Darwin
import Foundation
import SwiftUI
import UIKit
import XCTest
@testable import KhuaMobile

private final class InMemoryCredentialStore: ServerCredentialStoring, @unchecked Sendable {
    private var storage: [UUID: ServerCredentials] = [:]

    func save(_ credentials: ServerCredentials, forServerID id: UUID) throws {
        storage[id] = credentials
    }

    func load(forServerID id: UUID) -> ServerCredentials {
        storage[id] ?? ServerCredentials()
    }

    func delete(forServerID id: UUID) {
        storage.removeValue(forKey: id)
    }
}

private final class MockBiometricAuthenticator: BiometricAuthenticating, @unchecked Sendable {
    let biometryDisplayName = "面容 ID"
    private let lock = NSLock()
    private var shouldSucceed: Bool

    init(shouldSucceed: Bool) {
        self.shouldSucceed = shouldSucceed
    }

    func setShouldSucceed(_ value: Bool) {
        lock.lock()
        shouldSucceed = value
        lock.unlock()
    }

    func authenticate(reason: String) async -> Result<Void, Error> {
        let ok: Bool = lock.withLock { shouldSucceed }
        if ok {
            return .success(())
        }
        return .failure(NSError(domain: "MockAuth", code: 1, userInfo: [NSLocalizedDescriptionKey: "Auth declined"]))
    }
}

final class MobileStorageTests: XCTestCase {
    @MainActor
    func testServerStorePersistenceAndNormalizedInput() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("khua-server-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let jsonURL = tmpDir.appendingPathComponent("servers.json")
        let credsStore = InMemoryCredentialStore()
        let store = ServerStore(storageURL: jsonURL, credentialStore: credsStore)

        let parsed = ServerStore.normalizeConnectionInput("https://dav.example.com:8443/media", fallbackProtocol: .smb)
        XCTAssertEqual(parsed.serverProtocol, .webdav)
        XCTAssertEqual(parsed.host, "dav.example.com")
        XCTAssertEqual(parsed.port, 8443)
        XCTAssertTrue(parsed.useTLS)
        XCTAssertEqual(parsed.basePath, "/media")

        let server = SavedServer(
            name: "Home NAS",
            serverProtocol: parsed.serverProtocol,
            host: parsed.host,
            port: parsed.port,
            useTLS: parsed.useTLS,
            basePath: parsed.basePath
        )
        store.save(server, credentials: ServerCredentials(username: "alice", password: "pw"))
        XCTAssertEqual(store.servers.count, 1)

        let reloaded = ServerStore(storageURL: jsonURL, credentialStore: credsStore)
        XCTAssertEqual(reloaded.servers.count, 1)
        XCTAssertEqual(reloaded.servers.first?.webDAVBaseURL?.absoluteString, "https://dav.example.com:8443/media/")
        XCTAssertEqual(reloaded.credentials(for: server).username, "alice")
        XCTAssertEqual(reloaded.credentials(for: server).httpBasicHeaderValue, "Basic YWxpY2U6cHc=")

        reloaded.delete(server)
        XCTAssertTrue(reloaded.servers.isEmpty)
    }

    @MainActor
    func testLocalLibraryStoreFiltersIngestsAndMeasuresFootprint() throws {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("khua-lib-tests-\(UUID().uuidString)")
        let vaultDir = rootDir.appendingPathComponent("Vault", isDirectory: true)
        let stagingDir = rootDir.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: vaultDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        try Data("video".utf8).write(to: vaultDir.appendingPathComponent("clip.mp4"))
        try Data("ignore".utf8).write(to: vaultDir.appendingPathComponent("readme.txt"))
        try Data("stale".utf8).write(to: stagingDir.appendingPathComponent("interrupted.part"))

        let lib = LocalLibraryStore(vaultURL: vaultDir, stagingURL: stagingDir)
        XCTAssertEqual(lib.items.map(\.name), ["clip.mp4"])
        XCTAssertEqual(lib.storageFootprint.videoCount, 1)
        XCTAssertEqual(lib.storageFootprint.imageCount, 0)
        XCTAssertEqual(lib.storageFootprint.totalLogicalBytes, 5)
        XCTAssertGreaterThan(lib.storageFootprint.totalAllocatedBytes, 0)

        let vaultVals = try vaultDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(vaultVals.isExcludedFromBackup, true)

        let stagingContents = try FileManager.default.contentsOfDirectory(atPath: stagingDir.path)
        XCTAssertTrue(stagingContents.isEmpty)

        let externalURL = rootDir.appendingPathComponent("imported.mov")
        try MediaTestFixtures.minimalISOMediaData(size: 4096, fill: 0x2A).write(to: externalURL)
        let moved = try lib.ingestMove(from: externalURL)
        XCTAssertEqual(moved.name, "imported.mov")
        XCTAssertFalse(FileManager.default.fileExists(atPath: externalURL.path))
        XCTAssertEqual(lib.storageFootprint.videoCount, 2)

        for item in lib.items {
            lib.delete(item)
        }
        XCTAssertTrue(lib.items.isEmpty)
        XCTAssertEqual(lib.storageFootprint.videoCount, 0)
        XCTAssertEqual(lib.storageFootprint.imageCount, 0)
        XCTAssertEqual(lib.storageFootprint.totalAllocatedBytes, 0)
    }

    @MainActor
    func testLocalLibraryStoreClassifiesMixedMediaAndTracksImageCounts() throws {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("khua-mixed-lib-tests-\(UUID().uuidString)")
        let vaultDir = rootDir.appendingPathComponent("Vault", isDirectory: true)
        let stagingDir = rootDir.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: vaultDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let files: [(String, Int)] = [
            ("b.JPG", 12),
            ("a.HEIC", 10),
            ("c.mp4", 20),
            ("d.MOV", 21),
            ("e.webp", 15),
            ("f.mkv", 18),
            ("notes.txt", 7)
        ]
        for (name, byteCount) in files {
            try Data(repeating: 0x5A, count: byteCount).write(to: vaultDir.appendingPathComponent(name))
        }

        let lib = LocalLibraryStore(vaultURL: vaultDir, stagingURL: stagingDir)

        XCTAssertEqual(
            lib.items.map(\.name),
            ["a.HEIC", "b.JPG", "c.mp4", "d.MOV", "e.webp", "f.mkv"]
        )
        XCTAssertEqual(lib.videoItems.map(\.name), ["c.mp4", "d.MOV", "f.mkv"])
        XCTAssertEqual(lib.imageItems.map(\.name), ["a.HEIC", "b.JPG", "e.webp"])
        XCTAssertTrue(lib.videoItems.allSatisfy { $0.kind == .video })
        XCTAssertTrue(lib.imageItems.allSatisfy { $0.kind == .image })
        XCTAssertEqual(lib.storageFootprint.videoCount, 3)
        XCTAssertEqual(lib.storageFootprint.imageCount, 3)
        XCTAssertEqual(lib.storageFootprint.totalLogicalBytes, 10 + 12 + 20 + 21 + 15 + 18)
        XCTAssertGreaterThan(lib.storageFootprint.totalAllocatedBytes, 0)

        let externalPhoto = rootDir.appendingPathComponent("moved.PNG")
        try MediaTestFixtures.writePNG(to: externalPhoto)
        let moved = try lib.ingestMove(from: externalPhoto)
        XCTAssertEqual(moved.kind, .image)
        XCTAssertEqual(lib.storageFootprint.videoCount, 3)
        XCTAssertEqual(lib.storageFootprint.imageCount, 4)

        let externalCopy = rootDir.appendingPathComponent("copied.jpg")
        try MediaTestFixtures.jpegData().write(to: externalCopy)
        let copied = try lib.importCopy(from: externalCopy)
        XCTAssertEqual(copied.kind, .image)
        XCTAssertEqual(lib.storageFootprint.videoCount, 3)
        XCTAssertEqual(lib.storageFootprint.imageCount, 5)
        XCTAssertEqual(lib.storageFootprint.totalLogicalBytes, 96 + moved.size + copied.size)

        let jpg = try XCTUnwrap(lib.imageItems.first(where: { $0.name == "b.JPG" }))
        lib.delete(jpg)
        XCTAssertEqual(lib.storageFootprint.videoCount, 3)
        XCTAssertEqual(lib.storageFootprint.imageCount, 4)
        XCTAssertEqual(lib.storageFootprint.totalLogicalBytes, 96 + moved.size + copied.size - 12)

        let video = try XCTUnwrap(lib.videoItems.first(where: { $0.name == "c.mp4" }))
        lib.delete(video)
        XCTAssertEqual(lib.storageFootprint.videoCount, 2)
        XCTAssertEqual(lib.storageFootprint.imageCount, 4)
        XCTAssertEqual(lib.storageFootprint.totalLogicalBytes, 96 + moved.size + copied.size - 12 - 20)
        XCTAssertTrue(lib.videoItems.allSatisfy { $0.kind == .video })
        XCTAssertTrue(lib.imageItems.allSatisfy { $0.kind == .image })
    }

    @MainActor
    func testLocalLibraryStoreValidatesExtensionsAndExpectedKinds() throws {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("khua-validate-lib-tests-\(UUID().uuidString)")
        let vaultDir = rootDir.appendingPathComponent("Vault", isDirectory: true)
        let stagingDir = rootDir.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: vaultDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        try Data(repeating: 0x33, count: 64).write(to: vaultDir.appendingPathComponent("raw.DNG"))
        let lib = LocalLibraryStore(vaultURL: vaultDir, stagingURL: stagingDir)
        XCTAssertEqual(lib.imageItems.map(\.name), ["raw.DNG"])
        XCTAssertEqual(lib.storageFootprint.imageCount, 1)
        XCTAssertEqual(lib.storageFootprint.videoCount, 0)

        let unsupportedTxt = rootDir.appendingPathComponent("notes.txt")
        try Data("hello".utf8).write(to: unsupportedTxt)
        XCTAssertThrowsError(try lib.ingestMove(from: unsupportedTxt)) { error in
            XCTAssertEqual(error as? LocalLibraryError, .unsupportedFileType("txt"))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: unsupportedTxt.path))

        let unsupportedPdf = rootDir.appendingPathComponent("doc.pdf")
        try Data("pdf".utf8).write(to: unsupportedPdf)
        XCTAssertThrowsError(try lib.importCopy(from: unsupportedPdf)) { error in
            XCTAssertEqual(error as? LocalLibraryError, .unsupportedFileType("pdf"))
        }
        XCTAssertEqual(lib.storageFootprint.imageCount, 1)
        XCTAssertEqual(lib.storageFootprint.videoCount, 0)

        let videoFile = rootDir.appendingPathComponent("clip.mp4")
        try Data(repeating: 0x44, count: 32).write(to: videoFile)
        XCTAssertThrowsError(try lib.ingestMove(from: videoFile, expectedKind: .image)) { error in
            XCTAssertEqual(
                error as? LocalLibraryError,
                .unexpectedMediaKind(expected: .image, actual: .video)
            )
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: videoFile.path))

        let imageFile = rootDir.appendingPathComponent("photo.jpg")
        try Data(repeating: 0x55, count: 32).write(to: imageFile)
        XCTAssertThrowsError(try lib.importCopy(from: imageFile, expectedKind: .video)) { error in
            XCTAssertEqual(
                error as? LocalLibraryError,
                .unexpectedMediaKind(expected: .video, actual: .image)
            )
        }
        XCTAssertEqual(lib.storageFootprint.imageCount, 1)
        XCTAssertEqual(lib.storageFootprint.videoCount, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: vaultDir.path), ["raw.DNG"])
    }

    @MainActor
    func testDeletingImageEvictsThumbnailCache() async throws {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("khua-delete-cache-tests-\(UUID().uuidString)")
        let vaultDir = rootDir.appendingPathComponent("Vault", isDirectory: true)
        let stagingDir = rootDir.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: vaultDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let imageURL = vaultDir.appendingPathComponent("cached.png")
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 200), format: format).image { ctx in
            UIColor.systemRed.setFill()
            ctx.fill(CGRect(origin: .zero, size: CGSize(width: 200, height: 200)))
        }
        try XCTUnwrap(image.pngData()).write(to: imageURL)

        let lib = LocalLibraryStore(vaultURL: vaultDir, stagingURL: stagingDir)
        let item = try XCTUnwrap(lib.imageItems.first)

        let loaded = await LocalImageLoader.thumbnail(for: item.url)
        XCTAssertNotNil(loaded)
        XCTAssertNotNil(LocalImageLoader.cachedThumbnail(for: item.url))

        lib.delete(item)
        XCTAssertNil(LocalImageLoader.cachedThumbnail(for: item.url))
        XCTAssertTrue(lib.imageItems.isEmpty)
    }

    func testMediaSourceFactories() throws {
        let fileURL = URL(fileURLWithPath: "/tmp/movie.mkv")
        let local = SPMediaSource.localFileURL(fileURL)
        XCTAssertFalse(local.isRemote)
        XCTAssertEqual(local.displayName, "movie.mkv")

        let remoteURL = try XCTUnwrap(URL(string: "https://example.com/stream.mp4"))
        let http = SPMediaSource.httpURL(remoteURL, headers: ["User-Agent": "Khua"])
        XCTAssertNotNil(http)
        XCTAssertTrue(http?.isRemote == true)

        let badURL = try XCTUnwrap(URL(string: "ftp://example.com/stream.mp4"))
        XCTAssertNil(SPMediaSource.httpURL(badURL, headers: nil))

        let smb = SPMediaSource.smbServer("nas.local", port: 445, share: "Media", path: "Movies/a.mp4", username: nil, password: nil, domain: nil)
        XCTAssertNotNil(smb)
        XCTAssertTrue(smb?.isRemote == true)
    }

    @MainActor
    func testSwiftDataPlaybackProgressStoreHeadlessLifecycle() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("khua-progress-tests-\(UUID().uuidString)")
        let vaultDir = tmpDir.appendingPathComponent("Vault", isDirectory: true)
        try FileManager.default.createDirectory(at: vaultDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let storeURL = tmpDir.appendingPathComponent("PlaybackProgress.store")
        let vaultFile = vaultDir.appendingPathComponent("resume-test-\(UUID().uuidString).mp4")
        let src = SPMediaSource.localFileURL(vaultFile)

        let container = try PlaybackProgressStore.makeContainer(storeURL: storeURL, inMemory: false)
        let store = PlaybackProgressStore(container: container, vaultURL: vaultDir)
        XCTAssertNil(store.resumePosition(for: src))

        // Positions below 3s are ignored.
        store.recordProgress(for: src, position: 2.0, duration: 120.0)
        XCTAssertNil(store.resumePosition(for: src))

        // Mid-playback progress persists across reopening the SwiftData SQLite store.
        store.recordProgress(for: src, position: 47.5, duration: 120.0)
        XCTAssertEqual(store.resumePosition(for: src) ?? 0, 47.5, accuracy: 0.001)

        let reloaded = PlaybackProgressStore(storeURL: storeURL, vaultURL: vaultDir)
        XCTAssertEqual(reloaded.resumePosition(for: src) ?? 0, 47.5, accuracy: 0.001)

        // Updating overwrites the unique entry cleanly.
        reloaded.recordProgress(for: src, position: 63.25, duration: 120.0)
        let reloadedUpdated = PlaybackProgressStore(storeURL: storeURL, vaultURL: vaultDir)
        XCTAssertEqual(reloadedUpdated.resumePosition(for: src) ?? 0, 63.25, accuracy: 0.001)

        // Near-end clears the progress entry.
        reloadedUpdated.recordProgress(for: src, position: 117.0, duration: 120.0)
        XCTAssertNil(reloadedUpdated.resumePosition(for: src))
    }

    @MainActor
    func testAppLockControllerPoliciesAndCurtain() async throws {
        let suiteName = "khua-lock-suite-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let auth = MockBiometricAuthenticator(shouldSucceed: false)
        let lock = AppLockController(userDefaults: defaults, authenticator: auth)
        XCTAssertFalse(lock.isLockEnabled)
        XCTAssertFalse(lock.isLocked)
        XCTAssertFalse(lock.isPrivacyCurtainVisible)

        let failedEnable = await lock.setLockEnabled(true)
        XCTAssertFalse(failedEnable)
        XCTAssertFalse(lock.isLockEnabled)

        auth.setShouldSucceed(true)
        let enabled = await lock.setLockEnabled(true)
        XCTAssertTrue(enabled)
        XCTAssertTrue(lock.isLockEnabled)
        XCTAssertFalse(lock.isLocked)

        // App Switcher transition blanks preview without triggering re-lock prematurely.
        lock.handleScenePhaseChange(.inactive)
        XCTAssertTrue(lock.isPrivacyCurtainVisible)
        XCTAssertFalse(lock.isLocked)

        // Returning active without backgrounding lifts the curtain.
        lock.handleScenePhaseChange(.active)
        XCTAssertFalse(lock.isPrivacyCurtainVisible)

        // Moving to background immediately locks.
        lock.handleScenePhaseChange(.background)
        XCTAssertTrue(lock.isLocked)
        XCTAssertTrue(lock.isPrivacyCurtainVisible)

        await lock.unlock()
        XCTAssertFalse(lock.isLocked)
        XCTAssertFalse(lock.isPrivacyCurtainVisible)

        // Protected data unavailable (screen lock) also immediately locks.
        lock.handleProtectedDataWillBecomeUnavailable()
        XCTAssertTrue(lock.isLocked)
        XCTAssertTrue(lock.isPrivacyCurtainVisible)
    }

    @MainActor
    func testUSBTransferReceiverStreamsIntoVault() async throws {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("khua-usb-tests-\(UUID().uuidString)")
        let vaultDir = rootDir.appendingPathComponent("Vault", isDirectory: true)
        let stagingDir = rootDir.appendingPathComponent("Staging", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let lib = LocalLibraryStore(vaultURL: vaultDir, stagingURL: stagingDir)
        let receiver = USBTransferReceiver(libraryStore: lib, port: 0)
        try receiver.start()
        defer { receiver.stop() }

        let port = receiver.listeningPort
        XCTAssertGreaterThan(port, 0)

        let payload = MediaTestFixtures.minimalISOMediaData(size: 128 * 1024, fill: 0xAB)
        let responseMessage: String = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
                    guard fd >= 0 else {
                        throw NSError(domain: "USBTest", code: 1)
                    }
                    defer { Darwin.close(fd) }

                    var addr = sockaddr_in()
                    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                    addr.sin_family = sa_family_t(AF_INET)
                    addr.sin_port = port.bigEndian
                    addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)

                    let rc = withUnsafePointer(to: &addr) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                    guard rc == 0 else {
                        throw NSError(domain: "USBTest", code: Int(errno))
                    }

                    let nameData = Data("nested/folder/usb_sample.mp4".utf8)
                    var packet = Data("KHUAUSB1".utf8)
                    var beNameLen = UInt32(nameData.count).bigEndian
                    var beFileSize = UInt64(payload.count).bigEndian
                    withUnsafeBytes(of: &beNameLen) { packet.append(contentsOf: $0) }
                    withUnsafeBytes(of: &beFileSize) { packet.append(contentsOf: $0) }
                    packet.append(nameData)
                    packet.append(payload)

                    try packet.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        var sent = 0
                        while sent < packet.count {
                            let n = Darwin.send(fd, base.advanced(by: sent), packet.count - sent, 0)
                            guard n > 0 else { throw NSError(domain: "USBTest", code: 2) }
                            sent += n
                        }
                    }

                    var hdr = Data(count: 9)
                    var offset = 0
                    try hdr.withUnsafeMutableBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        while offset < 9 {
                            let n = Darwin.recv(fd, base.advanced(by: offset), 9 - offset, 0)
                            guard n > 0 else { throw NSError(domain: "USBTest", code: 3) }
                            offset += n
                        }
                    }
                    guard hdr.prefix(4) == Data("KRES".utf8), hdr[4] == 0 else {
                        throw NSError(domain: "USBTest", code: 4)
                    }
                    var msgLenBE: UInt32 = 0
                    _ = withUnsafeMutableBytes(of: &msgLenBE) { hdr.copyBytes(to: $0, from: 5..<9) }
                    let msgLen = Int(UInt32(bigEndian: msgLenBE))
                    var msgData = Data(count: msgLen)
                    offset = 0
                    try msgData.withUnsafeMutableBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        while offset < msgLen {
                            let n = Darwin.recv(fd, base.advanced(by: offset), msgLen - offset, 0)
                            guard n > 0 else { throw NSError(domain: "USBTest", code: 5) }
                            offset += n
                        }
                    }
                    let msg = String(data: msgData, encoding: .utf8) ?? ""
                    continuation.resume(returning: msg)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        XCTAssertEqual(responseMessage, "usb_sample.mp4")
        XCTAssertEqual(lib.items.map(\.name), ["usb_sample.mp4"])
        XCTAssertEqual(lib.storageFootprint.videoCount, 1)
        XCTAssertEqual(lib.storageFootprint.imageCount, 0)
        let savedURL = try XCTUnwrap(lib.items.first?.url)
        XCTAssertEqual(try Data(contentsOf: savedURL), payload)
        let stagingFiles = try FileManager.default.contentsOfDirectory(atPath: stagingDir.path)
        XCTAssertTrue(stagingFiles.isEmpty)
    }
}
