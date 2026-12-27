import ImageIO
import UIKit

enum LocalImageLoader {
    static let thumbnailMaxPixelSize: CGFloat = 400
    static let fullImageMaxPixelSize: CGFloat = 4096

    private static let cache = ThumbnailCache()

    static func cachedThumbnail(for url: URL) -> UIImage? {
        cache.image(for: url)
    }

    static func removeCachedThumbnail(for url: URL) {
        cache.remove(for: url)
    }

    static func clearCache() {
        cache.removeAll()
    }

    static func thumbnail(for url: URL) async -> UIImage? {
        if let cached = cache.image(for: url) {
            return cached
        }
        guard let image = await decode(url: url, maxPixelSize: thumbnailMaxPixelSize),
              !Task.isCancelled
        else {
            return nil
        }
        cache.store(image, for: url)
        return image
    }

    static func fullImage(for url: URL) async -> UIImage? {
        await decode(url: url, maxPixelSize: fullImageMaxPixelSize)
    }

    private static func decode(url: URL, maxPixelSize: CGFloat) async -> UIImage? {
        if Task.isCancelled { return nil }
        let task = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return SendableImage(image: nil) }
            return SendableImage(image: decodeSync(url: url, maxPixelSize: maxPixelSize))
        }
        let box = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        return box.image
    }

    private static func decodeSync(url: URL, maxPixelSize: CGFloat) -> UIImage? {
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

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixelSize
        ]
        guard !Task.isCancelled else { return nil }
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}

private struct SendableImage: @unchecked Sendable {
    let image: UIImage?
}

private final class ThumbnailCache: @unchecked Sendable {
    private let cache = NSCache<NSURL, UIImage>()

    init() {
        cache.totalCostLimit = 64 * 1024 * 1024
        cache.countLimit = 512
    }

    func image(for url: URL) -> UIImage? {
        cache.object(forKey: url as NSURL)
    }

    func store(_ image: UIImage, for url: URL) {
        let cost: Int
        if let cgImage = image.cgImage {
            cost = cgImage.bytesPerRow * cgImage.height
        } else {
            cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        }
        cache.setObject(image, forKey: url as NSURL, cost: cost)
    }

    func remove(for url: URL) {
        cache.removeObject(forKey: url as NSURL)
    }

    func removeAll() {
        cache.removeAllObjects()
    }
}
