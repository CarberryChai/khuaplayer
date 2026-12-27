import SwiftUI
import UIKit

struct PhotoGallerySelection: Identifiable {
    let id = UUID()
    let items: [LocalMediaItem]
    let initialIndex: Int
}

struct PhotoGalleryView: View {
    let selection: PhotoGallerySelection
    let onDismiss: (_ animated: Bool) -> Void

    @State private var currentItemID: URL?
    @State private var showChrome = true
    @State private var isCurrentPageZoomed = false
    @State private var isDraggingDismiss = false
    @State private var isDismissing = false
    @State private var dragOffset: CGFloat = 0

    init(selection: PhotoGallerySelection, onDismiss: @escaping (_ animated: Bool) -> Void) {
        self.selection = selection
        self.onDismiss = onDismiss
        let fallbackIndex = min(max(selection.initialIndex, 0), max(selection.items.count - 1, 0))
        let initialID = selection.items.indices.contains(fallbackIndex) ? selection.items[fallbackIndex].id : nil
        _currentItemID = State(initialValue: initialID)
    }

    private var currentIndex: Int {
        if let currentItemID, let index = selection.items.firstIndex(where: { $0.id == currentItemID }) {
            return index
        }
        return min(max(selection.initialIndex, 0), max(selection.items.count - 1, 0))
    }

    private var currentItem: LocalMediaItem? {
        let index = currentIndex
        return selection.items.indices.contains(index) ? selection.items[index] : nil
    }

    var body: some View {
        GeometryReader { safeProxy in
            let dragProgress = min(1, dragOffset / max(safeProxy.size.height * 0.5, 1))
            let chromeOpacity = showChrome ? max(0, 1 - dragProgress * 3) : 0

            ZStack {
                Color.black
                    .opacity(1 - dragProgress)
                    .ignoresSafeArea()

                GeometryReader { proxy in
                    let fullSize = proxy.size
                    pager(fullSize: fullSize)
                        .scaleEffect(1 - 0.22 * dragProgress)
                        .offset(y: dragOffset)
                        .allowsHitTesting(!isDismissing)
                        .frame(width: fullSize.width, height: fullSize.height)
                        .contentShape(Rectangle())
                        .gesture(dismissGesture(fullHeight: max(fullSize.height, 1)))
                }
                .ignoresSafeArea()

                if showChrome {
                    VStack(spacing: 0) {
                        topChrome
                            .padding(.horizontal, 16)
                            .padding(.top, 8)
                        Spacer(minLength: 0)
                    }
                    .frame(width: safeProxy.size.width, height: safeProxy.size.height, alignment: .top)
                    .opacity(chromeOpacity)
                    .allowsHitTesting(!isDraggingDismiss && !isDismissing)
                    .accessibilityHidden(isDraggingDismiss || isDismissing)
                    .transition(.opacity)
                }
            }
            .frame(width: safeProxy.size.width, height: safeProxy.size.height)
            .onChange(of: currentItemID) { _, _ in
                isCurrentPageZoomed = false
            }
            .accessibilityAction(.escape) {
                onDismiss(true)
            }
        }
    }

    private func pager(fullSize: CGSize) -> some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(Array(selection.items.enumerated()), id: \.element.id) { index, item in
                    PhotoPageView(
                        item: item,
                        isActive: currentItemID == item.id,
                        isNearActive: abs(index - currentIndex) <= 1,
                        onSingleTap: {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                showChrome.toggle()
                            }
                        },
                        onZoomChanged: { zoomed in
                            guard currentItemID == item.id else { return }
                            isCurrentPageZoomed = zoomed
                        }
                    )
                    .frame(width: fullSize.width, height: fullSize.height)
                    .id(item.id)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $currentItemID)
        .scrollIndicators(.hidden)
        .scrollDisabled(isCurrentPageZoomed || isDraggingDismiss || isDismissing)
        .frame(width: fullSize.width, height: fullSize.height)
        .background(Color.clear)
    }

    private var topChrome: some View {
        HStack(spacing: 12) {
            Button {
                onDismiss(true)
            } label: {
                Image(systemName: "xmark")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(.black.opacity(0.5), in: Circle())
            }
            .accessibilityLabel("关闭")

            Text(currentItem?.name ?? "")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.middle)
                .shadow(color: .black.opacity(0.5), radius: 3, y: 1)

            Spacer(minLength: 8)

            Text(selection.items.isEmpty ? "0 / 0" : "\(currentIndex + 1) / \(selection.items.count)")
                .font(.subheadline.weight(.medium).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.black.opacity(0.5), in: Capsule())
        }
    }

    private func dismissGesture(fullHeight: CGFloat) -> PhotoDismissPanGesture {
        PhotoDismissPanGesture(
            isEnabled: !isCurrentPageZoomed && !isDismissing,
            onChanged: { recognizer in
                handleDismissPanChanged(recognizer)
            },
            onEnded: { recognizer in
                handleDismissPanEnded(recognizer, fullHeight: fullHeight)
            }
        )
    }

    private func handleDismissPanChanged(_ recognizer: UIPanGestureRecognizer) {
        guard !isDismissing, let view = recognizer.view else { return }
        let translation = recognizer.translation(in: view)
        if !isDraggingDismiss {
            let velocity = recognizer.velocity(in: view)
            guard translation.y > 0 || velocity.y > 0 else { return }
            isDraggingDismiss = true
        }
        dragOffset = max(0, translation.y)
    }

    private func handleDismissPanEnded(_ recognizer: UIPanGestureRecognizer, fullHeight: CGFloat) {
        guard !isDismissing else { return }
        guard recognizer.state == .ended, let view = recognizer.view else {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                dragOffset = 0
            }
            isDraggingDismiss = false
            return
        }

        let translation = recognizer.translation(in: view)
        let velocity = recognizer.velocity(in: view)
        let projected = translation.y + velocity.y * 0.22
        let threshold = max(110, fullHeight * 0.16)

        let shouldDismiss = projected > threshold || (velocity.y >= 0 && translation.y > threshold)

        if shouldDismiss {
            isDismissing = true
            withAnimation(.easeIn(duration: 0.2)) {
                dragOffset = fullHeight
            } completion: {
                onDismiss(false)
            }
        } else {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                dragOffset = 0
            }
            isDraggingDismiss = false
        }
    }
}

private struct PhotoDismissPanGesture: UIGestureRecognizerRepresentable {
    let isEnabled: Bool
    let onChanged: (UIPanGestureRecognizer) -> Void
    let onEnded: (UIPanGestureRecognizer) -> Void

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isEnabled = true
        var onChanged: ((UIPanGestureRecognizer) -> Void)?
        var onEnded: ((UIPanGestureRecognizer) -> Void)?

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard isEnabled, let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: pan.view)
            return velocity.y > 0 && abs(velocity.y) > abs(velocity.x) * 1.1
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard isEnabled,
                  let otherPan = otherGestureRecognizer as? UIPanGestureRecognizer,
                  otherPan !== gestureRecognizer
            else { return false }
            return true
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator()
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let recognizer = UIPanGestureRecognizer()
        recognizer.maximumNumberOfTouches = 1
        recognizer.delegate = context.coordinator
        context.coordinator.isEnabled = isEnabled
        context.coordinator.onChanged = onChanged
        context.coordinator.onEnded = onEnded
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        context.coordinator.isEnabled = isEnabled
        context.coordinator.onChanged = onChanged
        context.coordinator.onEnded = onEnded
        if recognizer.delegate !== context.coordinator {
            recognizer.delegate = context.coordinator
        }
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        switch recognizer.state {
        case .possible:
            break
        case .began, .changed:
            context.coordinator.onChanged?(recognizer)
        case .ended, .cancelled, .failed:
            context.coordinator.onEnded?(recognizer)
        @unknown default:
            break
        }
    }
}

private struct PageLoadKey: Equatable {
    let id: URL
    let isNearActive: Bool
}

private struct PhotoPageView: View {
    let item: LocalMediaItem
    let isActive: Bool
    let isNearActive: Bool
    let onSingleTap: () -> Void
    let onZoomChanged: (Bool) -> Void

    @State private var fullImage: UIImage?
    @State private var didFail = false

    var body: some View {
        ZStack {
            if let fullImage {
                PhotoZoomView(
                    image: fullImage,
                    accessibilityLabel: item.name,
                    isActive: isActive,
                    onSingleTap: onSingleTap,
                    onZoomChanged: onZoomChanged
                )
            } else if didFail {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.largeTitle)
                        .foregroundStyle(.white.opacity(0.8))
                    Text("无法载入图片")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.8))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture {
                    onSingleTap()
                }
            } else {
                ZStack {
                    if let cached = LocalImageLoader.cachedThumbnail(for: item.url) {
                        Image(uiImage: cached)
                            .resizable()
                            .scaledToFit()
                    }
                    ProgressView()
                        .tint(.white)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture {
                    onSingleTap()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: PageLoadKey(id: item.id, isNearActive: isNearActive)) {
            if isNearActive {
                await loadFullImage()
            } else {
                fullImage = nil
                didFail = false
            }
        }
    }

    private func loadFullImage() async {
        if fullImage != nil { return }
        didFail = false
        let loaded = await LocalImageLoader.fullImage(for: item.url)
        guard !Task.isCancelled else { return }
        if let loaded {
            fullImage = loaded
        } else {
            didFail = true
        }
    }
}
