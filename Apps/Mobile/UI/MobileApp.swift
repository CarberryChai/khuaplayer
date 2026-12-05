import SwiftUI

struct PlaybackRequest: Identifiable {
    let id = UUID()
    let title: String
    let source: SPMediaSource
}

@main
struct KhuaMobileApp: App {
    @State private var libraryStore = LocalLibraryStore()
    @State private var serverStore = ServerStore()
    @State private var activePlayback: PlaybackRequest?

    init() {
        SPPrewarmMetalDevice()
        SPPrewarmVideoDecoders()
    }

    var body: some Scene {
        WindowGroup {
            RootBrowserView(
                libraryStore: libraryStore,
                serverStore: serverStore,
                activePlayback: $activePlayback
            )
            .onOpenURL { url in
                handleIncomingURL(url)
            }
        }
    }

    private func handleIncomingURL(_ url: URL) {
        if url.isFileURL {
            if let imported = try? libraryStore.importCopy(from: url) {
                activePlayback = PlaybackRequest(
                    title: imported.name,
                    source: .localFileURL(imported.url)
                )
            } else {
                activePlayback = PlaybackRequest(
                    title: url.lastPathComponent,
                    source: .localFileURL(url)
                )
            }
            return
        }

        if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
           let source = SPMediaSource.httpURL(url, headers: nil) {
            let name = url.lastPathComponent.isEmpty ? url.absoluteString : url.lastPathComponent
            activePlayback = PlaybackRequest(title: name, source: source)
        }
    }
}
