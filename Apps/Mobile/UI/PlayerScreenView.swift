import SwiftUI

struct PlayerScreenView: View {
    let request: PlaybackRequest
    let onDismiss: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var controller: MobilePlayerController
    @State private var showHUD = true
    @State private var hideTask: Task<Void, Never>?

    private let rates: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    init(request: PlaybackRequest, onDismiss: @escaping () -> Void) {
        self.request = request
        self.onDismiss = onDismiss
        _controller = State(initialValue: MobilePlayerController(title: request.title, source: request.source))
    }

    var body: some View {
        GeometryReader { geo in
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

                if controller.isOpening {
                    ProgressView("Opening…")
                        .tint(.white)
                        .foregroundStyle(.white)
                        .padding(16)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }

                if let errorMessage = controller.errorMessage {
                    errorOverlay(errorMessage)
                }

                if showHUD && controller.errorMessage == nil {
                    hudOverlay
                        .transition(.opacity)
                }
            }
        }
        .statusBarHidden(!showHUD)
        .onAppear {
            scheduleHUDAutoHide()
        }
        .onChange(of: scenePhase) { _, phase in
            controller.handleSceneActiveChanged(phase == .active)
        }
        .onDisappear {
            hideTask?.cancel()
            controller.close()
        }
    }

    private var hudOverlay: some View {
        VStack {
            topBar
            Spacer()
            centerTransport
            Spacer()
            bottomScrubber
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            LinearGradient(
                colors: [.black.opacity(0.65), .clear, .clear, .black.opacity(0.75)],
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

    private var centerTransport: some View {
        HStack(spacing: 40) {
            Button {
                controller.seek(by: -10)
                scheduleHUDAutoHide()
            } label: {
                Image(systemName: "gobackward.10")
                    .font(.system(size: 30, weight: .medium))
                    .foregroundStyle(.white)
            }

            Button {
                controller.togglePlayPause()
                scheduleHUDAutoHide()
            } label: {
                Image(systemName: controller.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(.white)
            }

            Button {
                controller.seek(by: 10)
                scheduleHUDAutoHide()
            } label: {
                Image(systemName: "goforward.10")
                    .font(.system(size: 30, weight: .medium))
                    .foregroundStyle(.white)
            }
        }
    }

    private var bottomScrubber: some View {
        VStack(spacing: 6) {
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
                Text(formatDuration(controller.position))
                Spacer()
                Text(formatDuration(controller.duration))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.white.opacity(0.85))
        }
        .padding(.bottom, 8)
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
            guard !Task.isCancelled, controller.isPlaying, !controller.isScrubbing else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                showHUD = false
            }
        }
    }

    private func formatDuration(_ seconds: Double) -> String {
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
}
