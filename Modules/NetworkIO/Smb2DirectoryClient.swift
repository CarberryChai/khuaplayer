import Foundation

struct Smb2DirectoryClient: Sendable {
    func listShares(server: SavedServer, credentials: ServerCredentials) async throws -> [RemoteEntry] {
        let host = server.host
        let port = UInt16(clamping: server.port ?? 445)
        return try await Task.detached(priority: .userInitiated) {
            let shares = try SPSmb2ClientBridge.listShares(
                onHost: host,
                port: port,
                username: credentials.username.isEmpty ? nil : credentials.username,
                password: credentials.password.isEmpty ? nil : credentials.password,
                domain: credentials.domain.isEmpty ? nil : credentials.domain
            )
            return shares.map { info in
                RemoteEntry(
                    id: "smb-share://\(host)/\(info.name)",
                    name: info.name,
                    path: "",
                    share: info.name,
                    url: nil,
                    isDirectory: true,
                    isShareRoot: true,
                    size: 0,
                    modifiedDate: nil
                )
            }
        }.value
    }

    func listDirectory(
        server: SavedServer,
        share: String,
        path: String,
        credentials: ServerCredentials
    ) async throws -> [RemoteEntry] {
        let host = server.host
        let port = UInt16(clamping: server.port ?? 445)
        let cleaned = Self.trimSlashes(path)
        return try await Task.detached(priority: .userInitiated) {
            let entries = try SPSmb2ClientBridge.listDirectory(
                onHost: host,
                port: port,
                share: share,
                path: cleaned,
                username: credentials.username.isEmpty ? nil : credentials.username,
                password: credentials.password.isEmpty ? nil : credentials.password,
                domain: credentials.domain.isEmpty ? nil : credentials.domain
            )
            return entries.map { item in
                let childPath = cleaned.isEmpty ? item.name : "\(cleaned)/\(item.name)"
                return RemoteEntry(
                    id: "smb://\(host)/\(share)/\(childPath)",
                    name: item.name,
                    path: childPath,
                    share: share,
                    url: nil,
                    isDirectory: item.isDirectory,
                    isShareRoot: false,
                    size: item.size,
                    modifiedDate: item.modifiedDate
                )
            }
        }.value
    }

    func makeMediaSource(
        server: SavedServer,
        entry: RemoteEntry,
        credentials: ServerCredentials
    ) -> SPMediaSource? {
        guard let share = entry.share else { return nil }
        return SPMediaSource.smbServer(
            server.host,
            port: UInt16(clamping: server.port ?? 445),
            share: share,
            path: entry.path,
            username: credentials.username.isEmpty ? nil : credentials.username,
            password: credentials.password.isEmpty ? nil : credentials.password,
            domain: credentials.domain.isEmpty ? nil : credentials.domain
        )
    }

    private static func trimSlashes(_ path: String) -> String {
        var s = path.replacingOccurrences(of: "\\", with: "/")
        while s.hasPrefix("/") { s.removeFirst() }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }
}
