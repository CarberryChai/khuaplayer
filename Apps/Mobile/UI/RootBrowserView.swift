import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private enum MediaImportTarget: Equatable {
    case video
    case photo

    var localMediaKind: LocalMediaKind {
        switch self {
        case .video: .video
        case .photo: .image
        }
    }

    var photosFilter: PHPickerFilter {
        switch self {
        case .video: .videos
        case .photo: .images
        }
    }

    var allowedFileTypes: [UTType] {
        switch self {
        case .video: [.movie, .video, .audio, .item]
        case .photo: [.image]
        }
    }
}

struct StagedPhotoTransfer: Equatable {
    let tempURL: URL
    let preferredFilename: String
}

enum PhotoTransferStaging {
    static func stage(_ source: URL, fallbackExtension: String) throws -> StagedPhotoTransfer {
        let sourceExt = source.pathExtension
        let ext = sourceExt.isEmpty ? fallbackExtension : sourceExt
        let preferredFilename = sanitizedPreferredFilename(
            source.lastPathComponent,
            fallbackExtension: ext
        )
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("khua-import-\(UUID().uuidString).\(ext)")
        if FileManager.default.fileExists(atPath: dest.path) {
            try FileManager.default.removeItem(at: dest)
        }
        try FileManager.default.copyItem(at: source, to: dest)
        return StagedPhotoTransfer(tempURL: dest, preferredFilename: preferredFilename)
    }

    static func sanitizedPreferredFilename(_ raw: String, fallbackExtension: String) -> String {
        var leaf = (raw as NSString).lastPathComponent
        while leaf.hasPrefix(".") {
            leaf.removeFirst()
        }
        if leaf.isEmpty || leaf == "/" {
            leaf = "photo-\(UUID().uuidString)"
        }
        if (leaf as NSString).pathExtension.isEmpty {
            leaf += ".\(fallbackExtension)"
        }
        return leaf
    }
}

private struct PhotoVideoTransferable: Transferable {
    let staged: StagedPhotoTransfer

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { item in
            SentTransferredFile(item.staged.tempURL)
        } importing: { received in
            Self(staged: try PhotoTransferStaging.stage(received.file, fallbackExtension: "mov"))
        }
    }
}

private struct PhotoImageTransferable: Transferable {
    let staged: StagedPhotoTransfer

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .image) { item in
            SentTransferredFile(item.staged.tempURL)
        } importing: { received in
            Self(staged: try PhotoTransferStaging.stage(received.file, fallbackExtension: "jpg"))
        }
    }
}

struct FileImportFailure: Equatable {
    let filename: String
    let reason: String
}

struct FileImportOutcome: Equatable {
    let importedNames: [String]
    let failures: [FileImportFailure]

    var summaryMessage: String? {
        guard !failures.isEmpty else { return nil }
        let details = failures.map { "\($0.filename)：\($0.reason)" }.joined(separator: "\n")
        if importedNames.isEmpty {
            return "导入失败：\n\(details)"
        }
        return "已导入 \(importedNames.count) 项，\(failures.count) 项失败：\n\(details)"
    }
}

enum FileImportBatch {
    @MainActor
    static func importURLs(
        _ urls: [URL],
        expectedKind: LocalMediaKind,
        into store: LocalLibraryStore
    ) -> FileImportOutcome {
        var imported: [String] = []
        var failures: [FileImportFailure] = []
        for url in urls {
            do {
                let item = try store.importCopy(from: url, expectedKind: expectedKind)
                imported.append(item.name)
            } catch {
                failures.append(
                    FileImportFailure(filename: url.lastPathComponent, reason: error.localizedDescription)
                )
            }
        }
        return FileImportOutcome(importedNames: imported, failures: failures)
    }
}

private struct PendingPhotoImport {
    let item: PhotosPickerItem
    let target: MediaImportTarget
}

struct RootBrowserView: View {
    let libraryStore: LocalLibraryStore
    let serverStore: ServerStore
    let progressStore: PlaybackProgressStore
    let appLockController: AppLockController
    @Binding var activePlayback: PlaybackRequest?

    @State private var bonjourBrowser = SmbBonjourBrowser()
    @State private var showFileImporter = false
    @State private var fileImportTarget: MediaImportTarget = .video
    @State private var showPhotosPicker = false
    @State private var photosImportTarget: MediaImportTarget = .video
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var pendingPhotoImportQueue: [PendingPhotoImport] = []
    @State private var isImportingPhoto = false
    @State private var pendingDeletePhotoAssetIDs: [String] = []
    @State private var showUSBTransferSheet = false
    @State private var showConnectSheet = false
    @State private var prefilledHost = ""
    @State private var prefilledName = ""
    @State private var showDirectURLSheet = false
    @State private var errorMessage: String?
    @State private var photoGallery: PhotoGallerySelection?

    var body: some View {
        ZStack {
            TabView {
                videosTab
                    .tabItem {
                        Label("Videos", systemImage: "film.stack")
                    }

                photosTab
                    .tabItem {
                        Label("Photos", systemImage: "photo.on.rectangle.angled")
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
                    Label("Settings", systemImage: "gearshape")
                }
            }
            .allowsHitTesting(photoGallery == nil)
            .accessibilityHidden(photoGallery != nil)
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: fileImportTarget.allowedFileTypes,
                allowsMultipleSelection: true
            ) { result in
                handleFileImportResult(result, target: fileImportTarget)
            }
            .photosPicker(
                isPresented: $showPhotosPicker,
                selection: $selectedPhotoItem,
                matching: photosImportTarget.photosFilter,
                photoLibrary: .shared()
            )
            .onChange(of: selectedPhotoItem) { _, newItem in
                guard let newItem else { return }
                let target = photosImportTarget
                selectedPhotoItem = nil
                pendingPhotoImportQueue.append(PendingPhotoImport(item: newItem, target: target))
                startPhotoImportQueueIfNeeded()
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
                    get: { !pendingDeletePhotoAssetIDs.isEmpty },
                    set: { if !$0 { pendingDeletePhotoAssetIDs.removeAll() } }
                )
            ) {
                Button("删除原文件", role: .destructive) {
                    let identifiers = pendingDeletePhotoAssetIDs
                    pendingDeletePhotoAssetIDs.removeAll()
                    Task {
                        await deleteOriginalPhotoAssets(localIdentifiers: identifiers)
                    }
                }
                Button("保留", role: .cancel) {
                    pendingDeletePhotoAssetIDs.removeAll()
                }
            } message: {
                if pendingDeletePhotoAssetIDs.count > 1 {
                    Text("是否同时从系统「照片」中删除这 \(pendingDeletePhotoAssetIDs.count) 个原文件？")
                } else {
                    Text("是否同时从系统「照片」中删除原文件？")
                }
            }
            .alert("操作失败", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("确定", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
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
                    Task {
                        await libraryStore.refreshInBackground()
                    }
                }
                .transition(.opacity)
                .zIndex(10)
            }
        }
        .statusBarHidden(photoGallery != nil)
        .task {
            await libraryStore.refreshInBackground()
        }
    }

    private func presentPhotosPicker(for target: MediaImportTarget) {
        guard !isImportingPhoto else { return }
        photosImportTarget = target
        showPhotosPicker = true
    }

    private func presentFileImporter(for target: MediaImportTarget) {
        fileImportTarget = target
        showFileImporter = true
    }

    private func reportError(_ message: String) {
        if let existing = errorMessage, !existing.isEmpty {
            if !existing.contains(message) {
                errorMessage = existing + "\n" + message
            }
        } else {
            errorMessage = message
        }
    }

    private var videosTab: some View {
        NavigationStack {
            videosList
                .navigationTitle("Videos")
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
                                presentPhotosPicker(for: .video)
                            } label: {
                                Label("从相册导入视频", systemImage: "photo.on.rectangle")
                            }
                            .disabled(isImportingPhoto)
                            Button {
                                presentFileImporter(for: .video)
                            } label: {
                                Label("从文件导入视频", systemImage: "folder")
                            }
                            Button {
                                showUSBTransferSheet = true
                            } label: {
                                Label("从 Mac 数据线导入", systemImage: "cable.connector")
                            }
                        } label: {
                            Image(systemName: "plus")
                        }
                        .accessibilityLabel("Import Videos")
                    }
                }
        }
    }

    private var photosTab: some View {
        NavigationStack {
            LocalPhotosTab(
                libraryStore: libraryStore,
                onImportFromPhotos: { presentPhotosPicker(for: .photo) },
                onImportFromFiles: { presentFileImporter(for: .photo) },
                onOpenGallery: { selection in
                    withAnimation(.easeInOut(duration: 0.2)) {
                        photoGallery = selection
                    }
                }
            )
            .navigationTitle("Photos")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            presentPhotosPicker(for: .photo)
                        } label: {
                            Label("从相册导入图片", systemImage: "photo.on.rectangle")
                        }
                        .disabled(isImportingPhoto)
                        Button {
                            presentFileImporter(for: .photo)
                        } label: {
                            Label("从文件导入图片", systemImage: "folder")
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Import Photos")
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
                        if libraryStore.delete(item) {
                            progressStore.clearProgress(forLocalFilename: item.name)
                        } else {
                            reportError(libraryStore.lastError ?? "无法删除视频。")
                        }
                    }
                }
            }
        }
        .refreshable {
            await libraryStore.refreshInBackground()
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

    private func handleFileImportResult(_ result: Result<[URL], any Error>, target: MediaImportTarget) {
        switch result {
        case .success(let urls):
            let outcome = FileImportBatch.importURLs(
                urls,
                expectedKind: target.localMediaKind,
                into: libraryStore
            )
            if let message = outcome.summaryMessage {
                reportError(message)
            }
        case .failure(let error):
            if isUserCancelled(error) { return }
            reportError(error.localizedDescription)
        }
    }

    private func isUserCancelled(_ error: any Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError
    }

    private func startPhotoImportQueueIfNeeded() {
        guard !isImportingPhoto, !pendingPhotoImportQueue.isEmpty else { return }
        isImportingPhoto = true
        Task { @MainActor in
            await drainPhotoImportQueue()
        }
    }

    private func drainPhotoImportQueue() async {
        while !pendingPhotoImportQueue.isEmpty {
            let job = pendingPhotoImportQueue.removeFirst()
            await importFromPhotos(job.item, target: job.target)
        }
        isImportingPhoto = false
    }

    private func importFromPhotos(_ item: PhotosPickerItem, target: MediaImportTarget) async {
        let assetID = item.itemIdentifier
        do {
            let staged: StagedPhotoTransfer?
            switch target {
            case .video:
                staged = try await item.loadTransferable(type: PhotoVideoTransferable.self)?.staged
            case .photo:
                staged = try await item.loadTransferable(type: PhotoImageTransferable.self)?.staged
            }
            guard let staged else {
                reportError("无法读取所选媒体文件。")
                return
            }
            defer { try? FileManager.default.removeItem(at: staged.tempURL) }
            _ = try libraryStore.ingestMove(
                from: staged.tempURL,
                preferredFilename: staged.preferredFilename,
                expectedKind: target.localMediaKind
            )
            if let assetID, !pendingDeletePhotoAssetIDs.contains(assetID) {
                pendingDeletePhotoAssetIDs.append(assetID)
            }
        } catch {
            reportError(error.localizedDescription)
        }
    }

    private func deleteOriginalPhotoAssets(localIdentifiers: [String]) async {
        guard !localIdentifiers.isEmpty else { return }
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else {
            reportError("未获得「照片」删除权限，原文件仍保留在系统相册中。")
            return
        }

        let assets = PHAsset.fetchAssets(withLocalIdentifiers: localIdentifiers, options: nil)
        guard assets.count > 0 else {
            reportError("未能在系统相册中找到原文件，可能已被删除或不在当前授权范围内。")
            return
        }

        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(assets)
            }
        } catch {
            reportError(error.localizedDescription)
        }
    }
}
