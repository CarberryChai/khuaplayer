import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

private struct PhotoVideoTransferable: Transferable {
    let tempURL: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { item in
            SentTransferredFile(item.tempURL)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("khua-import-\(UUID().uuidString).\(ext)")
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: received.file, to: dest)
            return Self(tempURL: dest)
        }
    }
}

struct RootBrowserView: View {
    let libraryStore: LocalLibraryStore
    let serverStore: ServerStore
    let progressStore: PlaybackProgressStore
    @Binding var activePlayback: PlaybackRequest?

    @State private var bonjourBrowser = SmbBonjourBrowser()
    @State private var showFileImporter = false
    @State private var showPhotosPicker = false
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var showConnectSheet = false
    @State private var prefilledHost = ""
    @State private var prefilledName = ""
    @State private var showDirectURLSheet = false
    @State private var importError: String?

    var body: some View {
        TabView {
            localTab
                .tabItem {
                    Label("Local", systemImage: "film.stack")
                }

            serversTab
                .tabItem {
                    Label("Servers", systemImage: "server.rack")
                }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.movie, .video, .audio, .item],
            allowsMultipleSelection: true
        ) { result in
            handleFileImportResult(result)
        }
        .photosPicker(
            isPresented: $showPhotosPicker,
            selection: $selectedPhotoItem,
            matching: .videos
        )
        .onChange(of: selectedPhotoItem) { _, newItem in
            guard let newItem else { return }
            Task {
                await importFromPhotos(newItem)
            }
        }
        .sheet(isPresented: $showConnectSheet) {
            ConnectServerSheet(
                initialName: prefilledName,
                initialHost: prefilledHost,
                serverStore: serverStore
            )
        }
        .sheet(isPresented: $showDirectURLSheet) {
            DirectURLSheet { title, source in
                activePlayback = PlaybackRequest(title: title, source: source)
            }
        }
        .fullScreenCover(item: $activePlayback) { request in
            PlayerScreenView(request: request, progressStore: progressStore) {
                activePlayback = nil
            }
        }
        .alert("Import Failed", isPresented: Binding(
            get: { importError != nil },
            set: { if !$0 { importError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importError ?? "")
        }
    }

    private var localTab: some View {
        NavigationStack {
            List {
                if libraryStore.items.isEmpty {
                    ContentUnavailableView(
                        "No Local Media",
                        systemImage: "film",
                        description: Text("Import videos from Files or Photos, or copy files into Khua via the Files app.")
                    )
                    .listRowBackground(Color.clear)
                } else {
                    ForEach(libraryStore.items) { item in
                        Button {
                            activePlayback = PlaybackRequest(
                                title: item.name,
                                source: .localFileURL(item.url)
                            )
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "play.rectangle.fill")
                                    .font(.title2)
                                    .foregroundStyle(.tint)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.name)
                                        .font(.body)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    HStack(spacing: 8) {
                                        Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                                        if let saved = progressStore.savedRecord(forLocalFilename: item.name) {
                                            Text("上次看到 \(MobilePlayerController.formatTime(saved.position))")
                                                .foregroundStyle(.tint)
                                        }
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .onDelete { offsets in
                        for idx in offsets {
                            let item = libraryStore.items[idx]
                            progressStore.clearProgress(forLocalFilename: item.name)
                            libraryStore.delete(item)
                        }
                    }
                }
            }
            .navigationTitle("Local")
            .refreshable {
                libraryStore.refresh()
            }
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showDirectURLSheet = true
                    } label: {
                        Image(systemName: "link")
                    }
                    .accessibilityLabel("Open URL")

                    Menu {
                        Button {
                            showFileImporter = true
                        } label: {
                            Label("Import from Files", systemImage: "folder")
                        }
                        Button {
                            showPhotosPicker = true
                        } label: {
                            Label("Import from Photos", systemImage: "photo.on.rectangle")
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Import Media")
                }
            }
        }
    }

    private var serversTab: some View {
        NavigationStack {
            List {
                Section("Quick Open") {
                    Button {
                        showDirectURLSheet = true
                    } label: {
                        Label("Open HTTP / HTTPS URL", systemImage: "globe")
                    }
                }

                Section("Saved Servers") {
                    if serverStore.servers.isEmpty {
                        Text("Tap + to connect an SMB or WebDAV server.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(serverStore.servers) { server in
                            NavigationLink {
                                RemoteBrowserView(
                                    server: server,
                                    credentials: serverStore.credentials(for: server),
                                    share: nil,
                                    directoryPath: server.serverProtocol == .webdav ? server.basePath : "",
                                    directoryURL: server.webDAVBaseURL
                                ) { title, source in
                                    activePlayback = PlaybackRequest(title: title, source: source)
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text(server.name)
                                            .font(.body.weight(.medium))
                                        Spacer()
                                        Text(server.serverProtocol.displayName)
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(.secondary.opacity(0.15), in: Capsule())
                                    }
                                    Text(server.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                        .onDelete { offsets in
                            for idx in offsets {
                                serverStore.delete(serverStore.servers[idx])
                            }
                        }
                    }
                }

                Section {
                    if bonjourBrowser.discoveredHosts.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Scanning local network for SMB servers…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(bonjourBrowser.discoveredHosts) { host in
                            Button {
                                prefilledName = host.name
                                prefilledHost = host.serviceName
                                showConnectSheet = true
                            } label: {
                                HStack {
                                    Image(systemName: "externaldrive.connected.to.line.below")
                                        .foregroundStyle(.tint)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(host.name)
                                            .foregroundStyle(.primary)
                                        Text(host.serviceName)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                } header: {
                    Text("Local Network (SMB)")
                }
            }
            .navigationTitle("Servers")
            .onAppear {
                bonjourBrowser.start()
            }
            .onDisappear {
                bonjourBrowser.stop()
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        prefilledName = ""
                        prefilledHost = ""
                        showConnectSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Connect to Server")
                }
            }
        }
    }

    private func handleFileImportResult(_ result: Result<[URL], any Error>) {
        switch result {
        case .success(let urls):
            for url in urls {
                do {
                    _ = try libraryStore.importCopy(from: url)
                } catch {
                    importError = error.localizedDescription
                    break
                }
            }
        case .failure(let error):
            importError = error.localizedDescription
        }
    }

    private func importFromPhotos(_ item: PhotosPickerItem) async {
        defer { selectedPhotoItem = nil }
        do {
            guard let transferred = try await item.loadTransferable(type: PhotoVideoTransferable.self) else {
                return
            }
            _ = try libraryStore.importCopy(from: transferred.tempURL)
            try? FileManager.default.removeItem(at: transferred.tempURL)
        } catch {
            importError = error.localizedDescription
        }
    }
}
