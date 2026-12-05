import Foundation
import Observation

struct LocalMediaItem: Identifiable, Hashable, Sendable {
    let id: URL
    let url: URL
    let name: String
    let size: Int64
    let modifiedDate: Date?
}

@MainActor
@Observable
final class LocalLibraryStore {
    private(set) var items: [LocalMediaItem] = []
    private(set) var lastError: String?

    @ObservationIgnored let documentsURL: URL

    init(documentsURL: URL? = nil) {
        if let documentsURL {
            self.documentsURL = documentsURL
        } else {
            self.documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
        }
        try? FileManager.default.createDirectory(at: self.documentsURL, withIntermediateDirectories: true)
        refresh()
    }

    func refresh() {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let urls = try? fm.contentsOfDirectory(
            at: documentsURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            items = []
            return
        }

        var loaded: [LocalMediaItem] = []
        for url in urls {
            guard let vals = try? url.resourceValues(forKeys: Set(keys)),
                  vals.isRegularFile == true
            else { continue }
            let ext = url.pathExtension.lowercased()
            guard MediaFileTypes.supportedExtensions.contains(ext) else { continue }
            loaded.append(LocalMediaItem(
                id: url,
                url: url,
                name: url.lastPathComponent,
                size: Int64(vals.fileSize ?? 0),
                modifiedDate: vals.contentModificationDate
            ))
        }
        loaded.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        items = loaded
    }

    @discardableResult
    func importCopy(from sourceURL: URL, preferredFilename: String? = nil) throws -> LocalMediaItem {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        let fm = FileManager.default
        try fm.createDirectory(at: documentsURL, withIntermediateDirectories: true)

        let resolvedSrc = sourceURL.resolvingSymlinksInPath()
        let resolvedDocs = documentsURL.resolvingSymlinksInPath()
        if resolvedSrc.deletingLastPathComponent() == resolvedDocs,
           fm.fileExists(atPath: resolvedSrc.path) {
            refresh()
            if let existing = items.first(where: { $0.url.resolvingSymlinksInPath() == resolvedSrc }) {
                return existing
            }
        }

        let rawName = (preferredFilename?.isEmpty == false ? preferredFilename! : sourceURL.lastPathComponent)
        let safeName = rawName.isEmpty ? "video-\(Int(Date().timeIntervalSince1970)).mp4" : rawName
        let destURL = uniqueDestinationURL(for: safeName)

        if resolvedSrc != destURL.resolvingSymlinksInPath() {
            try fm.copyItem(at: sourceURL, to: destURL)
        }
        refresh()
        if let match = items.first(where: { $0.url.standardizedFileURL == destURL.standardizedFileURL }) {
            return match
        }
        let attrs = try? fm.attributesOfItem(atPath: destURL.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        return LocalMediaItem(id: destURL, url: destURL, name: destURL.lastPathComponent, size: size, modifiedDate: Date())
    }

    func delete(_ item: LocalMediaItem) {
        do {
            try FileManager.default.removeItem(at: item.url)
            items.removeAll { $0.id == item.id }
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func uniqueDestinationURL(for filename: String) -> URL {
        let fm = FileManager.default
        let candidate = documentsURL.appendingPathComponent(filename)
        if !fm.fileExists(atPath: candidate.path) {
            return candidate
        }
        let base = (filename as NSString).deletingPathExtension
        let ext = (filename as NSString).pathExtension
        for n in 1...999 {
            let suffixed = ext.isEmpty ? "\(base)-\(n)" : "\(base)-\(n).\(ext)"
            let next = documentsURL.appendingPathComponent(suffixed)
            if !fm.fileExists(atPath: next.path) {
                return next
            }
        }
        return documentsURL.appendingPathComponent("\(UUID().uuidString)-\(filename)")
    }
}
