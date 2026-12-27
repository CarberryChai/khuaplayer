import Foundation
import Observation

enum LocalMediaKind: Sendable, Hashable {
    case video
    case image

    static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "heics", "gif", "webp", "bmp", "tif", "tiff", "avif", "dng", "jp2"
    ]

    init?(pathExtension: String) {
        let ext = pathExtension.lowercased()
        if MediaFileTypes.supportedExtensions.contains(ext) {
            self = .video
        } else if Self.imageExtensions.contains(ext) {
            self = .image
        } else {
            return nil
        }
    }
}

enum LocalLibraryError: LocalizedError, Equatable, Sendable {
    case unsupportedFileType(String)
    case unexpectedMediaKind(expected: LocalMediaKind, actual: LocalMediaKind)

    var errorDescription: String? {
        switch self {
        case .unsupportedFileType(let ext):
            let label = ext.isEmpty ? "无扩展名" : ".\(ext)"
            return "不支持的媒体格式（\(label)）。"
        case .unexpectedMediaKind(let expected, _):
            switch expected {
            case .video:
                return "当前入口仅支持导入视频或音频文件。"
            case .image:
                return "当前入口仅支持导入图片文件。"
            }
        }
    }
}

struct LocalMediaItem: Identifiable, Hashable, Sendable {
    let id: URL
    let url: URL
    let name: String
    let size: Int64
    let allocatedSize: Int64
    let modifiedDate: Date?
    let kind: LocalMediaKind
}

struct VaultStorageFootprint: Equatable, Sendable {
    let videoCount: Int
    let imageCount: Int
    let totalAllocatedBytes: Int64
    let totalLogicalBytes: Int64
}

@MainActor
@Observable
final class LocalLibraryStore {
    static var defaultBaseURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport.appendingPathComponent("KhuaMobile", isDirectory: true)
    }

    static var defaultVaultURL: URL {
        defaultBaseURL.appendingPathComponent("Vault", isDirectory: true)
    }

    static var defaultStagingURL: URL {
        defaultBaseURL.appendingPathComponent("Staging", isDirectory: true)
    }

    private(set) var items: [LocalMediaItem] = []
    private(set) var videoItems: [LocalMediaItem] = []
    private(set) var imageItems: [LocalMediaItem] = []
    private(set) var storageFootprint = VaultStorageFootprint(
        videoCount: 0,
        imageCount: 0,
        totalAllocatedBytes: 0,
        totalLogicalBytes: 0
    )
    private(set) var lastError: String?

    @ObservationIgnored let vaultURL: URL
    @ObservationIgnored let stagingURL: URL

    init(vaultURL: URL? = nil, stagingURL: URL? = nil) {
        if let vaultURL {
            self.vaultURL = vaultURL
            self.stagingURL = stagingURL
                ?? vaultURL.deletingLastPathComponent().appendingPathComponent("Staging", isDirectory: true)
        } else {
            self.vaultURL = Self.defaultVaultURL
            self.stagingURL = stagingURL ?? Self.defaultStagingURL
        }

        let fm = FileManager.default
        try? fm.createDirectory(at: self.vaultURL, withIntermediateDirectories: true)
        try? fm.createDirectory(at: self.stagingURL, withIntermediateDirectories: true)
        Self.applyVaultProtection(to: self.vaultURL, isDirectory: true)
        Self.applyVaultProtection(to: self.stagingURL, isDirectory: true)
        cleanupStagingDirectory()
        refresh()
    }

    func refresh() {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [
            .isRegularFileKey,
            .fileSizeKey,
            .fileAllocatedSizeKey,
            .totalFileAllocatedSizeKey,
            .contentModificationDateKey
        ]
        guard let urls = try? fm.contentsOfDirectory(
            at: vaultURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            items = []
            videoItems = []
            imageItems = []
            storageFootprint = VaultStorageFootprint(
                videoCount: 0,
                imageCount: 0,
                totalAllocatedBytes: 0,
                totalLogicalBytes: 0
            )
            return
        }

        var loaded: [LocalMediaItem] = []
        var videos: [LocalMediaItem] = []
        var images: [LocalMediaItem] = []
        var totalAllocated: Int64 = 0
        var totalLogical: Int64 = 0

        for url in urls {
            guard let vals = try? url.resourceValues(forKeys: Set(keys)),
                  vals.isRegularFile == true
            else { continue }
            guard let kind = LocalMediaKind(pathExtension: url.pathExtension) else { continue }
            let logical = Int64(vals.fileSize ?? 0)
            let allocated = Int64(vals.totalFileAllocatedSize ?? vals.fileAllocatedSize ?? vals.fileSize ?? 0)
            totalLogical += logical
            totalAllocated += allocated
            let item = LocalMediaItem(
                id: url,
                url: url,
                name: url.lastPathComponent,
                size: logical,
                allocatedSize: allocated,
                modifiedDate: vals.contentModificationDate,
                kind: kind
            )
            loaded.append(item)
            switch kind {
            case .video:
                videos.append(item)
            case .image:
                images.append(item)
            }
        }

        let byName: (LocalMediaItem, LocalMediaItem) -> Bool = {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        loaded.sort(by: byName)
        videos.sort(by: byName)
        images.sort(by: byName)
        items = loaded
        videoItems = videos
        imageItems = images
        storageFootprint = VaultStorageFootprint(
            videoCount: videos.count,
            imageCount: images.count,
            totalAllocatedBytes: totalAllocated,
            totalLogicalBytes: totalLogical
        )
    }

    @discardableResult
    func ingestMove(
        from sourceURL: URL,
        preferredFilename: String? = nil,
        expectedKind: LocalMediaKind? = nil
    ) throws -> LocalMediaItem {
        let fm = FileManager.default
        try fm.createDirectory(at: vaultURL, withIntermediateDirectories: true)
        Self.applyVaultProtection(to: vaultURL, isDirectory: true)

        let safeName = sanitizedFilename(preferredFilename: preferredFilename, fallbackURL: sourceURL)
        let kind = try validatedKind(for: safeName, expectedKind: expectedKind)
        let resolvedSrc = sourceURL.resolvingSymlinksInPath()
        let resolvedVault = vaultURL.resolvingSymlinksInPath()
        if resolvedSrc.deletingLastPathComponent() == resolvedVault,
           fm.fileExists(atPath: resolvedSrc.path) {
            Self.applyVaultProtection(to: resolvedSrc, isDirectory: false)
            refresh()
            if let existing = items.first(where: { $0.url.resolvingSymlinksInPath() == resolvedSrc }) {
                return existing
            }
        }

        let destURL = uniqueDestinationURL(for: safeName)
        do {
            try fm.moveItem(at: sourceURL, to: destURL)
        } catch {
            try fm.copyItem(at: sourceURL, to: destURL)
            try? fm.removeItem(at: sourceURL)
        }

        Self.applyVaultProtection(to: destURL, isDirectory: false)
        refresh()
        return resolvedItem(at: destURL, fallbackKind: kind)
    }

    @discardableResult
    func importCopy(
        from sourceURL: URL,
        preferredFilename: String? = nil,
        expectedKind: LocalMediaKind? = nil
    ) throws -> LocalMediaItem {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        let safeName = sanitizedFilename(preferredFilename: preferredFilename, fallbackURL: sourceURL)
        let kind = try validatedKind(for: safeName, expectedKind: expectedKind)

        let fm = FileManager.default
        try fm.createDirectory(at: vaultURL, withIntermediateDirectories: true)
        Self.applyVaultProtection(to: vaultURL, isDirectory: true)

        let resolvedSrc = sourceURL.resolvingSymlinksInPath()
        let resolvedVault = vaultURL.resolvingSymlinksInPath()
        if resolvedSrc.deletingLastPathComponent() == resolvedVault,
           fm.fileExists(atPath: resolvedSrc.path) {
            Self.applyVaultProtection(to: resolvedSrc, isDirectory: false)
            refresh()
            if let existing = items.first(where: { $0.url.resolvingSymlinksInPath() == resolvedSrc }) {
                return existing
            }
        }

        let destURL = uniqueDestinationURL(for: safeName)

        if resolvedSrc != destURL.resolvingSymlinksInPath() {
            try fm.copyItem(at: sourceURL, to: destURL)
        }
        Self.applyVaultProtection(to: destURL, isDirectory: false)

        if let docsDir = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            let inboxPath = docsDir.appendingPathComponent("Inbox", isDirectory: true).resolvingSymlinksInPath().path
            if resolvedSrc.path.hasPrefix(inboxPath + "/") {
                try? fm.removeItem(at: sourceURL)
            }
        }

        refresh()
        return resolvedItem(at: destURL, fallbackKind: kind)
    }

    func delete(_ item: LocalMediaItem) {
        do {
            try FileManager.default.removeItem(at: item.url)
            LocalImageLoader.removeCachedThumbnail(for: item.url)
            lastError = nil
            refresh()
        } catch {
            lastError = error.localizedDescription
        }
    }

    static func applyVaultProtection(to url: URL, isDirectory: Bool) {
        var mutableURL = url
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(resourceValues)

        #if !targetEnvironment(simulator)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.complete],
            ofItemAtPath: url.path
        )
        #else
        if !isDirectory {
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.complete],
                ofItemAtPath: url.path
            )
        }
        #endif
    }

    private func cleanupStagingDirectory() {
        let fm = FileManager.default
        guard let stale = try? fm.contentsOfDirectory(at: stagingURL, includingPropertiesForKeys: nil) else {
            return
        }
        for url in stale {
            try? fm.removeItem(at: url)
        }
    }

    private func sanitizedFilename(preferredFilename: String?, fallbackURL: URL) -> String {
        let raw = (preferredFilename?.isEmpty == false ? preferredFilename! : fallbackURL.lastPathComponent)
        let leaf = URL(fileURLWithPath: raw).lastPathComponent
        if leaf.isEmpty || leaf == "." || leaf == ".." || leaf == "/" {
            return "video-\(Int(Date().timeIntervalSince1970)).mp4"
        }
        return leaf
    }

    private func validatedKind(for filename: String, expectedKind: LocalMediaKind?) throws -> LocalMediaKind {
        let ext = (filename as NSString).pathExtension.lowercased()
        guard let kind = LocalMediaKind(pathExtension: ext) else {
            throw LocalLibraryError.unsupportedFileType(ext)
        }
        if let expectedKind, kind != expectedKind {
            throw LocalLibraryError.unexpectedMediaKind(expected: expectedKind, actual: kind)
        }
        return kind
    }

    private func resolvedItem(at destURL: URL, fallbackKind: LocalMediaKind) -> LocalMediaItem {
        if let match = items.first(where: { $0.url.standardizedFileURL == destURL.standardizedFileURL }) {
            return match
        }
        let vals = try? destURL.resourceValues(forKeys: [.fileSizeKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
        let logical = Int64(vals?.fileSize ?? 0)
        let allocated = Int64(vals?.totalFileAllocatedSize ?? vals?.fileAllocatedSize ?? vals?.fileSize ?? 0)
        return LocalMediaItem(
            id: destURL,
            url: destURL,
            name: destURL.lastPathComponent,
            size: logical,
            allocatedSize: allocated,
            modifiedDate: Date(),
            kind: LocalMediaKind(pathExtension: destURL.pathExtension) ?? fallbackKind
        )
    }

    private func uniqueDestinationURL(for filename: String) -> URL {
        let fm = FileManager.default
        let candidate = vaultURL.appendingPathComponent(filename)
        if !fm.fileExists(atPath: candidate.path) {
            return candidate
        }
        let base = (filename as NSString).deletingPathExtension
        let ext = (filename as NSString).pathExtension
        for n in 1...999 {
            let suffixed = ext.isEmpty ? "\(base)-\(n)" : "\(base)-\(n).\(ext)"
            let next = vaultURL.appendingPathComponent(suffixed)
            if !fm.fileExists(atPath: next.path) {
                return next
            }
        }
        return vaultURL.appendingPathComponent("\(UUID().uuidString)-\(filename)")
    }
}
