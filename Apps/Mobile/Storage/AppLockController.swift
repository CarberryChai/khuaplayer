import Foundation
import LocalAuthentication
import Observation
import SwiftUI

protocol BiometricAuthenticating: Sendable {
    var biometryDisplayName: String { get }
    func authenticate(reason: String) async -> Result<Void, Error>
}

struct LocalAuthBiometricAuthenticator: BiometricAuthenticating {
    var biometryDisplayName: String {
        let ctx = LAContext()
        var err: NSError?
        _ = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err)
        switch ctx.biometryType {
        case .faceID:
            return "面容 ID"
        case .touchID:
            return "触控 ID"
        case .opticID:
            return "Optic ID"
        case .none:
            return "设备密码"
        @unknown default:
            return "面容 ID"
        }
    }

    func authenticate(reason: String) async -> Result<Void, Error> {
        let ctx = LAContext()
        ctx.localizedFallbackTitle = "使用设备密码"
        var evalErr: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &evalErr) else {
            let fallbackError = evalErr ?? NSError(
                domain: LAError.errorDomain,
                code: LAError.passcodeNotSet.rawValue,
                userInfo: [NSLocalizedDescriptionKey: "设备未设置密码或生物识别，无法启用锁定。"]
            )
            return .failure(fallbackError)
        }

        do {
            let success = try await ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            if success {
                return .success(())
            }
            return .failure(NSError(
                domain: LAError.errorDomain,
                code: LAError.authenticationFailed.rawValue,
                userInfo: [NSLocalizedDescriptionKey: "身份验证未通过。"]
            ))
        } catch {
            return .failure(error)
        }
    }
}

@MainActor
@Observable
final class AppLockController {
    private static let enabledDefaultsKey = "khua.mobile.faceIDLockEnabled"

    private(set) var isLockEnabled: Bool
    private(set) var isLocked: Bool
    private(set) var isPrivacyCurtainVisible: Bool
    private(set) var isAuthenticating = false
    private(set) var lastAuthError: String?

    var biometryDisplayName: String { authenticator.biometryDisplayName }

    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let authenticator: any BiometricAuthenticating

    init(
        userDefaults: UserDefaults = .standard,
        authenticator: any BiometricAuthenticating = LocalAuthBiometricAuthenticator()
    ) {
        self.userDefaults = userDefaults
        self.authenticator = authenticator
        let enabled = userDefaults.bool(forKey: Self.enabledDefaultsKey)
        self.isLockEnabled = enabled
        self.isLocked = enabled
        self.isPrivacyCurtainVisible = enabled
    }

    @discardableResult
    func setLockEnabled(_ enabled: Bool) async -> Bool {
        if enabled == isLockEnabled {
            return true
        }
        guard !isAuthenticating else { return false }

        isAuthenticating = true
        let reason = enabled ? "验证身份以开启私密锁定" : "验证身份以关闭私密锁定"
        let result = await authenticator.authenticate(reason: reason)
        isAuthenticating = false

        switch result {
        case .success:
            isLockEnabled = enabled
            userDefaults.set(enabled, forKey: Self.enabledDefaultsKey)
            lastAuthError = nil
            if !enabled {
                isLocked = false
                isPrivacyCurtainVisible = false
            }
            return true
        case .failure(let error):
            lastAuthError = error.localizedDescription
            return false
        }
    }

    func unlock() async {
        guard isLockEnabled, isLocked, !isAuthenticating else { return }
        isAuthenticating = true
        let result = await authenticator.authenticate(reason: "解锁 Khua 私密视频库")
        isAuthenticating = false

        switch result {
        case .success:
            isLocked = false
            isPrivacyCurtainVisible = false
            lastAuthError = nil
        case .failure(let error):
            lastAuthError = error.localizedDescription
            isLocked = true
            isPrivacyCurtainVisible = true
        }
    }

    func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .active:
            if !isLockEnabled || !isLocked {
                isPrivacyCurtainVisible = false
            } else {
                Task {
                    await unlock()
                }
            }
        case .inactive:
            if isLockEnabled && !isAuthenticating {
                isPrivacyCurtainVisible = true
            }
        case .background:
            if isLockEnabled {
                isLocked = true
                isPrivacyCurtainVisible = true
            }
        @unknown default:
            break
        }
    }

    func handleProtectedDataWillBecomeUnavailable() {
        guard isLockEnabled else { return }
        isLocked = true
        isPrivacyCurtainVisible = true
    }
}
