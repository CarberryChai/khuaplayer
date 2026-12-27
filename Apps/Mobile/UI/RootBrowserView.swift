import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private enum LocalSection: String, CaseIterable, Identifiable {
    case videos
    case photos

    var id: String { rawValue }

    var title: String {
        switch self {
        case .videos: "视频"
        case .photos: "图片"
        }
    }
}

private struct PhotoMediaTransferable: Transferable {
    let tempURL: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { item in
            SentTransferredFile(item.tempURL)
        } importing: { received in
            try Self.stage(received.file, fallbackExtension: "mov")
        }
        FileRepresentation(contentType: .image) { item in
            SentTransferredFile(item.tempURL)
        } importing: { received in
            try Self.stage(received.file, fallbackExtension: "jpg")
        }
    }

    private static func stage(_ source: URL, fallbackExtension: String) throws -> PhotoMediaTransferable {
        let ext = source.pathExtension.isEmpty ? fallbackExtension : source.pathExtension
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("khua-import-\(UUID().uuidString).\(ext)")
        if FileManager.default.fileExists(atPath: dest.path) {
            try FileManager.default.removeItem(at: dest)
        }
        try FileManager.default.copyItem(at: source, to: dest)
        return Self(tempURL: dest)
    }
}

struct RootBrowserView: View {
    let libraryStore: LocalLibraryStore
    let serverStore: ServerStore
    let progressStore: PlaybackProgressStore
    let appLockController: AppLockController
    @Binding var activePlayback: PlaybackRequest?

    @State private var bonjourBrowser = SmbBonjourBrowser()
    @State private var showFileImporter = false
    @State private var showPhotosPicker = false
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var pendingDeletePhotoAssetID: String?
    @State private var showUSBTransferSheet = false
    @State private var showConnectSheet = false
    @State private var prefilledHost = ""
    @State private var prefilledName = ""
    @State private var showDirectURLSheet = false
    @State private var importError: String?
    @State private var localSection: LocalSection = .videos
    @State private var photoGallery: PhotoGallerySelection?

    var body: some View {
        ZStack {
            TabView {
                localTab
                    .tabItem {
                        Label("Local", systemImage: "film.stack")
                    }

                serversTab
                    .tabItem {
                        Label("Servers", systemImage: "server.rack")
                    }

                SettingsView(
                    libraryStore: libraryStore,
                    appLockController: appLockController
                ) {
                    showUSBTransferSheet = true
                }
                .tabItem {
                    Label("设置", systemImage: "gearshape")
                }
            }
            .allowsHitTesting(photoGallery == nil)
            .accessibilityHidden(photoGallery != nil)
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
                matching: photosPickerFilter,
                photoLibrary: .shared()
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
            .sheet(isPresented: $showUSBTransferSheet) {
                USBTransferSheet(
                    libraryStore: libraryStore,
                    appLockController: appLockController
                )
            }
            .fullScreenCover(item: $activePlayback) { request in
                PlayerScreenView(
                    request: request,
                    progressStore: progressStore,
                    appLockController: appLockController
                ) {
                    activePlayback = nil
                }
            }
            .alert(
                "已导入私密库",
                isPresented: Binding(
                    get: { pendingDeletePhotoAssetID != nil },
                    set: { if !$0 { pendingDeletePhotoAssetID = nil } }
                )
            ) {
                Button("删除原文件", role: .destructive) {
                    if let assetID = pendingDeletePhotoAssetID {
                        pendingDeletePhotoAssetID = nil
                        Task {
                            await deleteOriginalPhotoAsset(localIdentifier: assetID)
                        }
                    }
                }
                Button("保留", role: .cancel) {
                    pendingDeletePhotoAssetID = nil
                }
            } message: {
                Text("是否同时从系统「照片」中删除原文件？")
            }
            .alert("Import Failed", isPresented: Binding(
                get: { importError != nil },
                set: { if !$0 { importError = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(importError ?? "")
            }

            if let gallery = photoGallery {
                PhotoGalleryView(selection: gallery) { animated in
                    if animated {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            photoGallery = nil
                        }
                    } else {
                        var transaction = Transaction()
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            photoGallery = nil
                        }
                    }
                }
                .transition(.opacity)
                .zIndex(10)
            }
        }
        .statusBarHidden(photoGallery != nil)
    }

    private var photosPickerFilter: PHPickerFilter {
        localSection == .photos ? .images : .videos
    }

    private var localTab: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("本地分类", selection: $localSection) {
                    ForEach(LocalSection.allCases) { section in
                        Text(section.title).tag(section)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 8)
                .accessibilityLabel("本地分类")

                switch localSection {
                case .videos:
                    videosList
                case .photos:
                    LocalPhotosTab(
                        libraryStore: libraryStore,
                        onImportFromPhotos: { showPhotosPicker = true },
                        onImportFromFiles: { showFileImporter = true },
                        onOpenGallery: { selection in
                            withAnimation(.easeInOut(duration: 0.2)) {
                                photoGallery = selection
                            }
                        }
                    )
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Local")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if localSection == .videos {
                        Button {
                            showDirectURLSheet = true
                        } label: {
                            Image(systemName: "link")
                        }
                        .accessibilityLabel("Open URL")
                    }

                    Menu {
                        Button {
                            showPhotosPicker = true
                        } label: {
                            Label("从相册导入", systemImage: "photo.on.rectangle")
                        }
                        Button {
                            showFileImporter = true
                        } label: {
                            Label("从文件导入", systemImage: "folder")
                        }
                        Button {
                            showUSBTransferSheet = true
                        } label: {
                            Label("从 Mac 数据线导入", systemImage: "cable.connector")
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Import Media")
                }
            }
        }
    }

    private var videosList: some View {
        List {
            if libraryStore.videoItems.isEmpty {
                ContentUnavailableView(
                    "No Local Videos",
                    systemImage: "film",
                    description: Text("可从相册、文件或通过 Mac 数据线导入私密视频。")
                )
                .listRowBackground(Color.clear)
            } else {
                ForEach(libraryStore.videoItems) { item in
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
                                Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
                .onDelete { offsets in
                    let videos = libraryStore.videoItems
                    for idx in offsets where videos.indices.contains(idx) {
                        let item = videos[idx]
                        progressStore.clearProgress(forLocalFilename: item.name)
                        libraryStore.delete(item)
                    }
                }
            }
        }
        .refreshable {
            libraryStore.refresh()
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
        let assetID = item.itemIdentifier
        defer { selectedPhotoItem = nil }
        do {
            guard let transferred = try await item.loadTransferable(type: PhotoMediaTransferable.self) else {
                return
            }
            defer { try? FileManager.default.removeItem(at: transferred.tempURL) }
            _ = try libraryStore.ingestMove(from: transferred.tempURL)
            if let assetID {
                pendingDeletePhotoAssetID = assetID
            }
        } catch {
            importError = error.localizedDescription
        }
    }

    private func deleteOriginalPhotoAsset(localIdentifier: String) async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else {
            importError = "未获得「照片」删除权限，原文件仍保留在系统相册中。"
            return
        }

        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard assets.count > 0 else { return }

        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(assets)
            }
        } catch {
            importError = error.localizedDescription
        }
    }
}
