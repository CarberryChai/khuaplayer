import Foundation
import SwiftData

@Model
final class PlaybackProgressEntry {
    #Unique<PlaybackProgressEntry>([\.mediaKey])

    var mediaKey: String
    var position: Double
    var duration: Double
    var updatedAt: Date

    init(mediaKey: String, position: Double, duration: Double, updatedAt: Date = Date()) {
        self.mediaKey = mediaKey
        self.position = position
        self.duration = duration
        self.updatedAt = updatedAt
    }
}

@MainActor
final class PlaybackProgressStore {
    private static let minResumeSeconds = 3.0
    private static let endMarginSeconds = 5.0
    private static let maxStoredEntries = 500

    static var defaultStoreURL: URL {
        LocalLibraryStore.defaultBaseURL.appendingPathComponent("PlaybackProgress.store")
    }

    private let container: ModelContainer
    private let modelContext: ModelContext
    private let vaultURL: URL

    static func makeContainer(storeURL: URL? = nil, inMemory: Bool = false) throws -> ModelContainer {
        let schema = Schema([PlaybackProgressEntry.self])
        let config: ModelConfiguration
        if inMemory {
            config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        } else {
            let url = storeURL ?? defaultStoreURL
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            LocalLibraryStore.applyVaultProtection(to: dir, isDirectory: true)
            config = ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)
        }
        return try ModelContainer(for: schema, configurations: [config])
    }

    init(
        container: ModelContainer? = nil,
        storeURL: URL? = nil,
        vaultURL: URL = LocalLibraryStore.defaultVaultURL
    ) {
        self.vaultURL = vaultURL
        if let container {
            self.container = container
        } else {
            do {
                self.container = try Self.makeContainer(storeURL: storeURL, inMemory: false)
            } catch {
                NSLog("PlaybackProgressStore persistent container failed (%@), falling back to in-memory: %@",
                      (storeURL ?? Self.defaultStoreURL).path, String(describing: error))
                self.container = try! Self.makeContainer(inMemory: true)
            }
        }
        let ctx = ModelContext(self.container)
        ctx.autosaveEnabled = false
        self.modelContext = ctx
    }

    func resumePosition(for source: SPMediaSource) -> Double? {
        let key = mediaKey(for: source)
        guard let entry = fetchEntry(forKey: key),
              Self.isResumable(position: entry.position, duration: entry.duration)
        else {
            return nil
        }
        return entry.position
    }

    func recordProgress(for source: SPMediaSource, position: Double, duration: Double) {
        guard position.isFinite, duration.isFinite, duration > 0 else { return }
        let key = mediaKey(for: source)
        if duration > 10.0 && position >= duration - Self.endMarginSeconds {
            if let existing = fetchEntry(forKey: key) {
                modelContext.delete(existing)
                try? modelContext.save()
            }
            return
        }
        guard position >= Self.minResumeSeconds else { return }

        if let existing = fetchEntry(forKey: key) {
            existing.position = position
            existing.duration = duration
            existing.updatedAt = Date()
        } else {
            modelContext.insert(
                PlaybackProgressEntry(
                    mediaKey: key,
                    position: position,
                    duration: duration,
                    updatedAt: Date()
                )
            )
        }
        trimIfNeeded()
        do {
            try modelContext.save()
        } catch {
            NSLog("PlaybackProgressStore save failed: %@", String(describing: error))
        }
    }

    func clearProgress(for source: SPMediaSource) {
        let key = mediaKey(for: source)
        if let existing = fetchEntry(forKey: key) {
            modelContext.delete(existing)
            try? modelContext.save()
        }
    }

    func clearProgress(forLocalFilename filename: String) {
        let key = Self.vaultKey(filename: filename)
        if let existing = fetchEntry(forKey: key) {
            modelContext.delete(existing)
            try? modelContext.save()
        }
    }

    static func vaultKey(filename: String) -> String {
        "vault:\(filename)"
    }

    func mediaKey(for source: SPMediaSource) -> String {
        if let localURL = source.localURL {
            let resolvedVault = vaultURL.resolvingSymlinksInPath().standardizedFileURL.path
            let resolvedFile = localURL.resolvingSymlinksInPath().standardizedFileURL.path
            if resolvedFile.hasPrefix(resolvedVault + "/") {
                return Self.vaultKey(filename: localURL.lastPathComponent)
            }
            return "local-path:\(resolvedFile)"
        }
        if let hint = source.pathHint, !hint.isEmpty {
            return "remote:\(hint)"
        }
        return "name:\(source.displayName)"
    }

    private func fetchEntry(forKey key: String) -> PlaybackProgressEntry? {
        var descriptor = FetchDescriptor<PlaybackProgressEntry>(
            predicate: #Predicate { $0.mediaKey == key }
        )
        descriptor.fetchLimit = 1
        do {
            return try modelContext.fetch(descriptor).first
        } catch {
            NSLog("PlaybackProgressStore fetch failed: %@", String(describing: error))
            return nil
        }
    }

    private func trimIfNeeded() {
        let descriptor = FetchDescriptor<PlaybackProgressEntry>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        guard let all = try? modelContext.fetch(descriptor),
              all.count > Self.maxStoredEntries
        else { return }
        for entry in all.dropFirst(Self.maxStoredEntries) {
            modelContext.delete(entry)
        }
    }

    private static func isResumable(position: Double, duration: Double) -> Bool {
        guard position.isFinite, duration.isFinite,
              position >= minResumeSeconds, duration > 0
        else { return false }
        if duration > 10.0 && position >= duration - endMarginSeconds {
            return false
        }
        return true
    }
}
