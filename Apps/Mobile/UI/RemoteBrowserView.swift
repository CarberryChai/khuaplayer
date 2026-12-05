import SwiftUI

struct RemoteBrowserView: View {
    let server: SavedServer
    let credentials: ServerCredentials
    let share: String?
    let directoryPath: String
    let directoryURL: URL?
    let onPlay: (String, SPMediaSource) -> Void

    @State private var entries: [RemoteEntry] = []
    @State private var isLoading = false
    @State private var errorMessage: String?

    var body: some View {
        List {
            if let errorMessage {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(errorMessage)
                            .font(.subheadline)
                            .foregroundStyle(.red)
                        Button("Retry") {
                            Task { await loadEntries() }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            if !isLoading && errorMessage == nil && entries.isEmpty {
                ContentUnavailableView(
                    "Folder is Empty",
                    systemImage: "folder",
                    description: Text("No files or folders were returned.")
                )
                .listRowBackground(Color.clear)
            } else {
                ForEach(entries) { entry in
                    if entry.isDirectory {
                        NavigationLink {
                            RemoteBrowserView(
                                server: server,
                                credentials: credentials,
                                share: entry.share ?? share,
                                directoryPath: entry.path,
                                directoryURL: entry.url,
                                onPlay: onPlay
                            )
                        } label: {
                            entryRow(entry)
                        }
                    } else {
                        Button {
                            launchPlayback(for: entry)
                        } label: {
                            entryRow(entry)
                        }
                    }
                }
            }
        }
        .navigationTitle(navigationTitle)
        .overlay {
            if isLoading && entries.isEmpty {
                ProgressView("Loading…")
            }
        }
        .refreshable {
            await loadEntries()
        }
        .task {
            if entries.isEmpty {
                await loadEntries()
            }
        }
    }

    private var navigationTitle: String {
        if share != nil, !directoryPath.isEmpty {
            return (directoryPath as NSString).lastPathComponent
        }
        if let share {
            return share
        }
        if let directoryURL, !directoryURL.lastPathComponent.isEmpty && directoryURL.path != "/" {
            return directoryURL.lastPathComponent
        }
        return server.name
    }

    private func entryRow(_ entry: RemoteEntry) -> some View {
        HStack(spacing: 12) {
            Image(systemName: iconName(for: entry))
                .font(.title3)
                .foregroundStyle(entry.isDirectory ? Color.blue : (entry.isMediaFile ? Color.accentColor : Color.secondary))
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if !entry.isDirectory && entry.size > 0 {
                    Text(ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func iconName(for entry: RemoteEntry) -> String {
        if entry.isShareRoot { return "externaldrive.fill" }
        if entry.isDirectory { return "folder.fill" }
        return entry.isMediaFile ? "play.rectangle.fill" : "doc"
    }

    private func loadEntries() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            switch server.serverProtocol {
            case .smb:
                let client = Smb2DirectoryClient()
                if let share {
                    entries = try await client.listDirectory(
                        server: server,
                        share: share,
                        path: directoryPath,
                        credentials: credentials
                    )
                } else {
                    entries = try await client.listShares(server: server, credentials: credentials)
                }
            case .webdav:
                guard let url = directoryURL ?? server.webDAVBaseURL else {
                    throw WebDAVError.invalidURL
                }
                entries = try await WebDAVDirectoryClient().listDirectory(url: url, credentials: credentials)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func launchPlayback(for entry: RemoteEntry) {
        let source: SPMediaSource?
        switch server.serverProtocol {
        case .smb:
            source = Smb2DirectoryClient().makeMediaSource(server: server, entry: entry, credentials: credentials)
        case .webdav:
            source = WebDAVDirectoryClient().makeMediaSource(entry: entry, credentials: credentials)
        }
        guard let source else {
            errorMessage = "Unable to build media source for \(entry.name)."
            return
        }
        onPlay(entry.name, source)
    }
}
