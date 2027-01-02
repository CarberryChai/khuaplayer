import UIKit

enum MediaTestFixtures {
    static func makeTempDirectory(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @MainActor
    static func pngData(
        size: CGSize = CGSize(width: 64, height: 64),
        color: UIColor = .systemRed
    ) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        return image.pngData() ?? Data()
    }

    @MainActor
    static func jpegData(
        size: CGSize = CGSize(width: 64, height: 64),
        color: UIColor = .systemRed
    ) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        return image.jpegData(compressionQuality: 0.9) ?? Data()
    }

    @MainActor
    static func writePNG(
        to url: URL,
        size: CGSize = CGSize(width: 64, height: 64),
        color: UIColor = .systemRed
    ) throws {
        try pngData(size: size, color: color).write(to: url)
    }

    /// Minimal ISO Base Media (MP4/MOV) header followed by filler bytes.
    static func minimalISOMediaData(size: Int = 256, fill: UInt8 = 0xAB) -> Data {
        var data = Data([0x00, 0x00, 0x00, 0x18])
        data.append(Data("ftypisom".utf8))
        data.append(Data([0x00, 0x00, 0x02, 0x00]))
        data.append(Data("iso2mp41".utf8))
        if data.count < size {
            data.append(Data(repeating: fill, count: size - data.count))
        }
        return data
    }

    static func writeMinimalVideo(to url: URL, size: Int = 256) throws {
        try minimalISOMediaData(size: size).write(to: url)
    }
}
