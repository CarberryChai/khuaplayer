import AppKit
import QuartzCore

/// Pure value-type state governing the always-on-top window level and top-right pin button visibility.
struct SPWindowPinState: Equatable, Sendable {
    var isPinned = false
    var hasMediaSession = false
    var isFullScreen = false
    var isDrawerOpen = false
    var isChromeVisible = false

    var shouldFloatWindow: Bool {
        hasMediaSession && isPinned && !isFullScreen
    }

    var effectiveWindowLevel: NSWindow.Level {
        shouldFloatWindow ? .floating : .normal
    }

    var isButtonEligible: Bool {
        hasMediaSession && !isFullScreen && !isDrawerOpen
    }

    var isButtonVisible: Bool {
        isButtonEligible && isChromeVisible
    }

    var canToggle: Bool {
        hasMediaSession && !isFullScreen
    }

    mutating func togglePinned() {
        guard canToggle else { return }
        isPinned.toggle()
    }

    mutating func resetForClosedSession() {
        isPinned = false
        hasMediaSession = false
        isDrawerOpen = false
        isChromeVisible = false
    }
}

private final class SPPinGlyphView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Compact, pure-icon pin button hugging the top-right corner of the video view.
@MainActor
final class SPWindowPinButton: NSButton {
    static let buttonSize: CGFloat = 20
    static let symbolPointSize: CGFloat = 11
    static let rightMargin: CGFloat = 6
    static let topMargin: CGFloat = 6
    static let unpinnedAngleRadians: CGFloat = -.pi / 4

    var onToggle: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?

    private(set) var isPinned = false
    private(set) var isHovered = false
    var iconRotationRadians: CGFloat { isPinned ? 0 : Self.unpinnedAngleRadians }

    private let glyphView = SPPinGlyphView()
    private let pinToolTip: String
    private let unpinToolTip: String
    private var hoverArea: NSTrackingArea?
    private var visibilityToken: UInt64 = 0
    private var targetVisible = false
    private var renderedSymbolPinned: Bool?

    init(pinToolTip: String = "Float on Top", unpinToolTip: String = "Unpin Window") {
        self.pinToolTip = pinToolTip
        self.unpinToolTip = unpinToolTip
        super.init(frame: NSRect(x: 0, y: 0, width: Self.buttonSize, height: Self.buttonSize))

        title = ""
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        refusesFirstResponder = true

        wantsLayer = true
        layer?.masksToBounds = false
        layer?.backgroundColor = nil
        layer?.borderColor = nil

        glyphView.frame = bounds
        glyphView.imageScaling = .scaleNone
        glyphView.imageAlignment = .alignCenter
        glyphView.isEditable = false
        glyphView.wantsLayer = true
        glyphView.layer?.masksToBounds = false

        let subtleShadow = NSShadow()
        subtleShadow.shadowColor = NSColor(white: 0, alpha: 0.40)
        subtleShadow.shadowBlurRadius = 2
        subtleShadow.shadowOffset = NSSize(width: 0, height: -0.5)
        glyphView.shadow = subtleShadow
        addSubview(glyphView)

        alphaValue = 0
        isHidden = true

        target = self
        action = #selector(buttonTapped)
        setAccessibilityRole(.checkBox)
        applyAppearance()
        applyRotation(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SPWindowPinButton: no coder path") }

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        glyphView.frame = bounds
        applyRotation(animated: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea {
            removeTrackingArea(hoverArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited],
            owner: self
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        applyAppearance()
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        applyAppearance()
        onHoverChanged?(false)
    }

    func place(in parentBounds: NSRect) {
        frame = NSRect(
            x: parentBounds.width - Self.rightMargin - Self.buttonSize,
            y: parentBounds.height - Self.topMargin - Self.buttonSize,
            width: Self.buttonSize,
            height: Self.buttonSize
        ).integral
        glyphView.frame = bounds
        applyRotation(animated: false)
    }

    func setPinned(_ pinned: Bool, animated: Bool = false) {
        guard isPinned != pinned else { return }
        isPinned = pinned
        applyAppearance()
        applyRotation(animated: animated)
    }

    func setOverlayVisible(_ visible: Bool, animated: Bool) {
        if visible == targetVisible, isHidden == !visible, alphaValue == (visible ? 1 : 0) {
            return
        }
        targetVisible = visible
        visibilityToken &+= 1
        let token = visibilityToken

        if !visible, isHovered {
            isHovered = false
            applyAppearance()
        }

        let shouldAnimate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if visible {
            isHidden = false
            if shouldAnimate {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.14
                    animator().alphaValue = 1
                }
            } else {
                alphaValue = 1
            }
        } else {
            if shouldAnimate {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.22
                    animator().alphaValue = 0
                }, completionHandler: { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.visibilityToken == token, !self.targetVisible else { return }
                        self.isHidden = true
                    }
                })
            } else {
                alphaValue = 0
                isHidden = true
            }
        }
    }

    private func applyAppearance() {
        if renderedSymbolPinned != isPinned {
            renderedSymbolPinned = isPinned
            let name = isPinned ? "pin.fill" : "pin"
            let weight: NSFont.Weight = isPinned ? .medium : .regular
            let cfg = NSImage.SymbolConfiguration(pointSize: Self.symbolPointSize, weight: weight)
            glyphView.image = NSImage(systemSymbolName: name, accessibilityDescription: isPinned ? unpinToolTip : pinToolTip)?
                .withSymbolConfiguration(cfg)
        }

        let label = isPinned ? unpinToolTip : pinToolTip
        toolTip = label
        setAccessibilityLabel(label)
        setAccessibilityValue(isPinned ? 1 : 0)

        let tint: NSColor
        if isHovered {
            tint = NSColor(white: 1, alpha: 0.98)
        } else if isPinned {
            tint = NSColor(white: 1, alpha: 0.82)
        } else {
            tint = NSColor(white: 1, alpha: 0.38)
        }

        glyphView.contentTintColor = tint
    }

    private func applyRotation(animated: Bool) {
        guard let glyphLayer = glyphView.layer else { return }
        let targetTransform = makeRotationTransform(radians: iconRotationRadians)
        let shouldAnimate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if shouldAnimate {
            let fromTransform = glyphLayer.presentation()?.transform ?? glyphLayer.transform
            let anim = CABasicAnimation(keyPath: "transform")
            anim.fromValue = NSValue(caTransform3D: fromTransform)
            anim.toValue = NSValue(caTransform3D: targetTransform)
            anim.duration = 0.16
            anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            glyphLayer.add(anim, forKey: "pinRotation")
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glyphLayer.transform = targetTransform
        CATransaction.commit()
    }

    private func makeRotationTransform(radians: CGFloat) -> CATransform3D {
        guard radians != 0 else { return CATransform3DIdentity }
        let cx = glyphView.bounds.midX
        let cy = glyphView.bounds.midY
        var t = CATransform3DMakeTranslation(cx, cy, 0)
        t = CATransform3DRotate(t, radians, 0, 0, 1)
        t = CATransform3DTranslate(t, -cx, -cy, 0)
        return t
    }

    @objc private func buttonTapped() {
        onToggle?()
    }
}
