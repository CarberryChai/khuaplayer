import SwiftUI
import UIKit

struct PlaybackRequest: Identifiable {
    let id = UUID()
    let title: String
    let source: SPMediaSource
}

enum IncomingFileImportOutcome: Equatable {
    case playVideo(LocalMediaItem)
    case importedImage(LocalMediaItem)
    case failed(String)
}

@MainActor
enum IncomingFileHandler {
    static func importFile(at url: URL, into store: LocalLibraryStore) -> IncomingFileImportOutcome {
        do {
            let imported = try store.importCopy(from: url)
            switch imported.kind {
            case .video:
                return .playVideo(imported)
            case .image:
                return .importedImage(imported)
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }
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

    @State private var libraryStore = LocalLibraryStore(scanSynchronously: false)
    @State private var serverStore = ServerStore()
    @State private var progressStore = PlaybackProgressStore()
    @State private var appLockController = AppLockController()
    @State private var activePlayback: PlaybackRequest?
    @State private var pendingIncomingURL: URL?
    @State private var incomingAlertMessage: String?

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
                if newPhase == .background {
                    LocalImageLoader.clearCache()
                }
            }
            .onChange(of: appLockController.isLocked) { _, locked in
                if locked {
                    LocalImageLoader.clearCache()
                } else if let pending = pendingIncomingURL {
                    pendingIncomingURL = nil
                    handleIncomingURL(pending)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
                appLockController.handleProtectedDataWillBecomeUnavailable()
                LocalImageLoader.clearCache()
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
            .alert(
                "提示",
                isPresented: Binding(
                    get: { incomingAlertMessage != nil },
                    set: { if !$0 { incomingAlertMessage = nil } }
                )
            ) {
                Button("确定", role: .cancel) {}
            } message: {
                Text(incomingAlertMessage ?? "")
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
            switch IncomingFileHandler.importFile(at: url, into: libraryStore) {
            case .playVideo(let item):
                activePlayback = PlaybackRequest(
                    title: item.name,
                    source: .localFileURL(item.url)
                )
            case .importedImage(let item):
                incomingAlertMessage = "已导入图片「\(item.name)」到私密相册。"
            case .failed(let message):
                incomingAlertMessage = "无法导入文件：\(message)"
            }
            return
        }

        if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
           let source = SPMediaSource.httpURL(url, headers: nil) {
            let name = url.lastPathComponent.isEmpty ? url.absoluteString : url.lastPathComponent
            activePlayback = PlaybackRequest(title: name, source: source)
            return
        }

        incomingAlertMessage = "不支持的链接：\(url.absoluteString)"
    }
}
