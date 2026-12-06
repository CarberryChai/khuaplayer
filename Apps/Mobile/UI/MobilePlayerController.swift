import AVFoundation
import Foundation
import MediaPlayer
import Observation
import SwiftUI
import UIKit

struct MobileAudioTrack: Identifiable, Hashable {
    let id: Int
    let title: String
}

enum MobileAspectOption: Int, CaseIterable, Identifiable {
    case original = 0
    case sixteenNine = 1
    case fourThree = 2
    case stretch = 3
    case fill = 4

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .original: "Original"
        case .sixteenNine: "16:9"
        case .fourThree: "4:3"
        case .stretch: "Stretch"
        case .fill: "Fill"
        }
    }
}

@MainActor
@Observable
final class MobilePlayerController: NSObject, SPPlayerCoreDelegate {
    private(set) var title: String
    private(set) var state: SPPlayerState = .idle
    private(set) var position: Double = 0
    private(set) var duration: Double = 0
    private(set) var errorMessage: String?
    private(set) var hdrDescription: String?
    private(set) var xdrAvailable = false
    private(set) var xdrEnabled = false
    private(set) var playbackRate: Double = 1.0
    private(set) var aspectOption: MobileAspectOption = .original
    private(set) var audioTracks: [MobileAudioTrack] = []
    private(set) var currentAudioTrackIndex: Int = -1
    private(set) var isScrubbing = false

    @ObservationIgnored private let source: SPMediaSource
    @ObservationIgnored private let progressStore: PlaybackProgressStore
    @ObservationIgnored private let appLockController: AppLockController
    @ObservationIgnored private var core: SPPlayerCore?
    @ObservationIgnored private var displayEnvironment: SPIOSDisplayEnvironment?
    @ObservationIgnored private var lastCoarseSeekTime: CFAbsoluteTime = 0
    @ObservationIgnored private var lastProgressSaveTime: CFAbsoluteTime = 0
    @ObservationIgnored private var remoteCommandTargetsRegistered = false

    var isPlaying: Bool { state == .playing }
    var isOpening: Bool { state == .opening }

    init(
        title: String,
        source: SPMediaSource,
        progressStore: PlaybackProgressStore,
        appLockController: AppLockController
    ) {
        self.title = title
        self.source = source
        self.progressStore = progressStore
        self.appLockController = appLockController
        super.init()
    }

    func attach(to view: SPMetalCanvasView) {
        guard core == nil else { return }
        let env = SPIOSDisplayEnvironment(view: view)
        let playerCore = SPPlayerCore(metalLayer: view.metalLayer, display: env, previewMode: false)
        playerCore.delegate = self
        self.displayEnvironment = env
        self.core = playerCore

        registerRemoteCommands()
        openSource()
    }

    func openSource() {
        guard let core else { return }
        errorMessage = nil
        let resumeSec = progressStore.resumePosition(for: source)
        do {
            if let resumeSec {
                position = resumeSec
                try core.open(source, startAt: resumeSec)
            } else {
                try core.open(source)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func togglePlayPause() {
        if isPlaying {
            persistProgress(force: true)
        }
        core?.togglePlayPause()
    }

    func play() {
        core?.play()
    }

    func pause() {
        persistProgress(force: true)
        core?.pause()
    }

    func seek(by deltaSeconds: Double) {
        let clamped = clampTime(position + deltaSeconds)
        position = clamped
        core?.seek(to: clamped, precise: false)
        persistProgress(force: true)
        publishNowPlayingInfo()
    }

    func beginScrub() {
        isScrubbing = true
    }

    func updateScrub(to seconds: Double) {
        let clamped = clampTime(seconds)
        position = clamped
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastCoarseSeekTime >= 0.06 {
            lastCoarseSeekTime = now
            core?.seek(to: clamped, precise: false)
        }
    }

    func endScrub(at seconds: Double) {
        let clamped = clampTime(seconds)
        position = clamped
        isScrubbing = false
        core?.seek(to: clamped, precise: true)
        persistProgress(force: true)
        publishNowPlayingInfo()
    }

    func setRate(_ rate: Double) {
        playbackRate = rate
        core?.setPlaybackRate(rate)
        publishNowPlayingInfo()
    }

    func setAspect(_ option: MobileAspectOption) {
        aspectOption = option
        core?.setAspectMode(option.rawValue)
    }

    func toggleXDR() {
        guard let core, xdrAvailable else { return }
        core.xdrEnabled = !core.xdrEnabled
        xdrEnabled = core.xdrEnabled
    }

    func selectAudioTrack(_ index: Int) {
        core?.selectAudioTrack(at: index)
        currentAudioTrackIndex = index
    }

    func handleLayoutChange() {
        core?.notePausedLayoutChange()
    }

    func handleDisplayChange() {
        core?.displayScreenChanged()
    }

    func handleScenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            if !appLockController.isLocked {
                core?.setWindowVisibleForRendering(true)
            }
        case .inactive:
            persistProgress(force: true)
            core?.setWindowVisibleForRendering(false)
        case .background:
            handleScreenLockedOrBackgrounded()
        @unknown default:
            break
        }
    }

    func handleScreenLockedOrBackgrounded() {
        if isPlaying {
            pause()
        } else {
            persistProgress(force: true)
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        core?.setWindowVisibleForRendering(false)
    }

    func close() {
        persistProgress(force: true)
        UIApplication.shared.isIdleTimerDisabled = false
        unregisterRemoteCommands()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        core?.closeMediaSession()
        core?.clearVideoSurface()
        core?.delegate = nil
        core = nil
        displayEnvironment = nil
    }

    static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }

    // MARK: - SPPlayerCoreDelegate

    func playerCore(_ core: SPPlayerCore, didChange state: SPPlayerState) {
        self.state = state
        UIApplication.shared.isIdleTimerDisabled = (state == .playing)
        if state == .ended {
            progressStore.clearProgress(for: source)
        } else if state == .paused {
            persistProgress(force: true)
        }
        refreshTrackAndFormatMetadata()
        publishNowPlayingInfo()
    }

    func playerCore(_ core: SPPlayerCore, didUpdatePosition position: Double, duration: Double) {
        if !isScrubbing {
            self.position = position
        }
        self.duration = duration
        if !isScrubbing {
            persistProgress(force: false)
        }
        refreshTrackAndFormatMetadata()
        publishNowPlayingInfo()
    }

    func playerCore(_ core: SPPlayerCore, didFailWithError error: any Error) {
        errorMessage = error.localizedDescription
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func playerCoreDidChangeXDRAvailability(_ core: SPPlayerCore) {
        xdrAvailable = core.xdrAvailable
        xdrEnabled = core.xdrEnabled
    }

    private func persistProgress(force: Bool) {
        guard duration > 0, position.isFinite else { return }
        let nearEnd = duration > 10.0 && position >= duration - 5.0
        guard position >= 3.0 || nearEnd else { return }
        let now = CFAbsoluteTimeGetCurrent()
        if !force && !nearEnd && (now - lastProgressSaveTime < 2.0) {
            return
        }
        lastProgressSaveTime = now
        progressStore.recordProgress(for: source, position: position, duration: duration)
    }

    private func refreshTrackAndFormatMetadata() {
        guard let core else { return }
        hdrDescription = core.hdrDescription
        xdrAvailable = core.xdrAvailable
        xdrEnabled = core.xdrEnabled
        playbackRate = core.playbackRate
        currentAudioTrackIndex = core.currentAudioTrackIndex

        let rawTracks = core.audioTrackList
        audioTracks = rawTracks.compactMap { dict in
            guard let idx = dict["index"] as? Int else { return nil }
            let trackTitle = (dict["title"] as? String) ?? "Track \(idx)"
            return MobileAudioTrack(id: idx, title: trackTitle)
        }
    }

    private func clampTime(_ seconds: Double) -> Double {
        let upper = max(duration, 0)
        if upper <= 0 { return max(0, seconds) }
        return min(max(0, seconds), upper)
    }

    private func publishNowPlayingInfo() {
        if appLockController.isLockEnabled || appLockController.isLocked {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? playbackRate : 0.0
        ]
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func registerRemoteCommands() {
        guard !remoteCommandTargetsRegistered else { return }
        remoteCommandTargetsRegistered = true
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.play() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            Task { @MainActor in
                self?.endScrub(at: posEvent.positionTime)
            }
            return .success
        }
    }

    private func unregisterRemoteCommands() {
        guard remoteCommandTargetsRegistered else { return }
        remoteCommandTargetsRegistered = false
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.removeTarget(nil)
        center.pauseCommand.removeTarget(nil)
        center.togglePlayPauseCommand.removeTarget(nil)
        center.changePlaybackPositionCommand.removeTarget(nil)
    }
}
