import SwiftUI
import UIKit

struct LocalPhotosTab: View {
    let libraryStore: LocalLibraryStore
    let onImportFromPhotos: () -> Void
    let onImportFromFiles: () -> Void
    let onOpenGallery: (PhotoGallerySelection) -> Void

    private let columns = [GridItem(.adaptive(minimum: 100), spacing: 2)]

    var body: some View {
        let photos = libraryStore.imageItems
        ScrollView {
            if photos.isEmpty {
                emptyState
            } else {
                LazyVGrid(columns: columns, spacing: 2) {
                    ForEach(photos) { item in
                        Button {
                            openGallery(startingAt: item, from: photos)
                        } label: {
                            LocalPhotoCell(item: item)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(role: .destructive) {
                                libraryStore.delete(item)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                        .accessibilityLabel(item.name)
                    }
                }
            }
        }
        .background(Color(.systemGroupedBackground))
        .refreshable {
            await libraryStore.refreshInBackground()
        }
    }

    private func openGallery(startingAt item: LocalMediaItem, from photos: [LocalMediaItem]) {
        let existing = photos.filter { FileManager.default.fileExists(atPath: $0.url.path) }
        guard !existing.isEmpty else {
            Task {
                await libraryStore.refreshInBackground()
            }
            return
        }
        let initialIndex = existing.firstIndex(where: { $0.id == item.id }) ?? 0
        onOpenGallery(PhotoGallerySelection(items: existing, initialIndex: initialIndex))
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No Local Photos", systemImage: "photo.on.rectangle")
        } description: {
            Text("可从相册或文件导入私密图片。")
        } actions: {
            VStack(spacing: 12) {
                Button("从相册导入图片") {
                    onImportFromPhotos()
                }
                .buttonStyle(.borderedProminent)

                Button("从文件导入图片") {
                    onImportFromFiles()
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
    }
}

private struct PhotoCellLoadKey: Hashable {
    let id: URL
    let size: Int64
    let modifiedDate: Date?
}

private struct LocalPhotoCell: View {
    let item: LocalMediaItem
    @State private var thumbnail: UIImage?
    @State private var didFail = false

    init(item: LocalMediaItem) {
        self.item = item
        _thumbnail = State(initialValue: LocalImageLoader.cachedThumbnail(for: item.url))
    }

    private var loadKey: PhotoCellLoadKey {
        PhotoCellLoadKey(id: item.id, size: item.size, modifiedDate: item.modifiedDate)
    }

    var body: some View {
        Color(.secondarySystemFill)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let thumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                } else if didFail {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .task(id: loadKey) {
                await loadThumbnail()
            }
            .accessibilityHidden(true)
    }

    private func loadThumbnail() async {
        if let cached = LocalImageLoader.cachedThumbnail(for: item.url) {
            thumbnail = cached
            didFail = false
            return
        }
        thumbnail = nil
        didFail = false
        let loaded = await LocalImageLoader.thumbnail(for: item.url)
        guard !Task.isCancelled else { return }
        if let loaded {
            thumbnail = loaded
        } else {
            didFail = true
        }
    }
}
