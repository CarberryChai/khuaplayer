import Foundation
import Observation

@MainActor
@Observable
final class ServerStore {
    private(set) var servers: [SavedServer] = []

    @ObservationIgnored private let storageURL: URL
    @ObservationIgnored private let credentialStore: ServerCredentialStoring

    init(
        storageURL: URL? = nil,
        credentialStore: ServerCredentialStoring = KeychainServerCredentialStore()
    ) {
        if let storageURL {
            self.storageURL = storageURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.storageURL = appSupport.appendingPathComponent("KhuaMobile/servers.json")
        }
        self.credentialStore = credentialStore
        load()
    }

    func load() {
        guard let data = try? Data(contentsOf: storageURL),
              let decoded = try? JSONDecoder().decode([SavedServer].self, from: data)
        else {
            servers = []
            return
        }
        servers = decoded
    }

    func save(_ server: SavedServer, credentials: ServerCredentials) {
        var normalized = server
        normalized.host = normalized.host.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.name = normalized.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.name.isEmpty {
            normalized.name = normalized.host
        }
        normalized.username = credentials.username.trimmingCharacters(in: .whitespaces)

        if let idx = servers.firstIndex(where: { $0.id == normalized.id }) {
            servers[idx] = normalized
        } else {
            servers.append(normalized)
        }
        try? credentialStore.save(credentials, forServerID: normalized.id)
        persist()
    }

    func credentials(for server: SavedServer) -> ServerCredentials {
        var creds = credentialStore.load(forServerID: server.id)
        if creds.username.isEmpty && !server.username.isEmpty {
            creds.username = server.username
        }
        return creds
    }

    func delete(_ server: SavedServer) {
        servers.removeAll { $0.id == server.id }
        credentialStore.delete(forServerID: server.id)
        persist()
    }

    private func persist() {
        let dir = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(servers) else { return }
        try? data.write(to: storageURL, options: .atomic)
    }

    /// Parses user-entered hostnames or full URLs (`smb://host:445/path`, `https://host:8443/dav`).
    static func normalizeConnectionInput(
        _ raw: String,
        fallbackProtocol: ServerProtocol
    ) -> (serverProtocol: ServerProtocol, host: String, port: Int?, useTLS: Bool, basePath: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("://"), let comps = URLComponents(string: trimmed), let host = comps.host, !host.isEmpty else {
            return (fallbackProtocol, trimmed, nil, fallbackProtocol == .webdav, "/")
        }
        let scheme = (comps.scheme ?? "").lowercased()
        let proto: ServerProtocol = (scheme == "smb" || scheme == "cifs") ? .smb : .webdav
        let useTLS = scheme == "https" || scheme == "webdavs"
        let path = comps.path.isEmpty ? "/" : comps.path
        return (proto, host, comps.port, useTLS, path)
    }
}
