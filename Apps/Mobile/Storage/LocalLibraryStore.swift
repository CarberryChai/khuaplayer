import Foundation
import Observation
import UniformTypeIdentifiers

enum LocalMediaKind: Sendable, Hashable {
    case video
    case image

    static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "jpe", "jfif", "pjpeg", "pjp",
        "png", "heic", "heif", "heics", "gif", "webp", "bmp",
        "tif", "tiff", "avif", "dng", "jp2", "ico",
        "cr2", "cr3", "nef", "arw", "orf", "rw2", "raf", "pef", "srw"
    ]

    init?(pathExtension: String) {
        let ext = pathExtension.lowercased()
        if MediaFileTypes.supportedExtensions.contains(ext) {
            self = .video
        } else if Self.imageExtensions.contains(ext) {
            self = .image
        } else if let type = UTType(filenameExtension: ext), type.conforms(to: .image) {
            self = .image
        } else {
            return nil
        }
    }
}

enum LocalLibraryError: LocalizedError, Equatable, Sendable {
    case unsupportedFileType(String)
    case unexpectedMediaKind(expected: LocalMediaKind, actual: LocalMediaKind)
    case filenameMismatch(preferredExtension: String, sourceExtension: String)
    case invalidMediaContent(LocalMediaKind)
    case invalidFilename(String)
    case notRegularFile
    case itemNotFound(String)
    case outsideVault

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
        case .filenameMismatch(let preferredExtension, let sourceExtension):
            return "文件名扩展名（.\(preferredExtension)）与源文件扩展名（.\(sourceExtension)）不一致。"
        case .invalidMediaContent(let kind):
            switch kind {
            case .image:
                return "文件内容不是有效的图片。"
            case .video:
                return "文件内容不是有效的视频或音频。"
            }
        case .invalidFilename(let name):
            return "不支持的文件名（\(name)）。"
        case .notRegularFile:
            return "只能导入普通文件，不能导入文件夹或符号链接。"
        case .itemNotFound(let name):
            return "导入后未能在私密库中找到文件（\(name)）。"
        case .outsideVault:
            return "无法删除私密库之外的文件。"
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

private struct VaultSnapshot: Sendable {
    let items: [LocalMediaItem]
    let videoItems: [LocalMediaItem]
    let imageItems: [LocalMediaItem]
    let storageFootprint: VaultStorageFootprint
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
    @ObservationIgnored private var stateGeneration: UInt64 = 0

    init(vaultURL: URL? = nil, stagingURL: URL? = nil, scanSynchronously: Bool = true) {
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
        if scanSynchronously {
            refresh()
        }
    }

    func refresh() {
        apply(Self.scanVault(at: vaultURL))
    }

    /// Scans the vault off the main actor and applies the result only when no local mutation
    /// happened while the scan was in flight.
    func refreshInBackground() async {
        let vaultURL = self.vaultURL
        let startGeneration = stateGeneration
        let snapshot = await Task.detached(priority: .userInitiated) {
            Self.scanVault(at: vaultURL)
        }.value
        guard !Task.isCancelled, stateGeneration == startGeneration else { return }
        apply(snapshot)
    }

    @discardableResult
    func ingestMove(
        from sourceURL: URL,
        preferredFilename: String? = nil,
        expectedKind: LocalMediaKind? = nil
    ) throws -> LocalMediaItem {
        try validateSourceFile(sourceURL)
        let safeName = try sanitizedFilename(
            preferredFilename: preferredFilename,
            fallbackURL: sourceURL,
            expectedKind: expectedKind
        )
        let kind = try validatedKind(for: safeName, expectedKind: expectedKind)
        try validateExtensionConsistency(sourceURL: sourceURL, preferredFilename: preferredFilename)
        try validateContent(at: sourceURL, kind: kind, filename: safeName)

        let fm = FileManager.default
        try fm.createDirectory(at: vaultURL, withIntermediateDirectories: true)
        Self.applyVaultProtection(to: vaultURL, isDirectory: true)

        let resolvedSrc = sourceURL.resolvingSymlinksInPath()
        let resolvedVault = vaultURL.resolvingSymlinksInPath()
        if resolvedSrc.deletingLastPathComponent() == resolvedVault,
           fm.fileExists(atPath: resolvedSrc.path) {
            Self.applyVaultProtection(to: resolvedSrc, isDirectory: false)
            if let existing = items.first(where: { $0.url.resolvingSymlinksInPath() == resolvedSrc }) {
                return existing
            }
            refresh()
            if let existing = items.first(where: { $0.url.resolvingSymlinksInPath() == resolvedSrc }) {
                return existing
            }
            throw LocalLibraryError.itemNotFound(safeName)
        }

        let destURL = uniqueDestinationURL(for: safeName)
        do {
            try fm.moveItem(at: sourceURL, to: destURL)
        } catch {
            do {
                try fm.copyItem(at: sourceURL, to: destURL)
            } catch {
                try? fm.removeItem(at: destURL)
                throw error
            }
            try? fm.removeItem(at: sourceURL)
        }

        if !Self.applyVaultProtection(to: destURL, isDirectory: false) {
            lastError = "无法为导入文件设置保护属性。"
        }
        return try registerImportedItem(at: destURL, kind: kind)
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

        try validateSourceFile(sourceURL)
        let safeName = try sanitizedFilename(
            preferredFilename: preferredFilename,
            fallbackURL: sourceURL,
            expectedKind: expectedKind
        )
        let kind = try validatedKind(for: safeName, expectedKind: expectedKind)
        try validateExtensionConsistency(sourceURL: sourceURL, preferredFilename: preferredFilename)
        try validateContent(at: sourceURL, kind: kind, filename: safeName)

        let fm = FileManager.default
        try fm.createDirectory(at: vaultURL, withIntermediateDirectories: true)
        Self.applyVaultProtection(to: vaultURL, isDirectory: true)

        let resolvedSrc = sourceURL.resolvingSymlinksInPath()
        let resolvedVault = vaultURL.resolvingSymlinksInPath()
        if resolvedSrc.deletingLastPathComponent() == resolvedVault,
           fm.fileExists(atPath: resolvedSrc.path) {
            Self.applyVaultProtection(to: resolvedSrc, isDirectory: false)
            if let existing = items.first(where: { $0.url.resolvingSymlinksInPath() == resolvedSrc }) {
                return existing
            }
            refresh()
            if let existing = items.first(where: { $0.url.resolvingSymlinksInPath() == resolvedSrc }) {
                return existing
            }
            throw LocalLibraryError.itemNotFound(safeName)
        }

        let destURL = uniqueDestinationURL(for: safeName)
        if resolvedSrc != destURL.resolvingSymlinksInPath() {
            do {
                try fm.copyItem(at: sourceURL, to: destURL)
            } catch {
                try? fm.removeItem(at: destURL)
                throw error
            }
        }
        if !Self.applyVaultProtection(to: destURL, isDirectory: false) {
            lastError = "无法为导入文件设置保护属性。"
        }

        if let docsDir = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            let inboxPath = docsDir.appendingPathComponent("Inbox", isDirectory: true).resolvingSymlinksInPath().path
            if resolvedSrc.path.hasPrefix(inboxPath + "/") {
                try? fm.removeItem(at: sourceURL)
            }
        }

        return try registerImportedItem(at: destURL, kind: kind)
    }

    @discardableResult
    func delete(_ item: LocalMediaItem) -> Bool {
        guard isContainedInVault(item.url) else {
            lastError = LocalLibraryError.outsideVault.localizedDescription
            return false
        }

        LocalImageLoader.removeCachedThumbnail(for: item.url)
        do {
            try FileManager.default.removeItem(at: item.url)
        } catch {
            lastError = error.localizedDescription
            return false
        }

        lastError = nil
        if let existing = items.first(where: { $0.id == item.id }) {
            removeItemFromState(existing)
        } else {
            stateGeneration &+= 1
        }
        return true
    }

    @discardableResult
    static func applyVaultProtection(to url: URL, isDirectory: Bool) -> Bool {
        var mutableURL = url
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var succeeded = true
        do {
            try mutableURL.setResourceValues(resourceValues)
        } catch {
            succeeded = false
        }

        #if !targetEnvironment(simulator)
        do {
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.complete],
                ofItemAtPath: url.path
            )
        } catch {
            succeeded = false
        }
        #else
        if !isDirectory {
            do {
                try FileManager.default.setAttributes(
                    [.protectionKey: FileProtectionType.complete],
                    ofItemAtPath: url.path
                )
            } catch {
                succeeded = false
            }
        }
        #endif
        return succeeded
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

    private func sanitizedFilename(
        preferredFilename: String?,
        fallbackURL: URL,
        expectedKind: LocalMediaKind?
    ) throws -> String {
        let preferred = preferredFilename?.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = (preferred?.isEmpty == false ? preferred! : fallbackURL.lastPathComponent)
        let leaf = (raw as NSString).lastPathComponent
        if leaf.isEmpty {
            return fallbackFilename(for: fallbackURL, expectedKind: expectedKind)
        }
        if leaf == "." || leaf == ".." || leaf == "/" || leaf.hasPrefix(".") {
            throw LocalLibraryError.invalidFilename(leaf)
        }
        return leaf
    }

    private func fallbackFilename(for url: URL, expectedKind: LocalMediaKind?) -> String {
        let sourceExt = url.pathExtension.lowercased()
        let inferredKind = expectedKind ?? LocalMediaKind(pathExtension: sourceExt)
        let ext = sourceExt.isEmpty ? (inferredKind == .image ? "jpg" : "mp4") : sourceExt
        let prefix = inferredKind == .image ? "photo" : "video"
        return "\(prefix)-\(Int(Date().timeIntervalSince1970)).\(ext)"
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

    private func validateSourceFile(_ url: URL) throws {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw LocalLibraryError.notRegularFile
        }
        guard let attributes = try? fm.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType,
              type == .typeRegular
        else {
            throw LocalLibraryError.notRegularFile
        }
    }

    private func validateExtensionConsistency(sourceURL: URL, preferredFilename: String?) throws {
        let preferred = preferredFilename?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let preferred, !preferred.isEmpty else { return }
        let preferredLeaf = (preferred as NSString).lastPathComponent
        let sourceExt = sourceURL.pathExtension.lowercased()
        let preferredExt = (preferredLeaf as NSString).pathExtension.lowercased()
        guard !sourceExt.isEmpty, sourceExt == preferredExt else {
            throw LocalLibraryError.filenameMismatch(
                preferredExtension: preferredExt,
                sourceExtension: sourceExt
            )
        }
    }

    private func validateContent(at url: URL, kind: LocalMediaKind, filename: String) throws {
        let ext = (filename as NSString).pathExtension.lowercased()
        let isValid: Bool
        switch kind {
        case .image:
            isValid = MediaContentValidator.isValidImage(at: url)
        case .video:
            isValid = MediaContentValidator.isValidVideoOrAudio(at: url, fileExtension: ext)
        }
        guard isValid else {
            throw LocalLibraryError.invalidMediaContent(kind)
        }
    }

    private func registerImportedItem(at url: URL, kind: LocalMediaKind) throws -> LocalMediaItem {
        let keys: Set<URLResourceKey> = [
            .fileSizeKey,
            .fileAllocatedSizeKey,
            .totalFileAllocatedSizeKey,
            .contentModificationDateKey
        ]
        guard let values = try? url.resourceValues(forKeys: keys) else {
            throw LocalLibraryError.itemNotFound(url.lastPathComponent)
        }
        let logical = Int64(values.fileSize ?? 0)
        let allocated = Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0)
        let item = LocalMediaItem(
            id: url,
            url: url,
            name: url.lastPathComponent,
            size: logical,
            allocatedSize: allocated,
            modifiedDate: values.contentModificationDate,
            kind: kind
        )
        insertItemIntoState(item)
        return item
    }

    private func insertItemIntoState(_ item: LocalMediaItem) {
        if let existing = items.first(where: { $0.id == item.id }) {
            removeItemFromState(existing)
        }
        stateGeneration &+= 1
        Self.insertSorted(item, into: &items)
        switch item.kind {
        case .video:
            Self.insertSorted(item, into: &videoItems)
        case .image:
            Self.insertSorted(item, into: &imageItems)
        }
        storageFootprint = VaultStorageFootprint(
            videoCount: videoItems.count,
            imageCount: imageItems.count,
            totalAllocatedBytes: storageFootprint.totalAllocatedBytes + item.allocatedSize,
            totalLogicalBytes: storageFootprint.totalLogicalBytes + item.size
        )
    }

    private func removeItemFromState(_ item: LocalMediaItem) {
        stateGeneration &+= 1
        items.removeAll { $0.id == item.id }
        videoItems.removeAll { $0.id == item.id }
        imageItems.removeAll { $0.id == item.id }
        storageFootprint = VaultStorageFootprint(
            videoCount: videoItems.count,
            imageCount: imageItems.count,
            totalAllocatedBytes: max(0, storageFootprint.totalAllocatedBytes - item.allocatedSize),
            totalLogicalBytes: max(0, storageFootprint.totalLogicalBytes - item.size)
        )
    }

    private func apply(_ snapshot: VaultSnapshot) {
        stateGeneration &+= 1
        items = snapshot.items
        videoItems = snapshot.videoItems
        imageItems = snapshot.imageItems
        storageFootprint = snapshot.storageFootprint
    }

    private func isContainedInVault(_ url: URL) -> Bool {
        let vaultPath = vaultURL.resolvingSymlinksInPath().standardizedFileURL.path
        let targetPath = url.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = vaultPath.hasSuffix("/") ? vaultPath : vaultPath + "/"
        return targetPath.hasPrefix(prefix)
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

    private static func insertSorted(_ item: LocalMediaItem, into array: inout [LocalMediaItem]) {
        let index = array.firstIndex { item.name.localizedStandardCompare($0.name) == .orderedAscending }
            ?? array.endIndex
        array.insert(item, at: index)
    }

    private nonisolated static func scanVault(at vaultURL: URL) -> VaultSnapshot {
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
            return VaultSnapshot(
                items: [],
                videoItems: [],
                imageItems: [],
                storageFootprint: VaultStorageFootprint(
                    videoCount: 0,
                    imageCount: 0,
                    totalAllocatedBytes: 0,
                    totalLogicalBytes: 0
                )
            )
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
        return VaultSnapshot(
            items: loaded,
            videoItems: videos,
            imageItems: images,
            storageFootprint: VaultStorageFootprint(
                videoCount: videos.count,
                imageCount: images.count,
                totalAllocatedBytes: totalAllocated,
                totalLogicalBytes: totalLogical
            )
        )
    }
}
