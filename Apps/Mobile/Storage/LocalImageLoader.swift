import Darwin
import ImageIO
import UIKit

enum LocalImageLoader {
    static let thumbnailMaxPixelSize: CGFloat = 400
    static let fullImageMaxPixelSize: CGFloat = 3072

    private static let cache = ThumbnailCache()

    private static let observersRegistered: Bool = {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            UIApplication.didReceiveMemoryWarningNotification,
            UIApplication.didEnterBackgroundNotification,
            UIApplication.protectedDataWillBecomeUnavailableNotification
        ]
        for name in names {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                cache.removeAll()
            }
        }
        return true
    }()

    private static func ensureObserversRegistered() {
        _ = observersRegistered
    }

    static func cachedThumbnail(for url: URL) -> UIImage? {
        ensureObserversRegistered()
        guard let fingerprint = ImageFileFingerprint.current(for: url) else {
            cache.invalidate(url)
            return nil
        }
        return cache.image(for: url, fingerprint: fingerprint)
    }

    static func removeCachedThumbnail(for url: URL) {
        cache.invalidate(url)
    }

    static func clearCache() {
        cache.removeAll()
    }

    static func thumbnail(for url: URL) async -> UIImage? {
        ensureObserversRegistered()
        guard !Task.isCancelled else { return nil }
        guard let fingerprint = ImageFileFingerprint.current(for: url) else { return nil }
        if let cached = cache.image(for: url, fingerprint: fingerprint) {
            return cached
        }

        let generation = cache.generation(for: url)
        guard let image = await decode(
            url: url,
            maxPixelSize: thumbnailMaxPixelSize,
            useEmbeddedThumbnailIfAvailable: true
        ), !Task.isCancelled else {
            return nil
        }

        guard let currentFingerprint = ImageFileFingerprint.current(for: url),
              currentFingerprint == fingerprint
        else {
            return nil
        }
        guard cache.store(image, for: url, fingerprint: fingerprint, generation: generation) else {
            return nil
        }
        return image
    }

    static func fullImage(for url: URL) async -> UIImage? {
        ensureObserversRegistered()
        guard !Task.isCancelled else { return nil }
        guard let image = await decode(
            url: url,
            maxPixelSize: fullImageMaxPixelSize,
            useEmbeddedThumbnailIfAvailable: false
        ), !Task.isCancelled else {
            return nil
        }
        return image
    }

    private static func decode(
        url: URL,
        maxPixelSize: CGFloat,
        useEmbeddedThumbnailIfAvailable: Bool
    ) async -> UIImage? {
        if Task.isCancelled { return nil }
        let task = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return SendableImage(image: nil) }
            let image = decodeSync(
                url: url,
                maxPixelSize: maxPixelSize,
                useEmbeddedThumbnailIfAvailable: useEmbeddedThumbnailIfAvailable
            )
            guard !Task.isCancelled else { return SendableImage(image: nil) }
            return SendableImage(image: image)
        }
        let box = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard !Task.isCancelled else { return nil }
        return box.image
    }

    private static func decodeSync(
        url: URL,
        maxPixelSize: CGFloat,
        useEmbeddedThumbnailIfAvailable: Bool
    ) -> UIImage? {
        guard !Task.isCancelled else { return nil }
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }

        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
            return nil
        }

        var pixelSize = maxPixelSize
        if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
            let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
            let longestSide = max(width, height)
            if longestSide > 0 {
                pixelSize = min(maxPixelSize, CGFloat(longestSide))
            }
        }

        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixelSize
        ]
        if useEmbeddedThumbnailIfAvailable {
            options[kCGImageSourceCreateThumbnailFromImageIfAbsent] = true
        } else {
            options[kCGImageSourceCreateThumbnailFromImageAlways] = true
        }

        guard !Task.isCancelled else { return nil }
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        guard !Task.isCancelled else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

private struct SendableImage: @unchecked Sendable {
    let image: UIImage?
}

/// Stable identity for a specific version of a file on disk.
///
/// Deletion and re-import of the same vault path produces a new inode and/or modification time,
/// so cached thumbnails keyed by this fingerprint can never leak old image content into a new file.
struct ImageFileFingerprint: Equatable, Hashable, Sendable {
    let size: Int64
    let modificationSeconds: Int64
    let modificationNanoseconds: Int64
    let inode: UInt64

    static func current(for url: URL) -> ImageFileFingerprint? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return ImageFileFingerprint(
            size: Int64(info.st_size),
            modificationSeconds: Int64(info.st_mtimespec.tv_sec),
            modificationNanoseconds: Int64(info.st_mtimespec.tv_nsec),
            inode: UInt64(info.st_ino)
        )
    }
}

struct CacheGeneration: Equatable, Sendable {
    let global: UInt64
    let path: UInt64
}

final class ThumbnailCache: @unchecked Sendable {
    private let cache = NSCache<NSString, UIImage>()
    private let lock = NSLock()
    private var keysByPath: [String: Set<String>] = [:]
    private var pathGenerations: [String: UInt64] = [:]
    private var globalGeneration: UInt64 = 0

    init() {
        cache.totalCostLimit = 64 * 1024 * 1024
        cache.countLimit = 512
    }

    func generation(for url: URL) -> CacheGeneration {
        let path = pathKey(for: url)
        lock.lock()
        defer { lock.unlock() }
        return CacheGeneration(global: globalGeneration, path: pathGenerations[path] ?? 0)
    }

    func image(for url: URL, fingerprint: ImageFileFingerprint) -> UIImage? {
        let path = pathKey(for: url)
        let key = cacheKey(for: url, fingerprint: fingerprint)
        lock.lock()
        defer { lock.unlock() }
        if let image = cache.object(forKey: key as NSString) {
            return image
        }
        // The file version changed (or was deleted): drop any older versions for this path.
        let staleKeys = keysByPath.removeValue(forKey: path) ?? []
        for staleKey in staleKeys {
            cache.removeObject(forKey: staleKey as NSString)
        }
        return nil
    }

    @discardableResult
    func store(
        _ image: UIImage,
        for url: URL,
        fingerprint: ImageFileFingerprint,
        generation: CacheGeneration
    ) -> Bool {
        let path = pathKey(for: url)
        let key = cacheKey(for: url, fingerprint: fingerprint)

        lock.lock()
        let current = CacheGeneration(global: globalGeneration, path: pathGenerations[path] ?? 0)
        guard current == generation else {
            lock.unlock()
            return false
        }
        let staleKeys = keysByPath[path] ?? []
        keysByPath[path] = [key]
        cache.setObject(image, forKey: key as NSString, cost: cost(of: image))
        lock.unlock()

        for staleKey in staleKeys where staleKey != key {
            cache.removeObject(forKey: staleKey as NSString)
        }
        return true
    }

    func invalidate(_ url: URL) {
        let path = pathKey(for: url)
        lock.lock()
        pathGenerations[path, default: 0] &+= 1
        let staleKeys = keysByPath.removeValue(forKey: path) ?? []
        lock.unlock()

        for key in staleKeys {
            cache.removeObject(forKey: key as NSString)
        }
    }

    func removeAll() {
        lock.lock()
        globalGeneration &+= 1
        keysByPath.removeAll()
        cache.removeAllObjects()
        lock.unlock()
    }

    private func pathKey(for url: URL) -> String {
        url.standardizedFileURL.path
    }

    private func cacheKey(for url: URL, fingerprint: ImageFileFingerprint) -> String {
        let path = pathKey(for: url)
        return "\(path)|\(fingerprint.inode)|\(fingerprint.size)|\(fingerprint.modificationSeconds).\(fingerprint.modificationNanoseconds)"
    }

    private func cost(of image: UIImage) -> Int {
        if let cgImage = image.cgImage {
            return cgImage.bytesPerRow * cgImage.height
        }
        return Int(image.size.width * image.size.height * image.scale * image.scale * 4)
    }
}
