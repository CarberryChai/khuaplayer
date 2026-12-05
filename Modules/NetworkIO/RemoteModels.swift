import Foundation

enum ServerProtocol: String, Codable, CaseIterable, Identifiable, Sendable {
    case smb
    case webdav

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .smb: "SMB"
        case .webdav: "WebDAV"
        }
    }

    var defaultPort: Int {
        switch self {
        case .smb: 445
        case .webdav: 443
        }
    }
}

struct ServerCredentials: Codable, Hashable, Sendable {
    var username: String
    var password: String
    var domain: String

    init(username: String = "", password: String = "", domain: String = "") {
        self.username = username
        self.password = password
        self.domain = domain
    }

    var isGuest: Bool { username.trimmingCharacters(in: .whitespaces).isEmpty }

    var httpBasicHeaderValue: String? {
        guard !isGuest else { return nil }
        let raw = "\(username):\(password)"
        guard let data = raw.data(using: .utf8) else { return nil }
        return "Basic \(data.base64EncodedString())"
    }
}

struct SavedServer: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String
    var serverProtocol: ServerProtocol
    var host: String
    var port: Int?
    var useTLS: Bool
    var basePath: String
    var username: String

    init(
        id: UUID = UUID(),
        name: String,
        serverProtocol: ServerProtocol,
        host: String,
        port: Int? = nil,
        useTLS: Bool = false,
        basePath: String = "/",
        username: String = ""
    ) {
        self.id = id
        self.name = name
        self.serverProtocol = serverProtocol
        self.host = host
        self.port = port
        self.useTLS = useTLS
        self.basePath = basePath.isEmpty ? "/" : basePath
        self.username = username
    }

    var subtitle: String {
        switch serverProtocol {
        case .smb:
            let portSuffix = (port != nil && port != 445) ? ":\(port!)" : ""
            return "smb://\(host)\(portSuffix)"
        case .webdav:
            let scheme = useTLS ? "https" : "http"
            let defaultP = useTLS ? 443 : 80
            let portSuffix = (port != nil && port != defaultP) ? ":\(port!)" : ""
            let cleanedPath = basePath.hasPrefix("/") ? basePath : "/\(basePath)"
            return "\(scheme)://\(host)\(portSuffix)\(cleanedPath == "/" ? "" : cleanedPath)"
        }
    }

    var webDAVBaseURL: URL? {
        guard serverProtocol == .webdav else { return nil }
        var comps = URLComponents()
        comps.scheme = useTLS ? "https" : "http"
        comps.host = host
        if let port, port > 0 { comps.port = port }
        var normalized = basePath
        if !normalized.hasPrefix("/") { normalized = "/" + normalized }
        if !normalized.hasSuffix("/") { normalized += "/" }
        comps.path = normalized
        return comps.url
    }
}

struct RemoteEntry: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let path: String
    let share: String?
    let url: URL?
    let isDirectory: Bool
    let isShareRoot: Bool
    let size: Int64
    let modifiedDate: Date?

    var isMediaFile: Bool {
        guard !isDirectory && !isShareRoot else { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        return MediaFileTypes.supportedExtensions.contains(ext)
    }
}

enum MediaFileTypes {
    static let supportedExtensions: Set<String> = [
        "mp4", "m4v", "mov", "mkv", "webm", "avi", "ts", "m2ts", "mts",
        "flv", "wmv", "mpg", "mpeg", "vob", "3gp", "ogv", "rmvb", "rm",
        "m4a", "aac", "flac", "mp3", "wav", "opus", "ogg", "mka", "ac3", "dts"
    ]
}
