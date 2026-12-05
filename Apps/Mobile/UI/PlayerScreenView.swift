import SwiftUI

struct PlayerScreenView: View {
    let request: PlaybackRequest
    let progressStore: PlaybackProgressStore
    let onDismiss: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var controller: MobilePlayerController
    @State private var showHUD = true
    @State private var hideTask: Task<Void, Never>?

    @State private var isSwipeSeeking = false
    @State private var swipeStartPosition: Double = 0
    @State private var swipeTargetPosition: Double = 0
    @State private var swipeDeltaSeconds: Double = 0

    private let rates: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    init(
        request: PlaybackRequest,
        progressStore: PlaybackProgressStore,
        onDismiss: @escaping () -> Void
    ) {
        self.request = request
        self.progressStore = progressStore
        self.onDismiss = onDismiss
        _controller = State(
            initialValue: MobilePlayerController(
                title: request.title,
                source: request.source,
                progressStore: progressStore
            )
        )
    }

    var body: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height

            ZStack {
                Color.black.ignoresSafeArea()

                MetalVideoHostView(controller: controller)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { location in
                        if location.x < geo.size.width * 0.4 {
                            controller.seek(by: -10)
                        } else if location.x > geo.size.width * 0.6 {
                            controller.seek(by: 10)
                        } else {
                            controller.togglePlayPause()
                        }
                        scheduleHUDAutoHide()
                    }
                    .onTapGesture {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showHUD.toggle()
                        }
                        if showHUD { scheduleHUDAutoHide() }
                    }
                    .gesture(horizontalSwipeSeekGesture(canvasWidth: geo.size.width))

                if controller.isOpening {
                    ProgressView("Opening…")
                        .tint(.white)
                        .foregroundStyle(.white)
                        .padding(16)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }

                if isSwipeSeeking {
                    swipeSeekOverlay
                }

                if let errorMessage = controller.errorMessage {
                    errorOverlay(errorMessage)
                }

                if showHUD && controller.errorMessage == nil {
                    hudOverlay(isLandscape: isLandscape)
                        .transition(.opacity)
                }

                if let toast = controller.statusToast, !isSwipeSeeking {
                    VStack {
                        Spacer()
                        Text(toast)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.black.opacity(0.68), in: Capsule())
                            .padding(.bottom, showHUD ? (isLandscape ? 112 : 128) : 32)
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
        }
        .statusBarHidden(!showHUD)
        .environment(\.colorScheme, .dark)
        .onAppear {
            scheduleHUDAutoHide()
        }
        .onChange(of: scenePhase) { _, phase in
            controller.handleSceneActiveChanged(phase == .active)
        }
        .onDisappear {
            hideTask?.cancel()
            MobileOrientationController.restoreBrowserDefault()
            controller.close()
        }
    }

    private func horizontalSwipeSeekGesture(canvasWidth: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 20, coordinateSpace: .local)
            .onChanged { value in
                guard controller.duration > 0 else { return }
                if !isSwipeSeeking {
                    let dx = abs(value.translation.width)
                    let dy = abs(value.translation.height)
                    guard dx > 18, dx > dy * 1.2 else { return }
                    isSwipeSeeking = true
                    swipeStartPosition = controller.position
                    hideTask?.cancel()
                    controller.beginScrub()
                }
                let span = min(max(controller.duration * 0.25, 30.0), 120.0)
                let delta = Double(value.translation.width / max(canvasWidth, 1)) * span
                let target = min(max(0, swipeStartPosition + delta), controller.duration)
                swipeTargetPosition = target
                swipeDeltaSeconds = target - swipeStartPosition
                controller.updateScrub(to: target)
            }
            .onEnded { _ in
                guard isSwipeSeeking else { return }
                let target = swipeTargetPosition
                isSwipeSeeking = false
                controller.endScrub(at: target)
                if showHUD {
                    scheduleHUDAutoHide()
                }
            }
    }

    private var swipeSeekOverlay: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: swipeDeltaSeconds >= 0 ? "forward.fill" : "backward.fill")
                    .font(.subheadline.weight(.semibold))
                let sign = swipeDeltaSeconds >= 0 ? "+" : ""
                Text("\(sign)\(Int(swipeDeltaSeconds.rounded()))s")
                    .font(.headline.monospacedDigit())
            }
            Text("\(MobilePlayerController.formatTime(swipeTargetPosition)) / \(MobilePlayerController.formatTime(controller.duration))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.white.opacity(0.85))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 12))
        .allowsHitTesting(false)
    }

    private func hudOverlay(isLandscape: Bool) -> some View {
        VStack {
            topBar
            Spacer()
            bottomControls(isLandscape: isLandscape)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            LinearGradient(
                colors: [.black.opacity(0.65), .clear, .clear, .black.opacity(0.78)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)
        )
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                MobileOrientationController.restoreBrowserDefault()
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.white.opacity(0.16), in: Circle())
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(controller.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if let hdr = controller.hdrDescription, !hdr.isEmpty {
                    Text(hdr)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                }
            }

            Spacer()

            if controller.xdrAvailable {
                Button {
                    controller.toggleXDR()
                    scheduleHUDAutoHide()
                } label: {
                    Text(controller.xdrEnabled ? "XDR On" : "XDR")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            controller.xdrEnabled ? Color.yellow.opacity(0.9) : Color.white.opacity(0.16),
                            in: Capsule()
                        )
                        .foregroundStyle(controller.xdrEnabled ? .black : .white)
                }
            }

            if !controller.audioTracks.isEmpty {
                Menu {
                    ForEach(controller.audioTracks) { track in
                        Button {
                            controller.selectAudioTrack(track.id)
                            scheduleHUDAutoHide()
                        } label: {
                            if track.id == controller.currentAudioTrackIndex {
                                Label(track.title, systemImage: "checkmark")
                            } else {
                                Text(track.title)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "waveform")
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(.white.opacity(0.16), in: Circle())
                }
            }

            Menu {
                Section("Playback Speed") {
                    ForEach(rates, id: \.self) { r in
                        Button {
                            controller.setRate(r)
                            scheduleHUDAutoHide()
                        } label: {
                            let label = r == 1.0 ? "1.0x (Normal)" : String(format: "%.2gx", r)
                            if abs(controller.playbackRate - r) < 0.01 {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                }
                Section("Aspect Ratio") {
                    ForEach(MobileAspectOption.allCases) { option in
                        Button {
                            controller.setAspect(option)
                            scheduleHUDAutoHide()
                        } label: {
                            if controller.aspectOption == option {
                                Label(option.label, systemImage: "checkmark")
                            } else {
                                Text(option.label)
                            }
                        }
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.white.opacity(0.16), in: Circle())
            }
        }
    }

    private func bottomControls(isLandscape: Bool) -> some View {
        VStack(spacing: 8) {
            Slider(
                value: Binding(
                    get: { controller.position },
                    set: { controller.updateScrub(to: $0) }
                ),
                in: 0...max(controller.duration, 1),
                onEditingChanged: { editing in
                    if editing {
                        controller.beginScrub()
                        hideTask?.cancel()
                    } else {
                        controller.endScrub(at: controller.position)
                        scheduleHUDAutoHide()
                    }
                }
            )
            .tint(.white)

            HStack {
                Text(MobilePlayerController.formatTime(controller.position))
                Spacer()
                Text(MobilePlayerController.formatTime(controller.duration))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.white.opacity(0.85))

            HStack(spacing: 12) {
                Button {
                    controller.toggleProgressMemory()
                    scheduleHUDAutoHide()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.subheadline.weight(.semibold))
                        Text("记忆")
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        controller.isProgressMemoryEnabled
                            ? Color.accentColor.opacity(0.85)
                            : Color.white.opacity(0.16),
                        in: Capsule()
                    )
                    .foregroundStyle(.white.opacity(controller.isProgressMemoryEnabled ? 1.0 : 0.72))
                }
                .accessibilityLabel(controller.isProgressMemoryEnabled ? "关闭播放进度记忆" : "开启播放进度记忆")

                Spacer()

                HStack(spacing: 24) {
                    Button {
                        controller.seek(by: -10)
                        scheduleHUDAutoHide()
                    } label: {
                        Image(systemName: "gobackward.10")
                            .font(.title2.weight(.medium))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                    }
                    .accessibilityLabel("Rewind 10 seconds")

                    Button {
                        controller.togglePlayPause()
                        scheduleHUDAutoHide()
                    } label: {
                        Image(systemName: controller.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 42))
                            .foregroundStyle(.white)
                    }
                    .accessibilityLabel(controller.isPlaying ? "Pause" : "Play")

                    Button {
                        controller.seek(by: 10)
                        scheduleHUDAutoHide()
                    } label: {
                        Image(systemName: "goforward.10")
                            .font(.title2.weight(.medium))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                    }
                    .accessibilityLabel("Forward 10 seconds")
                }

                Spacer()

                Button {
                    MobileOrientationController.setFullscreen(!isLandscape)
                    scheduleHUDAutoHide()
                } label: {
                    Image(systemName: isLandscape
                          ? "arrow.down.right.and.arrow.up.left"
                          : "arrow.up.left.and.arrow.down.right")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .background(.white.opacity(0.16), in: Circle())
                }
                .accessibilityLabel(isLandscape ? "退出全屏" : "全屏")
            }
        }
        .padding(.bottom, isLandscape ? 4 : 8)
    }

    private func errorOverlay(_ message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.largeTitle)
                .foregroundStyle(.yellow)
            Text("Unable to Play Media")
                .font(.headline)
                .foregroundStyle(.white)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.8))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            HStack(spacing: 12) {
                Button("Close", role: .cancel) {
                    MobileOrientationController.restoreBrowserDefault()
                    onDismiss()
                }
                .buttonStyle(.bordered)
                .tint(.white)

                Button("Retry") {
                    controller.openSource()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .padding()
    }

    private func scheduleHUDAutoHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, controller.isPlaying, !controller.isScrubbing, !isSwipeSeeking else {
                return
            }
            withAnimation(.easeInOut(duration: 0.25)) {
                showHUD = false
            }
        }
    }
}
