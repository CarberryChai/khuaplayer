import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Content sniffing for media files entering the vault.
///
/// Extension/kind checks only describe what a file claims to be; these checks make sure the
/// bytes on disk actually match a supported media container before anything is moved or copied
/// into the vault.
enum MediaContentValidator {
    static func isValidImage(at url: URL) -> Bool {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let typeIdentifier = CGImageSourceGetType(source) as String?,
              let contentType = UTType(typeIdentifier),
              contentType.conforms(to: .image)
        else {
            return false
        }
        return true
    }

    static func isValidVideoOrAudio(at url: URL, fileExtension: String) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let header = (try? handle.read(upToCount: 512)) ?? Data()
        guard !header.isEmpty else { return false }

        switch fileExtension.lowercased() {
        case "mp4", "m4v", "m4a", "3gp":
            return isISOBaseMedia(header, allowedBoxTypes: ["ftyp"])
        case "mov":
            return isISOBaseMedia(
                header,
                allowedBoxTypes: ["ftyp", "moov", "mdat", "wide", "free", "skip", "pnot"]
            )
        case "mkv", "webm", "mka":
            return header.starts(with: [0x1A, 0x45, 0xDF, 0xA3])
        case "avi":
            return matchesASCII(header, offset: 0, "RIFF") && matchesASCII(header, offset: 8, "AVI ")
        case "flv":
            return matchesASCII(header, offset: 0, "FLV")
        case "ts", "mts", "m2ts":
            return isMPEGTransportStream(header)
        case "mpg", "mpeg", "vob":
            return header.starts(with: [0x00, 0x00, 0x01])
                && header.count >= 4
                && (header[header.startIndex + 3] == 0xBA || header[header.startIndex + 3] == 0xB3)
        case "ogv", "ogg", "opus":
            return matchesASCII(header, offset: 0, "OggS")
        case "wmv":
            return header.starts(with: [
                0x30, 0x26, 0xB2, 0x75, 0x8E, 0x66, 0xCF, 0x11,
                0xA6, 0xD9, 0x00, 0xAA, 0x00, 0x62, 0xCE, 0x6C
            ])
        case "rm", "rmvb":
            return matchesASCII(header, offset: 0, ".RMF")
        case "wav":
            return matchesASCII(header, offset: 0, "RIFF") && matchesASCII(header, offset: 8, "WAVE")
        case "flac":
            return matchesASCII(header, offset: 0, "fLaC") || matchesASCII(header, offset: 0, "ID3")
        case "mp3":
            return matchesASCII(header, offset: 0, "ID3") || isMPEGAudioFrame(header)
        case "aac":
            return matchesASCII(header, offset: 0, "ADIF") || isADTSFrame(header)
        case "ac3":
            return header.starts(with: [0x0B, 0x77])
        case "dts":
            return header.starts(with: [0x7F, 0xFE, 0x80, 0x01])
                || header.starts(with: [0xFE, 0x7F, 0x01, 0x80])
        default:
            return false
        }
    }

    private static func matchesASCII(_ data: Data, offset: Int, _ string: String) -> Bool {
        let bytes = Array(string.utf8)
        guard offset >= 0, data.count >= offset + bytes.count else { return false }
        let start = data.startIndex + offset
        return data[start..<(start + bytes.count)].elementsEqual(bytes)
    }

    private static func uint32BE(_ data: Data, offset: Int) -> UInt32? {
        guard data.count >= offset + 4 else { return nil }
        let start = data.startIndex + offset
        return data[start..<(start + 4)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    private static func isISOBaseMedia(_ header: Data, allowedBoxTypes: Set<String>) -> Bool {
        guard header.count >= 8, let boxSize = uint32BE(header, offset: 0) else { return false }
        let typeStart = header.startIndex + 4
        let boxType = String(decoding: header[typeStart..<(typeStart + 4)], as: UTF8.self)
        guard allowedBoxTypes.contains(boxType) else { return false }
        return boxSize == 0 || boxSize == 1 || boxSize >= 8
    }

    private static func isMPEGTransportStream(_ data: Data) -> Bool {
        if data[data.startIndex] == 0x47 {
            return data.count <= 188 || data[data.startIndex + 188] == 0x47
        }
        if data.count > 4, data[data.startIndex + 4] == 0x47 {
            return data.count <= 196 || data[data.startIndex + 196] == 0x47
        }
        return false
    }

    private static func isMPEGAudioFrame(_ data: Data) -> Bool {
        guard data.count >= 2 else { return false }
        return data[data.startIndex] == 0xFF
            && (data[data.startIndex + 1] & 0xE0) == 0xE0
    }

    private static func isADTSFrame(_ data: Data) -> Bool {
        guard data.count >= 2 else { return false }
        return data[data.startIndex] == 0xFF
            && (data[data.startIndex + 1] & 0xF6) == 0xF0
    }
}
