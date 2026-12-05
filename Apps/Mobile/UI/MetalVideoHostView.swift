import QuartzCore
import SwiftUI
import UIKit

final class SPMetalCanvasView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    var metalLayer: CAMetalLayer {
        guard let metal = layer as? CAMetalLayer else {
            fatalError("SPMetalCanvasView backing layer must be CAMetalLayer")
        }
        return metal
    }

    var onAttach: ((SPMetalCanvasView) -> Void)?
    var onLayout: (() -> Void)?
    var onScreenChange: (() -> Void)?

    private var didAttach = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isOpaque = true
        contentMode = .redraw
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard let window else { return }
        let scale = window.screen.scale
        contentScaleFactor = scale
        metalLayer.contentsScale = scale
        updateDrawableSize()

        if !didAttach {
            didAttach = true
            onAttach?(self)
        } else {
            onScreenChange?()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateDrawableSize()
        onLayout?()
    }

    private func updateDrawableSize() {
        let scale = window?.screen.scale ?? contentScaleFactor
        guard scale > 0 else { return }
        metalLayer.contentsScale = scale
        let w = max(1, (bounds.width * scale).rounded())
        let h = max(1, (bounds.height * scale).rounded())
        let target = CGSize(width: w, height: h)
        if metalLayer.drawableSize != target {
            metalLayer.drawableSize = target
        }
    }
}

struct MetalVideoHostView: UIViewRepresentable {
    let controller: MobilePlayerController

    func makeUIView(context: Context) -> SPMetalCanvasView {
        let view = SPMetalCanvasView()
        view.onAttach = { [weak controller] canvas in
            Task { @MainActor in
                controller?.attach(to: canvas)
            }
        }
        view.onLayout = { [weak controller] in
            Task { @MainActor in
                controller?.handleLayoutChange()
            }
        }
        view.onScreenChange = { [weak controller] in
            Task { @MainActor in
                controller?.handleDisplayChange()
            }
        }
        return view
    }

    func updateUIView(_ uiView: SPMetalCanvasView, context: Context) {}
}
