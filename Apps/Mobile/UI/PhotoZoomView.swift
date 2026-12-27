import SwiftUI
import UIKit

struct PhotoZoomView: UIViewRepresentable {
    let image: UIImage
    let accessibilityLabel: String
    let isActive: Bool
    let onSingleTap: () -> Void
    let onZoomChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> PhotoZoomScrollView {
        let scrollView = PhotoZoomScrollView()
        let coordinator = context.coordinator

        scrollView.delegate = coordinator
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.bouncesZoom = true
        scrollView.backgroundColor = .clear
        scrollView.isOpaque = false
        scrollView.clipsToBounds = true
        scrollView.panGestureRecognizer.isEnabled = false

        scrollView.onLayout = { [weak scrollView, weak coordinator] in
            guard let scrollView, let coordinator else { return }
            coordinator.layoutIfNeeded(for: scrollView)
        }

        let doubleTap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        let singleTap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        return scrollView
    }

    func updateUIView(_ scrollView: PhotoZoomScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.image = image
        coordinator.imageAccessibilityLabel = accessibilityLabel
        coordinator.onSingleTap = onSingleTap
        coordinator.onZoomChanged = onZoomChanged
        coordinator.isActive = isActive

        if scrollView.delegate !== coordinator {
            scrollView.delegate = coordinator
        }

        coordinator.layoutIfNeeded(for: scrollView)
        if !isActive {
            coordinator.resetZoomIfNeeded(for: scrollView)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIScrollViewDelegate {
        var image: UIImage?
        var imageAccessibilityLabel: String = ""
        var isActive: Bool = true
        var onSingleTap: (() -> Void)?
        var onZoomChanged: ((Bool) -> Void)?

        private var isZoomed = false
        private var isConfigured = false
        private var isLayingOut = false
        private var lastBoundsSize: CGSize = .zero

        func layoutIfNeeded(for scrollView: PhotoZoomScrollView) {
            guard !isLayingOut, let image else { return }
            let boundsSize = scrollView.bounds.size
            guard boundsSize.width > 0, boundsSize.height > 0 else { return }
            let imageSize = image.size
            guard imageSize.width > 0, imageSize.height > 0 else { return }

            let imageChanged = scrollView.zoomImageView?.image !== image
            let needsConfiguration = !isConfigured || imageChanged
            let boundsChanged = boundsSize != lastBoundsSize
            scrollView.zoomImageView?.accessibilityLabel = imageAccessibilityLabel
            guard needsConfiguration || boundsChanged else {
                updatePanState(for: scrollView)
                return
            }

            let minScale = min(boundsSize.width / imageSize.width, boundsSize.height / imageSize.height)
            let fillScale = max(boundsSize.width / imageSize.width, boundsSize.height / imageSize.height)
            let maxScale = max(fillScale, minScale * 4)

            isLayingOut = true
            defer { isLayingOut = false }

            let imageView: UIImageView
            if let existing = scrollView.zoomImageView {
                imageView = existing
            } else {
                imageView = UIImageView()
                imageView.contentMode = .scaleAspectFit
                imageView.backgroundColor = .clear
                imageView.isUserInteractionEnabled = false
                scrollView.addSubview(imageView)
                scrollView.zoomImageView = imageView
            }

            imageView.image = image
            imageView.accessibilityLabel = imageAccessibilityLabel
            imageView.isAccessibilityElement = true
            imageView.accessibilityTraits = .image

            scrollView.minimumZoomScale = 1
            scrollView.maximumZoomScale = 1
            scrollView.setZoomScale(1, animated: false)
            imageView.transform = .identity
            imageView.frame = CGRect(origin: .zero, size: imageSize)
            scrollView.contentInset = .zero
            scrollView.contentSize = imageSize
            scrollView.minimumZoomScale = minScale
            scrollView.maximumZoomScale = maxScale
            scrollView.setZoomScale(minScale, animated: false)
            scrollView.contentOffset = .zero

            lastBoundsSize = boundsSize
            isConfigured = true

            centerContent(in: scrollView)
            updatePanState(for: scrollView)
        }

        func resetZoomIfNeeded(for scrollView: PhotoZoomScrollView) {
            scrollView.panGestureRecognizer.isEnabled = false
            guard isConfigured else { return }
            if isZoomedScale(for: scrollView) {
                isLayingOut = true
                scrollView.setZoomScale(scrollView.minimumZoomScale, animated: false)
                isLayingOut = false
                centerContent(in: scrollView)
            }
            if isZoomed {
                setZoomed(false)
            }
        }

        private func isZoomedScale(for scrollView: UIScrollView) -> Bool {
            scrollView.minimumZoomScale > 0 &&
                scrollView.zoomScale > scrollView.minimumZoomScale * 1.01
        }

        private func centerContent(in scrollView: UIScrollView) {
            guard let image else { return }
            let boundsSize = scrollView.bounds.size
            guard boundsSize.width > 0, boundsSize.height > 0 else { return }

            let scale = scrollView.zoomScale
            let contentWidth = image.size.width * scale
            let contentHeight = image.size.height * scale
            let horizontalInset = max(0, (boundsSize.width - contentWidth) / 2)
            let verticalInset = max(0, (boundsSize.height - contentHeight) / 2)
            let insets = UIEdgeInsets(
                top: verticalInset,
                left: horizontalInset,
                bottom: verticalInset,
                right: horizontalInset
            )
            if scrollView.contentInset != insets {
                scrollView.contentInset = insets
            }

            var targetOffset = scrollView.contentOffset
            if contentWidth <= boundsSize.width {
                targetOffset.x = -horizontalInset
            }
            if contentHeight <= boundsSize.height {
                targetOffset.y = -verticalInset
            }
            if scrollView.contentOffset != targetOffset {
                scrollView.contentOffset = targetOffset
            }
        }

        private func updatePanState(for scrollView: UIScrollView) {
            guard scrollView.minimumZoomScale > 0 else { return }
            let zoomed = isZoomedScale(for: scrollView)
            let shouldEnablePan = isActive && zoomed
            if scrollView.panGestureRecognizer.isEnabled != shouldEnablePan {
                scrollView.panGestureRecognizer.isEnabled = shouldEnablePan
            }
            setZoomed(zoomed)
        }

        private func setZoomed(_ zoomed: Bool) {
            guard zoomed != isZoomed else { return }
            isZoomed = zoomed
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.onZoomChanged?(self.isZoomed)
            }
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            (scrollView as? PhotoZoomScrollView)?.zoomImageView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            guard !isLayingOut else { return }
            centerContent(in: scrollView)
            updatePanState(for: scrollView)
        }

        @objc func handleSingleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended else { return }
            onSingleTap?()
        }

        @objc func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard let scrollView = recognizer.view as? PhotoZoomScrollView,
                  let imageView = scrollView.zoomImageView,
                  let image
            else { return }

            let minScale = scrollView.minimumZoomScale
            if isZoomedScale(for: scrollView) {
                scrollView.setZoomScale(minScale, animated: true)
                return
            }

            let bounds = scrollView.bounds
            guard bounds.width > 0, bounds.height > 0, image.size.width > 0, image.size.height > 0 else {
                return
            }
            let fillScale = max(bounds.width / image.size.width, bounds.height / image.size.height)
            let targetScale = min(scrollView.maximumZoomScale, max(minScale * 2.5, fillScale))
            guard targetScale > minScale else { return }

            let rawTap = recognizer.location(in: imageView)
            let tapPoint = CGPoint(
                x: min(max(rawTap.x, 0), image.size.width),
                y: min(max(rawTap.y, 0), image.size.height)
            )
            let rectSize = CGSize(width: bounds.width / targetScale, height: bounds.height / targetScale)
            let rect = CGRect(
                x: tapPoint.x - rectSize.width / 2,
                y: tapPoint.y - rectSize.height / 2,
                width: rectSize.width,
                height: rectSize.height
            )
            scrollView.zoom(to: rect, animated: true)
        }
    }
}

final class PhotoZoomScrollView: UIScrollView {
    var zoomImageView: UIImageView?
    var onLayout: (() -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}
