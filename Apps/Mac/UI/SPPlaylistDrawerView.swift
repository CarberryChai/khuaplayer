import AppKit
import QuartzCore

private final class SPPlaylistTableView: NSTableView {
    var onActivateSelectedRow: (() -> Void)?
    var onEscape: (() -> Void)?

    override var mouseDownCanMoveWindow: Bool { false }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76:
            onActivateSelectedRow?()
        case 53:
            onEscape?()
        default:
            super.keyDown(with: event)
        }
    }
}

private final class SPPlaylistRowCellView: NSTableCellView {
    private let badgeView = NSImageView()
    private let indexLabel = NSTextField(labelWithString: "")
    private let nameLabel = NSTextField(labelWithString: "")
    private let activeBackgroundLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        activeBackgroundLayer.backgroundColor = NSColor(white: 1, alpha: 0.13).cgColor
        activeBackgroundLayer.cornerRadius = 7
        activeBackgroundLayer.isHidden = true
        activeBackgroundLayer.actions = ["bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
        layer?.addSublayer(activeBackgroundLayer)

        let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        badgeView.image = NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg)
        badgeView.contentTintColor = SPT.turboAccentColor
        badgeView.imageScaling = .scaleProportionallyDown
        badgeView.isHidden = true

        indexLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        indexLabel.textColor = NSColor(white: 1, alpha: 0.45)
        indexLabel.alignment = .right
        indexLabel.isSelectable = false

        nameLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        nameLabel.textColor = NSColor(white: 1, alpha: 0.88)
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.isSelectable = false

        addSubview(badgeView)
        addSubview(indexLabel)
        addSubview(nameLabel)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let b = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        activeBackgroundLayer.frame = b.insetBy(dx: 8, dy: 2)
        CATransaction.commit()

        let leadingX: CGFloat = 14
        let badgeW: CGFloat = 22
        indexLabel.frame = NSRect(x: leadingX, y: floor((b.height - 15) / 2), width: badgeW, height: 15)
        badgeView.frame = NSRect(x: leadingX + 3, y: floor((b.height - 16) / 2), width: 16, height: 16)

        let textX = leadingX + badgeW + 8
        let textW = max(20, b.width - textX - 14)
        nameLabel.frame = NSRect(x: textX, y: floor((b.height - 17) / 2), width: textW, height: 17)
    }

    func configure(index: Int, filename: String, isPlayingItem: Bool) {
        indexLabel.stringValue = String(format: "%02d", index + 1)
        nameLabel.stringValue = filename
        toolTip = filename

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        activeBackgroundLayer.isHidden = !isPlayingItem
        CATransaction.commit()

        badgeView.isHidden = !isPlayingItem
        indexLabel.isHidden = isPlayingItem
        if isPlayingItem {
            nameLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
            nameLabel.textColor = SPT.fgPrimary
        } else {
            nameLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
            nameLabel.textColor = NSColor(white: 1, alpha: 0.85)
        }
    }
}

/// Overlay slide-over sidebar listing sibling video files in the active folder.
@MainActor
final class SPPlaylistDrawerView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    var onSelectIndex: ((Int) -> Void)?
    var onRefresh: (() -> Void)?
    var onClose: (() -> Void)?
    var onRequestFolderAccess: (() -> Void)?

    private(set) var isOpen = false

    private let backdropView = NSVisualEffectView()
    private let borderLayer = CALayer()
    private let headerDividerLayer = CALayer()
    private let titleLabel = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let refreshButton = SPIconButton(symbol: "arrow.clockwise", pointSize: 13, size: 28)
    private let closeButton = SPIconButton(symbol: "xmark", pointSize: 13, size: 28)

    private let scrollView = NSScrollView()
    private let tableView = SPPlaylistTableView()
    private let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("playlist.file"))

    private let accessContainer = NSView()
    private let accessLabel = NSTextField(wrappingLabelWithString: "")
    private let accessButton = NSButton(title: "", target: nil, action: nil)

    private var items: [URL] = []
    private var currentIndex: Int = -1
    private var needsFolderAccess = false
    private var animationToken: UInt64 = 0

    private static let cellIdentifier = NSUserInterfaceItemIdentifier("SPPlaylistRowCellView")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        isHidden = true

        backdropView.material = .hudWindow
        backdropView.blendingMode = .withinWindow
        backdropView.state = .active
        backdropView.appearance = NSAppearance(named: .darkAqua)
        backdropView.autoresizingMask = [.width, .height]
        addSubview(backdropView)

        borderLayer.backgroundColor = NSColor(white: 1, alpha: 0.14).cgColor
        borderLayer.actions = ["bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(borderLayer)

        headerDividerLayer.backgroundColor = NSColor(white: 1, alpha: 0.10).cgColor
        headerDividerLayer.actions = ["bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(headerDividerLayer)

        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = SPT.fgPrimary
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.isSelectable = false

        countLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        countLabel.textColor = NSColor(white: 1, alpha: 0.55)
        countLabel.isSelectable = false

        refreshButton.target = self
        refreshButton.action = #selector(refreshTapped)
        closeButton.target = self
        closeButton.action = #selector(closeTapped)

        let isZH = AppLanguage.effectiveLanguage(for: AppLanguage.current)?.hasPrefix("zh") == true
        refreshButton.toolTip = isZH ? "刷新列表" : "Refresh Folder"
        closeButton.toolTip = isZH ? "收起列表" : "Close Drawer"

        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .regular
        tableView.rowHeight = 34
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.focusRingType = .none
        tableView.addTableColumn(column)
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(rowDoubleClicked)
        tableView.onActivateSelectedRow = { [weak self] in
            self?.activateSelectedRow()
        }
        tableView.onEscape = { [weak self] in
            self?.onClose?()
        }

        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.documentView = tableView

        accessLabel.font = .systemFont(ofSize: 12.5)
        accessLabel.textColor = NSColor(white: 1, alpha: 0.72)
        accessLabel.alignment = .center
        accessLabel.stringValue = isZH
            ? "需要授予当前文件夹访问权限，才能列出同一目录的视频。"
            : "Grant folder access to list other videos in this directory."

        accessButton.title = isZH ? "授权访问此文件夹" : "Grant Folder Access"
        accessButton.bezelStyle = .rounded
        accessButton.controlSize = .regular
        accessButton.target = self
        accessButton.action = #selector(grantAccessTapped)
        accessContainer.addSubview(accessLabel)
        accessContainer.addSubview(accessButton)
        accessContainer.isHidden = true

        addSubview(titleLabel)
        addSubview(countLabel)
        addSubview(refreshButton)
        addSubview(closeButton)
        addSubview(scrollView)
        addSubview(accessContainer)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    func update(directoryName: String, items: [URL], currentIndex: Int, needsFolderAccess: Bool) {
        self.items = items
        self.currentIndex = currentIndex
        self.needsFolderAccess = needsFolderAccess

        titleLabel.stringValue = directoryName
        countLabel.stringValue = "(\(items.count))"

        scrollView.isHidden = needsFolderAccess
        accessContainer.isHidden = !needsFolderAccess

        tableView.reloadData()
        syncSelectionAndScroll()
        needsLayout = true
    }

    func setOpen(_ open: Bool, in parentBounds: NSRect, animated: Bool) {
        let wasOpen = isOpen
        isOpen = open
        animationToken &+= 1
        let token = animationToken

        let width = drawerWidth(for: parentBounds)
        let targetFrame = NSRect(x: parentBounds.width - width, y: 0, width: width, height: parentBounds.height)
        let hiddenFrame = NSRect(x: parentBounds.width, y: 0, width: width, height: parentBounds.height)

        let shouldAnimate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if open {
            if !wasOpen || isHidden {
                frame = hiddenFrame
                isHidden = false
            }
            backdropView.frame = bounds
            syncSelectionAndScroll()
            if shouldAnimate {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.20
                    ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
                    animator().frame = targetFrame
                }
            } else {
                frame = targetFrame
            }
            window?.makeFirstResponder(tableView)
        } else {
            guard !isHidden else {
                frame = hiddenFrame
                return
            }
            if shouldAnimate {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.18
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                    animator().frame = hiddenFrame
                }, completionHandler: { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.animationToken == token, !self.isOpen else { return }
                        self.isHidden = true
                    }
                })
            } else {
                frame = hiddenFrame
                isHidden = true
            }
        }
    }

    func layout(in parentBounds: NSRect) {
        let width = drawerWidth(for: parentBounds)
        frame = NSRect(
            x: isOpen ? parentBounds.width - width : parentBounds.width,
            y: 0,
            width: width,
            height: parentBounds.height
        )
    }

    override func layout() {
        super.layout()
        let b = bounds
        backdropView.frame = b

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        borderLayer.frame = CGRect(x: 0, y: 0, width: 1, height: b.height)
        CATransaction.commit()

        let topClearance: CGFloat = 34
        let headerH: CGFloat = 42
        let headerBottomY = max(0, b.height - topClearance - headerH)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        headerDividerLayer.frame = CGRect(x: 12, y: headerBottomY, width: max(0, b.width - 24), height: 1)
        CATransaction.commit()

        let closeX = b.width - 12 - 28
        let btnY = headerBottomY + floor((headerH - 28) / 2)
        closeButton.frame = NSRect(x: closeX, y: btnY, width: 28, height: 28)
        refreshButton.frame = NSRect(x: closeX - 4 - 28, y: btnY, width: 28, height: 28)

        countLabel.sizeToFit()
        let countW = min(56, ceil(countLabel.frame.width))
        let maxTitleW = max(40, refreshButton.frame.minX - 16 - countW - 6)
        titleLabel.sizeToFit()
        let titleW = min(maxTitleW, ceil(titleLabel.frame.width))
        let textY = headerBottomY + floor((headerH - 18) / 2)
        titleLabel.frame = NSRect(x: 14, y: textY, width: titleW, height: 18)
        countLabel.frame = NSRect(x: titleLabel.frame.maxX + 6, y: textY + 1, width: countW, height: 15)

        let bodyFrame = NSRect(x: 0, y: 8, width: b.width, height: max(0, headerBottomY - 12))
        scrollView.frame = bodyFrame
        column.width = max(40, bodyFrame.width)

        accessContainer.frame = bodyFrame
        let labelSize = accessLabel.sizeThatFits(NSSize(width: max(120, bodyFrame.width - 40), height: 200))
        accessButton.sizeToFit()
        let groupH = labelSize.height + 14 + accessButton.frame.height
        let labelY = floor((bodyFrame.height + groupH) / 2 - labelSize.height)
        accessLabel.frame = NSRect(x: 20, y: labelY, width: max(40, bodyFrame.width - 40), height: labelSize.height)
        accessButton.frame = NSRect(
            x: floor((bodyFrame.width - accessButton.frame.width) / 2),
            y: accessLabel.frame.minY - 14 - accessButton.frame.height,
            width: accessButton.frame.width,
            height: accessButton.frame.height
        )
    }

    private func drawerWidth(for parentBounds: NSRect) -> CGFloat {
        min(310, max(230, floor(parentBounds.width * 0.34)))
    }

    private func syncSelectionAndScroll() {
        guard currentIndex >= 0, currentIndex < items.count else {
            tableView.deselectAll(nil)
            return
        }
        tableView.selectRowIndexes(IndexSet(integer: currentIndex), byExtendingSelection: false)
        if isOpen {
            tableView.scrollRowToVisible(currentIndex)
        }
    }

    // MARK: - NSTableViewDataSource & NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        items.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < items.count else { return nil }
        let view = (tableView.makeView(withIdentifier: Self.cellIdentifier, owner: self) as? SPPlaylistRowCellView)
            ?? {
                let cell = SPPlaylistRowCellView(frame: .zero)
                cell.identifier = Self.cellIdentifier
                return cell
            }()
        view.configure(
            index: row,
            filename: items[row].lastPathComponent,
            isPlayingItem: row == currentIndex
        )
        return view
    }

    // MARK: - Actions

    @objc private func rowDoubleClicked() {
        activateRow(tableView.clickedRow)
    }

    private func activateSelectedRow() {
        activateRow(tableView.selectedRow)
    }

    private func activateRow(_ row: Int) {
        guard row >= 0, row < items.count else { return }
        onSelectIndex?(row)
    }

    @objc private func refreshTapped() {
        onRefresh?()
    }

    @objc private func closeTapped() {
        onClose?()
    }

    @objc private func grantAccessTapped() {
        onRequestFolderAccess?()
    }
}
