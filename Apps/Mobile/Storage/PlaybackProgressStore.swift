import Foundation
import Observation

struct PlaybackProgressRecord: Codable, Equatable, Sendable {
    var position: Double
    var duration: Double
    var updatedAt: Date
}

@MainActor
@Observable
final class PlaybackProgressStore {
    private static let enabledDefaultsKey = "khua.mobile.playbackProgressMemoryEnabled"
    private static let minResumeSeconds = 3.0
    private static let endMarginSeconds = 5.0
    private static let maxStoredEntries = 500

    private(set) var isMemoryEnabled: Bool
    private(set) var records: [String: PlaybackProgressRecord] = [:]

    @ObservationIgnored private let storageURL: URL
    @ObservationIgnored private let userDefaults: UserDefaults

    init(
        storageURL: URL? = nil,
        userDefaults: UserDefaults = .standard
    ) {
        if let storageURL {
            self.storageURL = storageURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.storageURL = appSupport.appendingPathComponent("KhuaMobile/playback_progress.json")
        }
        self.userDefaults = userDefaults
        if userDefaults.object(forKey: Self.enabledDefaultsKey) == nil {
            self.isMemoryEnabled = true
        } else {
            self.isMemoryEnabled = userDefaults.bool(forKey: Self.enabledDefaultsKey)
        }
        load()
    }

    func setMemoryEnabled(_ enabled: Bool) {
        isMemoryEnabled = enabled
        userDefaults.set(enabled, forKey: Self.enabledDefaultsKey)
    }

    func resumePosition(for source: SPMediaSource) -> Double? {
        guard isMemoryEnabled else { return nil }
        let key = Self.mediaKey(for: source)
        guard let rec = records[key],
              Self.isResumable(position: rec.position, duration: rec.duration)
        else {
            return nil
        }
        return rec.position
    }

    func savedRecord(forLocalFilename filename: String) -> PlaybackProgressRecord? {
        guard isMemoryEnabled else { return nil }
        guard let rec = records[Self.localKey(filename: filename)],
              Self.isResumable(position: rec.position, duration: rec.duration)
        else {
            return nil
        }
        return rec
    }

    func recordProgress(for source: SPMediaSource, position: Double, duration: Double) {
        guard isMemoryEnabled,
              position.isFinite, duration.isFinite, duration > 0
        else { return }
        let key = Self.mediaKey(for: source)
        if duration > 10.0 && position >= duration - Self.endMarginSeconds {
            if records.removeValue(forKey: key) != nil {
                persist()
            }
            return
        }
        guard position >= Self.minResumeSeconds else { return }
        records[key] = PlaybackProgressRecord(
            position: position,
            duration: duration,
            updatedAt: Date()
        )
        trimIfNeeded()
        persist()
    }

    func clearProgress(for source: SPMediaSource) {
        let key = Self.mediaKey(for: source)
        if records.removeValue(forKey: key) != nil {
            persist()
        }
    }

    func clearProgress(forLocalFilename filename: String) {
        if records.removeValue(forKey: Self.localKey(filename: filename)) != nil {
            persist()
        }
    }

    static func localKey(filename: String) -> String {
        "local:\(filename)"
    }

    static func mediaKey(for source: SPMediaSource) -> String {
        if let localURL = source.localURL {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
                .standardizedFileURL.path
            let path = localURL.standardizedFileURL.path
            if let docs, path.hasPrefix(docs + "/") {
                return localKey(filename: localURL.lastPathComponent)
            }
            return "local-path:\(path)"
        }
        if let hint = source.pathHint, !hint.isEmpty {
            return "remote:\(hint)"
        }
        return "name:\(source.displayName)"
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

    private func load() {
        guard let data = try? Data(contentsOf: storageURL),
              let decoded = try? JSONDecoder().decode([String: PlaybackProgressRecord].self, from: data)
        else {
            records = [:]
            return
        }
        records = decoded
    }

    private func trimIfNeeded() {
        guard records.count > Self.maxStoredEntries else { return }
        let sorted = records.sorted { $0.value.updatedAt > $1.value.updatedAt }
        records = Dictionary(uniqueKeysWithValues: sorted.prefix(Self.maxStoredEntries).map { ($0.key, $0.value) })
    }

    private func persist() {
        let dir = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(records) else { return }
        try? data.write(to: storageURL, options: .atomic)
    }
}
