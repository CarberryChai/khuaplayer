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
    @Environment(\.scenePhase) private var scenePhase

    @State private var libraryStore = LocalLibraryStore()
    @State private var serverStore = ServerStore()
    @State private var progressStore = PlaybackProgressStore()
    @State private var appLockController = AppLockController()
    @State private var activePlayback: PlaybackRequest?
    @State private var pendingIncomingURL: URL?

    init() {
        SPPrewarmMetalDevice()
        SPPrewarmVideoDecoders()
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                RootBrowserView(
                    libraryStore: libraryStore,
                    serverStore: serverStore,
                    progressStore: progressStore,
                    appLockController: appLockController,
                    activePlayback: $activePlayback
                )

                if appLockController.isLocked || appLockController.isPrivacyCurtainVisible {
                    privacyLockOverlay
                        .transition(.opacity)
                        .zIndex(100)
                }
            }
            .onAppear {
                if appLockController.isLocked {
                    Task {
                        await appLockController.unlock()
                    }
                }
            }
            .onChange(of: scenePhase) { _, newPhase in
                appLockController.handleScenePhaseChange(newPhase)
            }
            .onChange(of: appLockController.isLocked) { _, locked in
                if !locked, let pending = pendingIncomingURL {
                    pendingIncomingURL = nil
                    handleIncomingURL(pending)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
                appLockController.handleProtectedDataWillBecomeUnavailable()
            }
            .onOpenURL { url in
                if appLockController.isLocked {
                    pendingIncomingURL = url
                    Task {
                        await appLockController.unlock()
                    }
                } else {
                    handleIncomingURL(url)
                }
            }
        }
    }

    private var privacyLockOverlay: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: appLockController.isLocked ? "lock.fill" : "film.stack")
                    .font(.system(size: 44))
                    .foregroundStyle(.tint)

                if appLockController.isLocked {
                    Text("Khua 已锁定")
                        .font(.title3.weight(.semibold))

                    if let error = appLockController.lastAuthError {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }

                    Button {
                        Task {
                            await appLockController.unlock()
                        }
                    } label: {
                        Label("使用\(appLockController.biometryDisplayName)解锁", systemImage: "faceid")
                            .font(.body.weight(.medium))
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(appLockController.isAuthenticating)
                }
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
