import SwiftUI
import UIKit

struct PlaybackRequest: Identifiable {
    let id = UUID()
    let title: String
    let source: SPMediaSource
}

final class KhuaMobileAppDelegate: NSObject, UIApplicationDelegate {
    @MainActor
    static var orientationMask: UIInterfaceOrientationMask =
        UIDevice.current.userInterfaceIdiom == .pad ? .allButUpsideDown : .portrait

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        MainActor.assumeIsolated {
            Self.orientationMask
        }
    }
}

@MainActor
enum MobileOrientationController {
    static func setFullscreen(_ fullscreen: Bool) {
        let targetMask: UIInterfaceOrientationMask = fullscreen ? .landscape : .portrait
        let requestedOrientation: UIInterfaceOrientationMask = fullscreen ? .landscapeRight : .portrait
        KhuaMobileAppDelegate.orientationMask = targetMask
        applyGeometryUpdate(requestedOrientation)
    }

    static func restoreBrowserDefault() {
        let defaultMask: UIInterfaceOrientationMask =
            UIDevice.current.userInterfaceIdiom == .pad ? .allButUpsideDown : .portrait
        KhuaMobileAppDelegate.orientationMask = defaultMask
        if UIDevice.current.userInterfaceIdiom != .pad {
            applyGeometryUpdate(.portrait)
        } else {
            notifySupportedOrientationsChanged()
        }
    }

    private static func notifySupportedOrientationsChanged() {
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            for window in ws.windows {
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
                window.rootViewController?.presentedViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
        }
    }

    private static func applyGeometryUpdate(_ orientations: UIInterfaceOrientationMask) {
        notifySupportedOrientationsChanged()
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            ws.requestGeometryUpdate(.iOS(interfaceOrientations: orientations)) { _ in }
        }
    }
}

@main
struct KhuaMobileApp: App {
    @UIApplicationDelegateAdaptor(KhuaMobileAppDelegate.self) private var appDelegate

    @State private var libraryStore = LocalLibraryStore()
    @State private var serverStore = ServerStore()
    @State private var progressStore = PlaybackProgressStore()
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
                progressStore: progressStore,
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
