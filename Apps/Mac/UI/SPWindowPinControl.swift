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

/// Compact, low-contrast pin button anchored to the top-right corner of the video view.
@MainActor
final class SPWindowPinButton: NSButton {
    static let buttonSize: CGFloat = 22
    static let symbolPointSize: CGFloat = 10.5
    static let rightMargin: CGFloat = 10
    static let topGap: CGFloat = 6

    var onToggle: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?

    private(set) var isPinned = false
    private(set) var isHovered = false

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

        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        refusesFirstResponder = true

        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 0.5

        let subtleShadow = NSShadow()
        subtleShadow.shadowColor = NSColor(white: 0, alpha: 0.35)
        subtleShadow.shadowBlurRadius = 2
        subtleShadow.shadowOffset = NSSize(width: 0, height: -0.5)
        shadow = subtleShadow

        alphaValue = 0
        isHidden = true

        target = self
        action = #selector(buttonTapped)
        setAccessibilityRole(.checkBox)
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SPWindowPinButton: no coder path") }

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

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

    func place(in parentBounds: NSRect, topInset: CGFloat) {
        let topOffset = max(topInset, 6) + Self.topGap
        frame = NSRect(
            x: parentBounds.width - Self.rightMargin - Self.buttonSize,
            y: parentBounds.height - topOffset - Self.buttonSize,
            width: Self.buttonSize,
            height: Self.buttonSize
        ).integral
    }

    func setPinned(_ pinned: Bool) {
        guard isPinned != pinned else { return }
        isPinned = pinned
        applyAppearance()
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
            image = NSImage(systemSymbolName: name, accessibilityDescription: isPinned ? unpinToolTip : pinToolTip)?
                .withSymbolConfiguration(cfg)
        }

        let label = isPinned ? unpinToolTip : pinToolTip
        toolTip = label
        setAccessibilityLabel(label)
        setAccessibilityValue(isPinned ? 1 : 0)

        let tint: NSColor
        let bgColor: CGColor?
        let borderColor: CGColor?

        if isHovered {
            tint = NSColor(white: 1, alpha: 0.96)
            bgColor = NSColor(white: 0, alpha: 0.42).cgColor
            borderColor = NSColor(white: 1, alpha: 0.22).cgColor
        } else if isPinned {
            tint = NSColor(white: 1, alpha: 0.78)
            bgColor = NSColor(white: 0, alpha: 0.28).cgColor
            borderColor = NSColor(white: 1, alpha: 0.14).cgColor
        } else {
            tint = NSColor(white: 1, alpha: 0.36)
            bgColor = nil
            borderColor = nil
        }

        contentTintColor = tint
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = bgColor
        layer?.borderColor = borderColor
        CATransaction.commit()
    }

    @objc private func buttonTapped() {
        onToggle?()
    }
}
