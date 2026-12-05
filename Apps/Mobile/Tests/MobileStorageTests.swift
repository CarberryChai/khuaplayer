import Foundation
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
    func testLocalLibraryStoreFiltersAndDeletesMedia() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("khua-lib-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        try Data("video".utf8).write(to: tmpDir.appendingPathComponent("clip.mp4"))
        try Data("ignore".utf8).write(to: tmpDir.appendingPathComponent("readme.txt"))

        let lib = LocalLibraryStore(documentsURL: tmpDir)
        XCTAssertEqual(lib.items.map(\.name), ["clip.mp4"])

        let item = try XCTUnwrap(lib.items.first)
        lib.delete(item)
        XCTAssertTrue(lib.items.isEmpty)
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
    func testPlaybackProgressStoreLifecycleAndToggle() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("khua-progress-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let suiteName = "khua-progress-suite-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let storeURL = tmpDir.appendingPathComponent("playback_progress.json")
        let docsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let docsFile = docsDir.appendingPathComponent("resume-test-\(UUID().uuidString).mp4")
        let src = SPMediaSource.localFileURL(docsFile)

        let store = PlaybackProgressStore(storageURL: storeURL, userDefaults: defaults)
        XCTAssertTrue(store.isMemoryEnabled)
        XCTAssertNil(store.resumePosition(for: src))

        // Positions below 3s are ignored.
        store.recordProgress(for: src, position: 2.0, duration: 120.0)
        XCTAssertNil(store.resumePosition(for: src))

        // Mid-playback progress persists and reloads.
        store.recordProgress(for: src, position: 47.5, duration: 120.0)
        XCTAssertEqual(store.resumePosition(for: src) ?? 0, 47.5, accuracy: 0.001)
        XCTAssertEqual(store.savedRecord(forLocalFilename: docsFile.lastPathComponent)?.position ?? 0, 47.5, accuracy: 0.001)

        let reloaded = PlaybackProgressStore(storageURL: storeURL, userDefaults: defaults)
        XCTAssertEqual(reloaded.resumePosition(for: src) ?? 0, 47.5, accuracy: 0.001)

        // Disabling memory suppresses resume and new writes without losing setting across reloads.
        reloaded.setMemoryEnabled(false)
        XCTAssertNil(reloaded.resumePosition(for: src))
        reloaded.recordProgress(for: src, position: 80.0, duration: 120.0)
        let reloadedDisabled = PlaybackProgressStore(storageURL: storeURL, userDefaults: defaults)
        XCTAssertFalse(reloadedDisabled.isMemoryEnabled)
        XCTAssertNil(reloadedDisabled.resumePosition(for: src))

        // Re-enabling restores resume at last saved valid point; near-end clears entry.
        reloadedDisabled.setMemoryEnabled(true)
        XCTAssertEqual(reloadedDisabled.resumePosition(for: src) ?? 0, 47.5, accuracy: 0.001)
        reloadedDisabled.recordProgress(for: src, position: 117.0, duration: 120.0)
        XCTAssertNil(reloadedDisabled.resumePosition(for: src))
    }
}
