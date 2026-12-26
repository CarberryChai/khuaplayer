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
                    ForEach(Array(photos.enumerated()), id: \.element.id) { index, item in
                        Button {
                            onOpenGallery(PhotoGallerySelection(items: photos, initialIndex: index))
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
            libraryStore.refresh()
        }
        .onAppear {
            libraryStore.refresh()
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No Local Photos", systemImage: "photo.on.rectangle")
        } description: {
            Text("可从相册或文件导入私密图片。")
        } actions: {
            VStack(spacing: 12) {
                Button("从相册导入") {
                    onImportFromPhotos()
                }
                .buttonStyle(.borderedProminent)

                Button("从文件导入") {
                    onImportFromFiles()
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
    }
}

private struct LocalPhotoCell: View {
    let item: LocalMediaItem
    @State private var thumbnail: UIImage?
    @State private var didFail = false

    init(item: LocalMediaItem) {
        self.item = item
        _thumbnail = State(initialValue: LocalImageLoader.cachedThumbnail(for: item.url))
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color(.secondarySystemFill)
                if let thumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                } else if didFail {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .aspectRatio(1, contentMode: .fit)
        .clipped()
        .contentShape(Rectangle())
        .task(id: item.id) {
            await loadThumbnail()
        }
        .accessibilityLabel(item.name)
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
