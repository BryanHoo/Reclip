import AppKit
import Carbon.HIToolbox
import ClipCapture
import ClipCore
import Foundation
import os
import QuartzCore

/// Supports native trackpad horizontal inertia AND translates standard vertical mouse-wheel scrolling to horizontal.
private final class HorizontalScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        if !event.hasPreciseScrollingDeltas,
           abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX),
           let docView = documentView {
            let clipBounds = contentView.bounds
            let maxX = max(0, docView.bounds.width - clipBounds.width)
            let delta = -event.scrollingDeltaY * 28.0
            let nextX = min(max(0, clipBounds.origin.x + delta), maxX)
            contentView.scroll(to: NSPoint(x: nextX, y: clipBounds.origin.y))
            reflectScrolledClipView(contentView)
            return
        }
        super.scrollWheel(with: event)
    }
}

@MainActor
public final class ShelfWindowController: NSObject {
    private let storage: any ClipStorageProtocol
    private let pasteExecutor: PasteExecutor
    private let quickLookController: QuickLookController

    public var onOpenSettings: (() -> Void)?
    public var onTogglePause: (() -> Void)?
    public var isMonitoringPaused: (() -> Bool)?
    public var showPasteFlipAnimation = true
    public var defaultPasteAction: DefaultPasteAction = .originalFormat
    public var selectFirstOnOpen = false
    public var wrapTextPreviews = true {
        didSet {
            guard oldValue != wrapTextPreviews, panel.isVisible else { return }
            collectionView.reloadItems(at: collectionView.indexPathsForVisibleItems())
        }
    }

    private static let logger = Logger(subsystem: ClioConstants.bundleIdentifier, category: "Shelf")
    private(set) var panel: ShelfPanel
    private var needsPanelRebuild = false
    private var sharingType: NSWindow.SharingType = .none
    private let shelfGlass = GlassSurfaceView(variant: .shelfClear, cornerRadius: 24)
    private let toolbarGlassHost = GlassContainerHost(spacing: 8)
    private let topBarView = NSView()
    private let centerToolbarStack = NSStackView()

    private let searchButton = GlassIconButton(
        symbolName: "magnifyingglass",
        pointSize: 14,
        weight: .medium,
        diameter: 28,
        toolTip: "搜索剪贴板 (⌘F 或直接打字)"
    )
    private let searchPillGlass = GlassSurfaceView(variant: .interactiveControl, cornerRadius: 15)
    private let searchField = NSSearchField()
    private var searchWidthConstraint: NSLayoutConstraint?
    private var isSearchExpanded: Bool = false

    private let activeFilterGlass = GlassSurfaceView(variant: .interactiveControl, cornerRadius: 12)
    private let activeFilterChip = NSButton()
    private let pinboardTabBar = PinboardTabBarView()
    private let moreButton = GlassIconButton(
        symbolName: "ellipsis",
        pointSize: 14.5,
        weight: .medium,
        diameter: 28,
        toolTip: "筛选与更多选项"
    )

    private let emptyLabel = NSTextField(labelWithString: "暂无匹配的剪贴板内容")

    private let scrollView = HorizontalScrollView()
    private let collectionView = NSCollectionView()

    private var pinboards: [Pinboard] = []
    private var selectedPinboardID: String? = nil
    private var selectedContentType: ContentType? = nil
    private var selectedSourceApp: String?
    private var searchQuery: String = ""

    private static let pageSize = 40
    private enum Edge { case start, end }
    private var loadingFromEnd = false
    private var hasMore = false
    private var loadedScope: (String, ContentType?, String?, String?) = ("", nil, nil, nil)
    private var items: [ShelfClip] = []
    private var boardIDsByItemID: [String: Set<String>] = [:]
    private var reloadTask: Task<Void, Never>?
    private var itemTask: Task<Void, Never>?
    private var historyTask: Task<Void, Never>?
    private var pendingPaste: (index: Int?, mode: PasteMode, simulate: Bool)?
    private var selectedIndex: Int = 0
    private var isCommandHeld: Bool = false
    private var isAnimatingPaste: Bool = false
    private var previousFrontmostApp: NSRunningApplication?
    private var globalMouseMonitor: Any?
    private var localKeyMonitor: Any?

    private let panelHeight: CGFloat = 308
    private let floatingInset: CGFloat = 10
    private static let strongEaseOut = CAMediaTimingFunction(controlPoints: 0.23, 1.0, 0.32, 1.0)

    public var isVisible: Bool { panel.isVisible }
    package var isScreenSharingMode = false {
        didSet {
            // 共享前同步收起面板并取消待显示的 Quick Look，避免淡出期间泄露历史。
            if isScreenSharingMode { hideImmediately() }
        }
    }

    public init(storage: any ClipStorageProtocol, pasteExecutor: PasteExecutor) {
        self.storage = storage
        self.pasteExecutor = pasteExecutor
        self.quickLookController = QuickLookController(storage: storage)
        self.panel = ShelfPanel(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 308))
        super.init()
        setupUI()
        setupPinboardCallbacks()
        setupKeyHandling()
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(activeSpaceDidChange(_:)),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(displayDidChange(_:)),
            name: NSWorkspace.didWakeNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(displayDidChange(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
    }

    public func setHideFromScreenCapture(_ hide: Bool) {
        sharingType = hide ? .none : .readOnly
        panel.sharingType = sharingType
        // 部分系统无法将现有窗口从 .none 切回 .readOnly，下次呼出时直接用目标值创建。
        if panel.sharingType != sharingType { needsPanelRebuild = true }
    }

    private func setupUI() {
        let rootContent = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: panelHeight))
        rootContent.autoresizingMask = [.width, .height]
        panel.contentView = rootContent

        rootContent.addSubview(shelfGlass)
        NSLayoutConstraint.activate([
            shelfGlass.topAnchor.constraint(equalTo: rootContent.topAnchor),
            shelfGlass.bottomAnchor.constraint(equalTo: rootContent.bottomAnchor),
            shelfGlass.leadingAnchor.constraint(equalTo: rootContent.leadingAnchor),
            shelfGlass.trailingAnchor.constraint(equalTo: rootContent.trailingAnchor)
        ])

        let container = shelfGlass.contentContainer

        // MARK: Top Bar inside NSGlassEffectContainerView (unified Liquid Glass pass)
        topBarView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(toolbarGlassHost)
        toolbarGlassHost.contentContainer.addSubview(topBarView)

        centerToolbarStack.orientation = .horizontal
        centerToolbarStack.alignment = .centerY
        centerToolbarStack.spacing = 8
        centerToolbarStack.translatesAutoresizingMaskIntoConstraints = false
        topBarView.addSubview(centerToolbarStack)

        searchButton.onClick = { [weak self] in
            self?.handleSearchButtonClicked()
        }

        // Expandable Liquid Glass search pill
        searchField.placeholderString = "搜索正文 / OCR / App"
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.controlSize = .regular
        searchField.font = .systemFont(ofSize: 12.5)
        searchField.sendsSearchStringImmediately = true
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchPillGlass.contentContainer.addSubview(searchField)

        NSLayoutConstraint.activate([
            searchField.leadingAnchor.constraint(equalTo: searchPillGlass.contentContainer.leadingAnchor, constant: 10),
            searchField.trailingAnchor.constraint(equalTo: searchPillGlass.contentContainer.trailingAnchor, constant: -10),
            searchField.centerYAnchor.constraint(equalTo: searchPillGlass.contentContainer.centerYAnchor),
            searchPillGlass.heightAnchor.constraint(equalToConstant: 30)
        ])

        searchPillGlass.isHidden = true
        searchPillGlass.alphaValue = 0
        let wConstraint = searchPillGlass.widthAnchor.constraint(equalToConstant: 0)
        wConstraint.isActive = true
        searchWidthConstraint = wConstraint

        // Active filter chip inside Liquid Glass pill (hidden when "全部")
        activeFilterChip.bezelStyle = .inline
        activeFilterChip.isBordered = false
        activeFilterChip.font = .systemFont(ofSize: 11.5, weight: .semibold)
        activeFilterChip.contentTintColor = .controlAccentColor
        activeFilterChip.lineBreakMode = .byTruncatingTail
        activeFilterChip.widthAnchor.constraint(lessThanOrEqualToConstant: 180).isActive = true
        activeFilterChip.target = self
        activeFilterChip.action = #selector(handleClearFilterChip)
        activeFilterChip.translatesAutoresizingMaskIntoConstraints = false
        activeFilterGlass.contentContainer.addSubview(activeFilterChip)
        activeFilterGlass.isHidden = true

        NSLayoutConstraint.activate([
            activeFilterChip.leadingAnchor.constraint(equalTo: activeFilterGlass.contentContainer.leadingAnchor, constant: 10),
            activeFilterChip.trailingAnchor.constraint(equalTo: activeFilterGlass.contentContainer.trailingAnchor, constant: -10),
            activeFilterChip.centerYAnchor.constraint(equalTo: activeFilterGlass.contentContainer.centerYAnchor),
            activeFilterGlass.heightAnchor.constraint(equalToConstant: 24)
        ])

        centerToolbarStack.addArrangedSubview(searchButton)
        centerToolbarStack.addArrangedSubview(searchPillGlass)
        centerToolbarStack.addArrangedSubview(activeFilterGlass)
        centerToolbarStack.addArrangedSubview(pinboardTabBar)

        moreButton.onClick = { [weak self] in
            self?.handleMoreButtonClicked()
        }
        topBarView.addSubview(moreButton)

        // MARK: Horizontal Card CollectionView (compact Paste proportions: 232x230, 14pt spacing)
        let layout = NSCollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.itemSize = NSSize(width: 232, height: 230)
        layout.minimumLineSpacing = 14
        layout.minimumInteritemSpacing = 14
        layout.sectionInset = NSEdgeInsets(top: 6, left: 18, bottom: 14, right: 18)

        collectionView.collectionViewLayout = layout
        collectionView.backgroundColors = [.clear]
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = false
        collectionView.allowsEmptySelection = false
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.setDraggingSourceOperationMask(.copy, forLocal: true)
        collectionView.register(ClipCardViewItem.self, forItemWithIdentifier: ClipCardViewItem.identifier)

        scrollView.documentView = collectionView
        scrollView.drawsBackground = false
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(scrollView)

        emptyLabel.font = .systemFont(ofSize: 14, weight: .medium)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(emptyLabel)

        NSLayoutConstraint.activate([
            toolbarGlassHost.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            toolbarGlassHost.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            toolbarGlassHost.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            toolbarGlassHost.heightAnchor.constraint(equalToConstant: 42),

            topBarView.topAnchor.constraint(equalTo: toolbarGlassHost.contentContainer.topAnchor),
            topBarView.bottomAnchor.constraint(equalTo: toolbarGlassHost.contentContainer.bottomAnchor),
            topBarView.leadingAnchor.constraint(equalTo: toolbarGlassHost.contentContainer.leadingAnchor),
            topBarView.trailingAnchor.constraint(equalTo: toolbarGlassHost.contentContainer.trailingAnchor),

            centerToolbarStack.centerXAnchor.constraint(equalTo: topBarView.centerXAnchor),
            centerToolbarStack.centerYAnchor.constraint(equalTo: topBarView.centerYAnchor),
            centerToolbarStack.leadingAnchor.constraint(greaterThanOrEqualTo: topBarView.leadingAnchor, constant: 20),
            centerToolbarStack.trailingAnchor.constraint(lessThanOrEqualTo: moreButton.leadingAnchor, constant: -12),

            moreButton.trailingAnchor.constraint(equalTo: topBarView.trailingAnchor, constant: -18),
            moreButton.centerYAnchor.constraint(equalTo: topBarView.centerYAnchor),

            scrollView.topAnchor.constraint(equalTo: toolbarGlassHost.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6),

            emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor)
        ])
    }

    private func setupPinboardCallbacks() {
        pinboardTabBar.onSelectPinboard = { [weak self] boardID in
            guard let self, self.selectedPinboardID != boardID else { return }
            let allIDs: [String?] = [nil] + self.pinboards.map { Optional($0.id) }
            let oldIdx = allIDs.firstIndex(where: { $0 == self.selectedPinboardID }) ?? 0
            let newIdx = allIDs.firstIndex(where: { $0 == boardID }) ?? 0
            let direction = newIdx >= oldIdx ? 1 : -1

            self.selectedPinboardID = boardID
            self.selectedIndex = 0
            self.pinboardTabBar.updateSelection(selectedPinboardID: boardID)
            self.reloadItems()
            self.animateBoardTransition(direction: direction)
        }

        pinboardTabBar.onCreatePinboard = { [weak self] name, hex in
            guard let self else { return }
            let previous = self.selectedPinboardID
            self.changeHistory { storage in
                try storage.createPinboard(name: name, colorHex: hex)
            } onSuccess: { created in
                if self.panel.isVisible && self.selectedPinboardID == previous {
                    self.selectedPinboardID = created.id
                    self.selectedIndex = 0
                }
                return "已创建看板「\(created.name)」"
            }
        }

        pinboardTabBar.onUpdatePinboard = { [weak self] board, name, hex in
            self?.changeHistory { storage in
                try storage.updatePinboard(id: board.id, name: name, colorHex: hex)
                return nil
            }
        }

        pinboardTabBar.onReorderPinboards = { [weak self] orderedIDs in
            self?.changeHistory { storage in
                try storage.reorderPinboards(orderedIDs: orderedIDs)
                return nil
            }
        }

        pinboardTabBar.onDeletePinboard = { [weak self] board in
            guard let self else { return }
            self.changeHistory { storage in
                try storage.deletePinboard(id: board.id)
            } onSuccess: {
                if self.selectedPinboardID == board.id { self.selectedPinboardID = nil }
                return "已删除看板「\(board.name)」"
            }
        }

        pinboardTabBar.onDropItemToPinboard = { [weak self] itemID, targetBoardID, isCopyModifier in
            guard let self else { return }
            let boardName = self.pinboards.first(where: { $0.id == targetBoardID })?.name ?? "Pinboard"
            if let currentBoardID = self.selectedPinboardID,
               currentBoardID != targetBoardID,
               !isCopyModifier {
                self.moveItem(itemID, from: currentBoardID, to: targetBoardID, name: boardName)
            } else {
                self.changeHistory { storage in
                    try storage.addItem(itemID, toPinboard: targetBoardID)
                    return "已归档到「\(boardName)」"
                }
            }
        }
    }

    private func setupKeyHandling() {
        panel.onKeyDown = { [weak self] event in
            guard let self else { return false }
            return self.handleKeyEvent(event)
        }
        panel.onFlagsChanged = { [weak self] flags in
            guard let self else { return }
            let cmdNow = flags.contains(.command)
            if cmdNow != self.isCommandHeld {
                self.isCommandHeld = cmdNow
                self.updateVisibleShortcutHints()
            }
        }
    }

    private func updateVisibleShortcutHints() {
        for case let card as ClipCardViewItem in collectionView.visibleItems() {
            card.setShortcutHintVisible(isCommandHeld && !loadingFromEnd)
        }
    }

    // MARK: - Search Expand / Collapse

    private func handleSearchButtonClicked() {
        if isSearchExpanded {
            collapseSearch(clearQuery: true)
        } else {
            expandAndFocusSearch(initialText: nil)
        }
    }

    private func expandAndFocusSearch(initialText: String?) {
        isSearchExpanded = true
        searchPillGlass.isHidden = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.20
            ctx.timingFunction = Self.strongEaseOut
            ctx.allowsImplicitAnimation = true
            searchWidthConstraint?.animator().constant = 204
            searchPillGlass.animator().alphaValue = 1
            topBarView.layoutSubtreeIfNeeded()
        }

        panel.makeKey()
        panel.makeFirstResponder(searchField)
        if let initialText, !initialText.isEmpty {
            searchField.stringValue += initialText
            searchQuery = searchField.stringValue
            if let editor = searchField.currentEditor() {
                editor.selectedRange = NSRange(location: searchField.stringValue.count, length: 0)
            }
            selectedIndex = 0
            reloadItems(debounce: true)
        }
    }

    private func collapseSearch(clearQuery: Bool) {
        if clearQuery {
            searchQuery = ""
            searchField.stringValue = ""
            reloadItems()
        }
        panel.makeFirstResponder(collectionView)
        guard isSearchExpanded else { return }
        isSearchExpanded = false

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            ctx.timingFunction = Self.strongEaseOut
            ctx.allowsImplicitAnimation = true
            searchWidthConstraint?.animator().constant = 0
            searchPillGlass.animator().alphaValue = 0
            topBarView.layoutSubtreeIfNeeded()
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, !self.isSearchExpanded else { return }
                self.searchPillGlass.isHidden = true
            }
        })
    }

    // MARK: - More Menu ("•••") & Active Filter Chip

    @objc private func handleClearFilterChip() {
        selectedSourceApp = nil
        setContentTypeFilter(nil)
    }

    func setContentTypeFilter(_ type: ContentType?) {
        selectedContentType = type
        updateFilters()
    }

    func setSourceAppFilter(_ source: String?) {
        selectedSourceApp = source
        updateFilters()
    }

    private func updateFilters() {
        let title = [selectedContentType?.displayName, selectedSourceApp].compactMap { $0 }.joined(separator: " · ")
        activeFilterGlass.isHidden = title.isEmpty
        activeFilterChip.title = "\(title) ×"
        activeFilterChip.toolTip = "清除筛选：\(title)"
        selectedIndex = 0
        reloadItems()
    }

    private func handleMoreButtonClicked() {
        Task { [weak self, storage] in
            let sources = await Task.detached { try? storage.sourceAppNames() }.value
            guard let self, self.panel.isVisible else { return }
            self.showMoreMenu(sources: sources)
        }
    }

    private func showMoreMenu(sources: [String]?) {
        let menu = NSMenu()

        let header = NSMenuItem(title: "按类型筛选", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let filterOptions: [(title: String, type: ContentType?)] = [
            ("全部内容", nil),
            ("文本", .text),
            ("图片", .image),
            ("链接", .link),
            ("文件", .file),
            ("颜色", .color),
            ("代码", .code)
        ]

        for opt in filterOptions {
            let item = NSMenuItem(title: opt.title, action: #selector(handleMenuFilter(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = opt.type?.rawValue ?? ""
            item.state = (selectedContentType == opt.type) ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let sourceItem = NSMenuItem(title: "按来源应用筛选", action: nil, keyEquivalent: "")
        let sourceMenu = NSMenu()
        for source in [nil] + (sources ?? []).map(Optional.some) {
            let item = NSMenuItem(title: source ?? "全部应用", action: #selector(handleMenuSource(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = source
            item.state = source == selectedSourceApp ? .on : .off
            sourceMenu.addItem(item)
        }
        sourceItem.submenu = sourceMenu
        sourceItem.isEnabled = sources != nil
        menu.addItem(sourceItem)
        menu.addItem(.separator())

        let paused = isMonitoringPaused?() ?? false
        let pauseItem = NSMenuItem(
            title: paused ? "恢复剪贴板监听" : "暂停剪贴板监听",
            action: #selector(handleMenuTogglePause),
            keyEquivalent: ""
        )
        pauseItem.target = self
        menu.addItem(pauseItem)

        let settingsItem = NSMenuItem(title: "偏好设置…", action: #selector(handleMenuOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let clearItem = NSMenuItem(title: "清空未置顶历史…", action: #selector(handleMenuClearHistory), keyEquivalent: "")
        clearItem.target = self
        menu.addItem(clearItem)

        let loc = NSPoint(x: moreButton.bounds.maxX - 150, y: moreButton.bounds.minY - 6)
        menu.popUp(positioning: nil, at: loc, in: moreButton)
    }

    @objc private func handleMenuFilter(_ sender: NSMenuItem) {
        let raw = sender.representedObject as? String ?? ""
        setContentTypeFilter(raw.isEmpty ? nil : ContentType(rawValue: raw))
    }

    @objc private func handleMenuSource(_ sender: NSMenuItem) {
        setSourceAppFilter(sender.representedObject as? String)
    }

    @objc private func handleMenuTogglePause() {
        onTogglePause?()
    }

    @objc private func handleMenuOpenSettings() {
        hide(restoreFocus: false)
        onOpenSettings?()
    }

    @objc private func handleMenuClearHistory() {
        let alert = NSAlert()
        alert.messageText = "清空未置顶的剪贴板历史？"
        alert.informativeText = "已归档到 Pinboard 的条目将受到保护，不会被删除。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "清空")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
            changeHistory { storage in
                let report = try storage.clearUnpinnedHistory()
                return "已清理 \(report.deletedItemCount) 条历史记录"
            }
        }
    }

    // MARK: - Show / Hide / Toggle

    @objc private func activeSpaceDidChange(_ notification: Notification) {
        // 留在其他空间的非激活面板仍可能持有键盘焦点。
        if panel.isVisible && !panel.isOnActiveSpace { hideImmediately() }
    }

    @objc private func displayDidChange(_ notification: Notification) {
        // 唤醒或插拔显示器时可能暂时没有可用屏幕。此时不主动展示历史，等用户再次呼出。
        guard panel.isVisible, panel.isOnActiveSpace, let frame = shelfFrame else {
            if panel.isVisible { hideImmediately() }
            needsPanelRebuild = true
            return
        }
        panel.applySpaceConfiguration()
        panel.setFrame(frame, display: true)
    }

    private func rebuildPanel(frame: NSRect) {
        // 只更换与系统空间绑定的窗口，复用列表、搜索框和已有的视图约束。
        let old = panel
        old.onKeyDown = nil
        old.onFlagsChanged = nil
        old.orderOut(nil)
        let content = old.contentView
        old.contentView = nil
        old.close()
        panel = ShelfPanel(contentRect: frame, sharingType: sharingType)
        panel.contentView = content
        setupKeyHandling()
        needsPanelRebuild = false
    }

    public func toggle() {
        if panel.isVisible && panel.isOnActiveSpace {
            hide(restoreFocus: true)
        } else {
            // 切换全屏桌面后，旧面板可能仍处于已显示状态。先收起它，再记录新桌面的粘贴目标。
            if panel.isVisible { hideImmediately() }
            show()
        }
    }

    private var shelfFrame: NSRect? {
        guard let screen = targetScreen(for: previousFrontmostApp) else { return nil }
        return NSRect(
            x: screen.frame.minX + floatingInset,
            y: screen.frame.minY + floatingInset,
            width: screen.frame.width - floatingInset * 2,
            height: panelHeight
        )
    }

    public func show() {
        guard !isScreenSharingMode else { return }
        let front = NSWorkspace.shared.frontmostApplication
        previousFrontmostApp = front?.bundleIdentifier == Bundle.main.bundleIdentifier ? nil : front
        guard let finalFrame = shelfFrame else { return }
        let startFrame = finalFrame.offsetBy(dx: 0, dy: -24)
        prepareForOpen()
        if needsPanelRebuild {
            rebuildPanel(frame: startFrame)
        } else {
            panel.applySpaceConfiguration()
            panel.setFrame(startFrame, display: false)
        }

        // 先确认面板已进入当前空间，再接收键盘事件。激活整个应用会切回设置窗口所在的桌面。
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        if !panel.isOnActiveSpace {
            Self.logger.warning("卡片台未进入当前空间，重新创建窗口")
            rebuildPanel(frame: startFrame)
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            guard panel.isOnActiveSpace else {
                Self.logger.error("重建后卡片台仍未进入当前空间")
                hideImmediately()
                return
            }
        }
        panel.makeKey()
        panel.makeFirstResponder(collectionView)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = Self.strongEaseOut
            panel.animator().setFrame(finalFrame, display: true)
            panel.animator().alphaValue = 1
        }

        installMonitors()
    }

    func prepareForOpen() {
        // 在首次查询前一次性重置视图，避免旧输入法组合文本阻止加载、旧筛选影响快捷粘贴。
        searchField.abortEditing()
        searchField.stringValue = ""
        searchQuery = ""
        isSearchExpanded = false
        searchPillGlass.isHidden = true
        searchPillGlass.alphaValue = 0
        searchWidthConstraint?.constant = 0
        selectedPinboardID = nil
        selectedContentType = nil
        selectedSourceApp = nil
        activeFilterGlass.isHidden = true
        isCommandHeld = false
        selectedIndex = selectFirstOnOpen ? 0 : 1
        collectionView.isHidden = true
        emptyLabel.isHidden = true
        reloadItems()
    }

    public func hide(restoreFocus: Bool = true) {
        cancelReload()
        quickLookController.closeIfVisible()
        removeMonitors()
        isCommandHeld = false
        guard panel.isVisible else { return }

        let hidingPanel = panel
        let currentFrame = hidingPanel.frame
        let endFrame = NSRect(
            x: currentFrame.minX,
            y: currentFrame.minY - 18,
            width: currentFrame.width,
            height: currentFrame.height
        )

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.15
            ctx.timingFunction = Self.strongEaseOut
            panel.animator().setFrame(endFrame, display: true)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.panel === hidingPanel, hidingPanel.alphaValue < 0.05 else { return }
                self.panel.orderOut(nil)
                if restoreFocus && NSApp.isActive && self.panel.isOnActiveSpace {
                    self.previousFrontmostApp?.activate()
                }
            }
        })
    }

    public func reloadIfVisible() {
        if panel.isVisible && pendingPaste == nil && itemTask == nil {
            reloadItems()
        }
    }

    public func refreshMetadataIfVisible(itemID: String) {
        guard panel.isVisible, !hasSearchMarkedText, pendingPaste == nil else { return }
        // 搜索时新增的 OCR 或标题可能改变结果集；普通列表只需要替换原位置的卡片。
        guard searchQuery.isEmpty, reloadTask == nil else {
            reloadItems()
            return
        }
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        let original = items[index]
        Task { [weak self, storage] in
            let updated = await Task.detached { try? storage.fetchShelfItem(id: itemID) }.value
            guard let self, let updated, self.panel.isVisible, self.reloadTask == nil,
                  self.items.indices.contains(index), self.items[index] == original else { return }
            self.items[index] = updated
            // OCR 只改变右键菜单的可用操作，不需要重新解码或绘制图片。
            guard updated.preview != original.preview,
                  let card = self.collectionView.item(at: IndexPath(item: index, section: 0)) as? ClipCardViewItem else { return }
            self.configure(card, at: index)
        }
    }

    private func cancelReload() {
        reloadTask?.cancel()
        reloadTask = nil
        itemTask?.cancel()
        itemTask = nil
        pendingPaste = nil
    }

    public func reloadItems(debounce: Bool = false) {
        loadItems(debounce: debounce)
    }

    private func loadItems(debounce: Bool = false, append: Bool = false, jump: Edge? = nil) {
        cancelReload()
        guard !hasSearchMarkedText else { return }
        let query = searchQuery
        let type = selectedContentType
        let board = selectedPinboardID
        let source = selectedSourceApp
        let scope = (query, type, board, source)
        let reset = collectionView.isHidden || loadedScope != scope || jump != nil
        let backwards = jump == .end || (!reset && loadingFromEnd)
        let offset = append ? items.count : 0
        let boundary = append ? (backwards ? items.first : items.last)?.id : nil
        let limit = append || reset ? Self.pageSize : max(Self.pageSize, items.count)
        let currentBoards = pinboards
        reloadTask = Task { [weak self, storage] in
            // 一两个字符的短词需要扫描原文，连续输入时合并查询。达到三字符后可直接走全文索引。
            if debounce, (1...2).contains(query.trimmingCharacters(in: .whitespacesAndNewlines).prefix(3).count) {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority: .userInitiated) {
                let boards = append ? currentBoards : try storage.fetchPinboards()
                // 多读一条判断是否还有下一页，避免每次键入都先统计所有匹配项。
                // 翻页重读上一页末条。页间若有新增、删除或置顶，不能直接拼接偏移后的结果。
                let overlap = boundary == nil ? 0 : 1
                var clips = try storage.searchShelfClips(query: query, contentType: type, pinboardID: board,
                                                         sourceApp: source, limit: limit + 1 + overlap,
                                                         offset: offset - overlap, fromEnd: backwards)
                let shifted = boundary != nil && clips.first?.id != boundary
                if shifted {
                    clips = try storage.searchShelfClips(query: query, contentType: type, pinboardID: board,
                                                         sourceApp: source, limit: offset + limit + 1, offset: 0,
                                                         fromEnd: backwards)
                } else if overlap > 0 {
                    clips.removeFirst()
                }
                let more = clips.count > (shifted ? offset + limit : limit)
                if more { clips.removeLast() }
                if backwards { clips.reverse() }
                let memberships = boards.isEmpty ? [:] : try storage.pinboardIDs(forItemIDs: clips.map(\.id))
                return (boards, clips, memberships, more, shifted)
            }.result
            // 同步 SQLite 查询可能在取消后才返回，旧结果不能覆盖新输入或触发粘贴。
            guard let self, !Task.isCancelled else { return }
            guard case let .success((boards, clips, memberships, more, shifted)) = result else {
                self.reloadTask = nil
                self.pendingPaste = nil
                if append {
                    ToastHUD.shared.show(message: "加载更多记录失败", duration: 2)
                    return
                }
                self.hasMore = false
                self.items = []
                self.collectionView.reloadData()
                self.emptyLabel.isHidden = false
                return
            }
            if shifted { self.pendingPaste = nil }
            let boardsChanged = self.pinboards != boards
            if self.collectionView.isHidden || boardsChanged {
                self.pinboards = boards
                self.pinboardTabBar.reload(pinboards: boards, selectedPinboardID: board)
            }
            let opening = self.collectionView.isHidden
            let boardChanged = self.loadedScope.2 != board
            let shortcutsChanged = self.loadingFromEnd != (backwards && more)
            self.loadedScope = scope
            self.hasMore = more
            self.loadingFromEnd = backwards && more
            if append && !shifted {
                self.boardIDsByItemID.merge(memberships) { _, new in new }
                if backwards {
                    // 从末页向左补齐时下标整体右移。保持原卡片在屏幕上的位置和选中状态。
                    let selected = self.selectedIndex + clips.count
                    let viewport = self.scrollView.contentView
                    let origin = viewport.bounds.origin
                    self.items.insert(contentsOf: clips, at: 0)
                    self.collectionView.reloadData()
                    self.collectionView.layoutSubtreeIfNeeded()
                    if let layout = self.collectionView.collectionViewLayout as? NSCollectionViewFlowLayout {
                        let shift = CGFloat(clips.count) * (layout.itemSize.width + layout.minimumLineSpacing)
                        viewport.scroll(to: NSPoint(x: origin.x + shift, y: origin.y))
                        self.scrollView.reflectScrolledClipView(viewport)
                    }
                    self.selectItem(at: selected, scrollToVisible: false, animated: false)
                } else {
                    self.items.append(contentsOf: clips)
                    self.resizeList(from: offset)
                }
            } else {
                let previous = self.items
                self.items = clips
                self.boardIDsByItemID = memberships
                // 连续输入时，同一看板的一页结果经常只改变少数位置，沿用已有卡片和媒体任务。
                if opening || boardsChanged || boardChanged || shortcutsChanged || (reset && previous.count != clips.count) {
                    self.collectionView.reloadData()
                } else {
                    // 卡片回调绑定下标。仅在尾部增删，再刷新原范围中内容有变化的位置。
                    self.resizeList(from: previous.count)
                    for path in self.collectionView.indexPathsForVisibleItems() {
                        guard previous.indices.contains(path.item), clips.indices.contains(path.item),
                              previous[path.item].preview != clips[path.item].preview,
                              let card = self.collectionView.item(at: path) as? ClipCardViewItem else { continue }
                        self.configure(card, at: path.item)
                    }
                }
            }
            self.emptyLabel.isHidden = !self.items.isEmpty
            self.collectionView.isHidden = false
            if jump == .end && !self.items.isEmpty {
                self.selectItem(at: self.items.count - 1, scrollToVisible: true, animated: false, scrollPosition: .right)
            } else if jump == .start {
                self.selectItem(at: 0, scrollToVisible: true, animated: false, scrollPosition: .left)
            } else if (!append || shifted) && !clips.isEmpty {
                self.selectItem(at: min(self.selectedIndex, clips.count - 1), scrollToVisible: reset && !opening, animated: false)
                if opening {
                    self.scrollView.contentView.scroll(to: .zero)
                    self.scrollView.reflectScrolledClipView(self.scrollView.contentView)
                }
            }
            self.reloadTask = nil
            if let paste = self.pendingPaste {
                // 数字始终对应完整结果的前九张，不能误贴末页的同下标卡片。
                if paste.index != nil && self.loadingFromEnd {
                    self.loadItems(jump: .start)
                    self.pendingPaste = paste
                    return
                }
                self.pendingPaste = nil
                self.performCardAction(at: paste.index ?? self.selectedIndex, mode: paste.mode, simulatePaste: paste.simulate)
            }
        }
    }

    private func resizeList(from oldCount: Int) {
        let count = items.count
        guard oldCount != count else { return }
        let range = min(oldCount, count)..<max(oldCount, count)
        let paths = Set(range.map { IndexPath(item: $0, section: 0) })
        if count > oldCount {
            collectionView.insertItems(at: paths)
        } else {
            collectionView.deleteItems(at: paths)
        }
    }

    private func loadMoreIfNeeded(at index: Int) {
        guard hasMore, reloadTask == nil, itemTask == nil,
              loadingFromEnd ? index < 6 : index >= items.count - 6 else { return }
        loadItems(append: true)
    }

    // MARK: - Keyboard Routing via ShelfKeyRouter

    private var isSearchFieldFocused: Bool {
        if let editor = panel.firstResponder as? NSTextView,
           editor.delegate as? NSSearchField === searchField {
            return true
        }
        return panel.firstResponder === searchField
    }

    private var hasSearchMarkedText: Bool {
        if let editor = searchField.currentEditor() as? NSTextView {
            return editor.hasMarkedText()
        }
        return false
    }

    private func handleKeyEvent(_ event: NSEvent) -> Bool {
        if pinboardTabBar.isPopoverShown {
            return false
        }
        let rawFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var mods: ShelfKeyModifiers = []
        if rawFlags.contains(.command) { mods.insert(.command) }
        if rawFlags.contains(.shift)   { mods.insert(.shift) }
        if rawFlags.contains(.option)  { mods.insert(.option) }
        if rawFlags.contains(.control) { mods.insert(.control) }

        let context = ShelfKeyContext(
            isQuickLookVisible: quickLookController.isVisible,
            isSearchExpanded: isSearchExpanded,
            isSearchFocused: isSearchFieldFocused,
            hasSearchQuery: !searchQuery.isEmpty,
            hasMarkedText: hasSearchMarkedText
        )

        let action = ShelfKeyRouter.route(
            keyCode: Int(event.keyCode),
            modifiers: mods,
            characters: event.characters,
            context: context
        )

        return dispatch(action)
    }

    func dispatch(_ action: ShelfKeyAction) -> Bool {
        guard !isScreenSharingMode else { return false }
        switch action {
        case .closeQuickLook:
            quickLookController.closeIfVisible()
            panel.makeKey()
            return true

        case .collapseAndClearSearch:
            collapseSearch(clearQuery: true)
            return true

        case .hidePanel:
            hide(restoreFocus: true)
            return true

        case .openSettings:
            guard panel.isKeyWindow else { return false }
            handleMenuOpenSettings()
            return true

        case .expandAndFocusSearch(let initialText):
            expandAndFocusSearch(initialText: initialText)
            return true

        case .unfocusSearchToCards:
            panel.makeFirstResponder(collectionView)
            return true

        case .toggleQuickLook:
            if itemTask != nil {
                itemTask?.cancel()
                itemTask = nil
            } else {
                withFullItem(at: selectedIndex, perform: quickLookController.togglePreview)
            }
            return true

        case .moveSelection(let delta):
            moveSelection(by: delta)
            return true

        case .jumpToStart:
            if loadingFromEnd || reloadTask != nil {
                loadItems(jump: .start)
            } else if !items.isEmpty {
                selectItem(at: 0, scrollToVisible: true, animated: true, scrollPosition: .left)
            }
            return true

        case .jumpToEnd:
            if (hasMore && !loadingFromEnd) || reloadTask != nil {
                loadItems(jump: .end)
            } else if !items.isEmpty {
                selectItem(at: items.count - 1, scrollToVisible: true, animated: true, scrollPosition: .right)
            }
            return true

        case .pasteSelected(let mode, let simulatePaste):
            if reloadTask != nil {
                pendingPaste = (nil, mode, simulatePaste)
                return true
            }
            performCardAction(at: selectedIndex, mode: mode, simulatePaste: simulatePaste)
            return true

        case .pasteAtIndex(let index, let mode):
            if loadingFromEnd { loadItems(jump: .start) }
            if reloadTask != nil {
                pendingPaste = (index, mode, true)
                return true
            }
            performCardAction(at: index, mode: mode, simulatePaste: true)
            return true

        case .switchPinboard(let delta):
            switchPinboard(delta: delta)
            return true

        case .deleteSelected:
            deleteSelectedItem()
            return true

        case .passToResponder:
            return false
        }
    }

    func switchPinboard(delta: Int) {
        let allIDs: [String?] = [nil] + pinboards.map { Optional($0.id) }
        guard let currentIdx = allIDs.firstIndex(where: { $0 == selectedPinboardID }) else { return }
        let nextIdx = (currentIdx + delta + allIDs.count) % allIDs.count
        selectedPinboardID = allIDs[nextIdx]
        selectedIndex = 0
        pinboardTabBar.updateSelection(selectedPinboardID: selectedPinboardID)
        reloadItems()
        animateBoardTransition(direction: delta >= 0 ? 1 : -1)
    }

    /// Subtle Apple-style directional slide + cross-fade when switching between History & Pinboards.
    private func animateBoardTransition(direction: Int) {
        scrollView.wantsLayer = true
        guard let layer = scrollView.layer else { return }
        layer.removeAnimation(forKey: "boardSlide")
        layer.removeAnimation(forKey: "boardFade")

        let offsetX: CGFloat = CGFloat(direction) * 22
        let slide = CABasicAnimation(keyPath: "transform.translation.x")
        slide.fromValue = offsetX
        slide.toValue = 0
        slide.duration = 0.20
        slide.timingFunction = Self.strongEaseOut

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.25
        fade.toValue = 1.0
        fade.duration = 0.18
        fade.timingFunction = Self.strongEaseOut

        layer.add(slide, forKey: "boardSlide")
        layer.add(fade, forKey: "boardFade")
    }

    private func moveSelection(by delta: Int) {
        guard !items.isEmpty else { return }
        let next = max(0, min(items.count - 1, selectedIndex + delta))
        selectItem(at: next, scrollToVisible: true, animated: true)
        loadMoreIfNeeded(at: next)
    }

    private func selectItem(
        at index: Int,
        scrollToVisible: Bool,
        animated: Bool,
        scrollPosition: NSCollectionView.ScrollPosition = .centeredHorizontally
    ) {
        guard index >= 0, index < items.count else { return }
        selectedIndex = index
        let indexPath = IndexPath(item: index, section: 0)
        collectionView.selectionIndexPaths = [indexPath]
        if scrollToVisible {
            if animated {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.16
                    ctx.timingFunction = Self.strongEaseOut
                    ctx.allowsImplicitAnimation = true
                    collectionView.animator().scrollToItems(at: [indexPath], scrollPosition: scrollPosition)
                }
            } else {
                collectionView.scrollToItems(at: [indexPath], scrollPosition: scrollPosition)
            }
        }
    }

    private func hideImmediately() {
        cancelReload()
        quickLookController.closeIfVisible()
        removeMonitors()
        isCommandHeld = false
        panel.alphaValue = 0
        panel.orderOut(nil)
    }

    // 列表只保留短预览。原文读取失败、记录已改变或面板已经关闭时，不能退回预览内容执行操作。
    func withFullItem(at index: Int, writesClipboard: Bool = false, perform: @escaping (ClipItem) -> Void) {
        guard !isScreenSharingMode, reloadTask == nil, items.indices.contains(index) else { return }
        let clip = items[index]
        let changeCount = writesClipboard ? NSPasteboard.general.changeCount : nil
        itemTask?.cancel()
        itemTask = Task { [weak self, storage] in
            let result = await Task.detached(priority: .userInitiated) { try storage.fetchItem(id: clip.id) }.result
            guard let self, !Task.isCancelled else { return }
            self.itemTask = nil
            guard case let .success(item) = result else {
                ToastHUD.shared.show(message: "无法读取原始记录，请稍后重试", duration: 2)
                return
            }
            guard let item, item.contentHash == clip.preview.contentHash else {
                self.reloadItems()
                ToastHUD.shared.show(message: "记录已变更或删除，请重新选择", duration: 2)
                return
            }
            if let changeCount, changeCount != NSPasteboard.general.changeCount {
                ToastHUD.shared.show(message: "剪贴板内容已变化，已取消操作", duration: 2)
                return
            }
            perform(item)
        }
    }

    // 回车、数字快捷键和双击使用默认动作；Shift 纯文本、复制和右键菜单仍按明确指令执行。
    private func performCardAction(at index: Int, mode: PasteMode, simulatePaste: Bool) {
        guard items.indices.contains(index) else { return }
        if simulatePaste && mode == .originalFormat {
            pasteItem(at: index, mode: defaultPasteAction.mode(for: items[index].preview), simulatePaste: defaultPasteAction != .copyOnly)
        } else {
            pasteItem(at: index, mode: mode, simulatePaste: simulatePaste)
        }
    }

    private func pasteItem(at index: Int, mode: PasteMode, simulatePaste: Bool) {
        guard !isAnimatingPaste else { return }
        withFullItem(at: index, writesClipboard: true) { [weak self] item in
            self?.paste(item, at: index, mode: mode, simulatePaste: simulatePaste)
        }
    }

    private func paste(_ item: ClipItem, at index: Int, mode: PasteMode, simulatePaste: Bool) {
        let targetApp = previousFrontmostApp

        let performPaste: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            // Order out synchronously before handing focus back so CGEvent Cmd+V always lands in targetApp
            self.hideImmediately()
            for case let c as ClipCardViewItem in self.collectionView.visibleItems() {
                c.resetPasteAnimationState()
            }

            self.pasteExecutor.execute(
                item: item,
                mode: mode,
                simulatePaste: simulatePaste,
                targetApplication: targetApp
            ) { result in
                self.isAnimatingPaste = false
                switch result {
                case .pasted:
                    break
                case .copiedOnly:
                    ToastHUD.shared.show(message: "已复制到剪贴板", duration: 1.4)
                case .copiedOnlyAccessibilityDenied:
                    ToastHUD.shared.show(
                        message: "已复制（辅助功能未生效：若刚更新过 App，请在系统设置辅助功能中移除并重新添加 \(ClioConstants.appName)）",
                        duration: 3.6
                    )
                case .failed(let msg):
                    ToastHUD.shared.show(message: "粘贴失败：\(msg)", duration: 2.2)
                }
            }
        }

        // 关闭翻转时走现有的直接粘贴路径，同时跳过面板淡出和动画等待。
        isAnimatingPaste = true
        if showPasteFlipAnimation,
           let card = collectionView.item(at: IndexPath(item: index, section: 0)) as? ClipCardViewItem {
            card.playPasteLaunchAnimation(duration: 0.34)
            // Softly fade the shelf panel out during the final 90ms so transition into targetApp feels seamless
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
                guard let self, self.isAnimatingPaste else { return }
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.09
                    self.panel.animator().alphaValue = 0
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(340)) {
                performPaste()
            }
        } else {
            performPaste()
        }
    }

    private func changeHistory(_ operation: @escaping @Sendable (any ClipStorageProtocol) throws -> String?) {
        changeHistory(operation, onSuccess: { $0 })
    }

    private func changeHistory<T: Sendable>(_ operation: @escaping @Sendable (any ClipStorageProtocol) throws -> T,
                                             onSuccess: @escaping (T) -> String?) {
        // 拖动排序和归档可能连续发生，后台写入也要按用户操作顺序提交。
        let previous = historyTask
        historyTask = Task { [storage] in
            await previous?.value
            do {
                let result = try await Task.detached { try operation(storage) }.value
                let message = onSuccess(result)
                reloadIfVisible()
                if let message { ToastHUD.shared.show(message: message, duration: 1.8) }
            } catch {
                ToastHUD.shared.show(message: "操作失败：\(error.localizedDescription)", duration: 2)
            }
        }
    }

    private func deleteSelectedItem() {
        guard reloadTask == nil else { return }
        guard selectedIndex >= 0, selectedIndex < items.count else { return }
        let item = items[selectedIndex]
        changeHistory { [boardID = selectedPinboardID] storage in
            if let boardID {
                try storage.removeItem(item.id, fromPinboard: boardID)
            } else {
                try storage.deleteItem(id: item.id)
            }
            return nil
        }
    }

    // MARK: - Card Context Menu

    private func makeContextMenu(for index: Int) -> NSMenu? {
        guard reloadTask == nil else { return nil }
        guard index >= 0, index < items.count else { return nil }
        selectItem(at: index, scrollToVisible: false, animated: false)
        let item = items[index].preview
        let menu = NSMenu()

        let pasteOrig = NSMenuItem(title: "原格式粘贴", action: #selector(ctxPasteOriginal(_:)), keyEquivalent: "")
        pasteOrig.target = self
        pasteOrig.tag = index
        menu.addItem(pasteOrig)

        let pastePlain = NSMenuItem(title: "纯文本粘贴", action: #selector(ctxPastePlain(_:)), keyEquivalent: "")
        pastePlain.target = self
        pastePlain.tag = index
        menu.addItem(pastePlain)

        let copyOnly = NSMenuItem(title: "仅复制到剪贴板", action: #selector(ctxCopyOnly(_:)), keyEquivalent: "")
        copyOnly.target = self
        copyOnly.tag = index
        menu.addItem(copyOnly)

        if items[index].hasOCR {
            let copyOCR = NSMenuItem(title: "复制图片中的文字 (OCR)", action: #selector(ctxCopyOCRText(_:)), keyEquivalent: "")
            copyOCR.target = self
            copyOCR.tag = index
            menu.addItem(copyOCR)
        }

        let qlItem = NSMenuItem(title: "Quick Look 预览", action: #selector(ctxQuickLook(_:)), keyEquivalent: "")
        qlItem.target = self
        qlItem.tag = index
        menu.addItem(qlItem)

        menu.addItem(.separator())

        let pinSubmenuItem = NSMenuItem(title: "归档到 Pinboard", action: nil, keyEquivalent: "")
        let pinSubmenu = NSMenu()
        let existingBoards = boardIDsByItemID[item.id] ?? []

        for board in pinboards {
            let mi = NSMenuItem(title: board.name, action: #selector(ctxTogglePinboard(_:)), keyEquivalent: "")
            mi.target = self
            mi.state = existingBoards.contains(board.id) ? .on : .off
            mi.representedObject = (item.id, board.id, board.name)
            pinSubmenu.addItem(mi)
        }
        if !pinboards.isEmpty {
            pinSubmenu.addItem(.separator())
        }
        let newBoardItem = NSMenuItem(title: "新建 Pinboard 并归档…", action: #selector(ctxNewPinboardForItem(_:)), keyEquivalent: "")
        newBoardItem.target = self
        newBoardItem.representedObject = item.id
        pinSubmenu.addItem(newBoardItem)
        pinSubmenuItem.submenu = pinSubmenu
        menu.addItem(pinSubmenuItem)

        if let boardID = selectedPinboardID {
            let otherBoards = pinboards.filter { $0.id != boardID }
            if !otherBoards.isEmpty {
                let moveSubmenuItem = NSMenuItem(title: "移动到其他看板", action: nil, keyEquivalent: "")
                let moveSubmenu = NSMenu()
                for targetBoard in otherBoards {
                    let mi = NSMenuItem(title: targetBoard.name, action: #selector(ctxMoveToPinboard(_:)), keyEquivalent: "")
                    mi.target = self
                    mi.representedObject = (item.id, boardID, targetBoard.id, targetBoard.name)
                    moveSubmenu.addItem(mi)
                }
                moveSubmenuItem.submenu = moveSubmenu
                menu.addItem(moveSubmenuItem)
            }

            let removeBoard = NSMenuItem(title: "从当前看板移出", action: #selector(ctxRemoveFromCurrentPinboard(_:)), keyEquivalent: "")
            removeBoard.target = self
            removeBoard.representedObject = (item.id, boardID)
            menu.addItem(removeBoard)
        }

        let renameItem = NSMenuItem(title: "重命名标题…", action: #selector(ctxRenameTitle(_:)), keyEquivalent: "")
        renameItem.target = self
        renameItem.tag = index
        menu.addItem(renameItem)

        if item.contentType != .image && item.contentType != .file {
            let editItem = NSMenuItem(title: "编辑纯文本…", action: #selector(ctxEditPlainText(_:)), keyEquivalent: "")
            editItem.target = self
            editItem.tag = index
            menu.addItem(editItem)
        }

        if item.contentType == .file, let paths = item.previewMeta.filePaths, !paths.isEmpty {
            let reveal = NSMenuItem(title: "在 Finder 中显示", action: #selector(ctxRevealInFinder(_:)), keyEquivalent: "")
            reveal.target = self
            reveal.representedObject = paths
            menu.addItem(reveal)
        }

        menu.addItem(.separator())

        let deleteItem = NSMenuItem(title: "永久删除", action: #selector(ctxDeleteItem(_:)), keyEquivalent: "")
        deleteItem.target = self
        deleteItem.representedObject = item.id
        menu.addItem(deleteItem)

        return menu
    }

    @objc private func ctxPasteOriginal(_ sender: NSMenuItem) {
        pasteItem(at: sender.tag, mode: .originalFormat, simulatePaste: true)
    }

    @objc private func ctxPastePlain(_ sender: NSMenuItem) {
        pasteItem(at: sender.tag, mode: .plainText, simulatePaste: true)
    }

    @objc private func ctxCopyOnly(_ sender: NSMenuItem) {
        pasteItem(at: sender.tag, mode: .originalFormat, simulatePaste: false)
    }

    @objc private func ctxMoveToPinboard(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? (String, String, String, String) else { return }
        let (itemID, fromBoardID, toBoardID, targetName) = payload
        moveItem(itemID, from: fromBoardID, to: toBoardID, name: targetName)
    }

    private func moveItem(_ itemID: String, from source: String, to target: String, name: String) {
        changeHistory { storage in
            try storage.moveItem(itemID, fromPinboard: source, toPinboard: target)
            return "已移动到「\(name)」"
        }
    }

    @objc private func ctxCopyOCRText(_ sender: NSMenuItem) {
        withFullItem(at: sender.tag, writesClipboard: true) { item in
            guard let ocr = item.ocrText, !ocr.isEmpty else { return }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(ocr, forType: .string)
            ToastHUD.shared.show(message: "已复制图片识别文字（\(ocr.count) 字符）", duration: 1.8)
        }
    }

    @objc private func ctxQuickLook(_ sender: NSMenuItem) {
        withFullItem(at: sender.tag, perform: quickLookController.showPreview)
    }

    @objc private func ctxTogglePinboard(_ sender: NSMenuItem) {
        guard let tuple = sender.representedObject as? (String, String, String) else { return }
        let (itemID, boardID, boardName) = tuple
        changeHistory { [remove = sender.state == .on] storage in
            if remove {
                try storage.removeItem(itemID, fromPinboard: boardID)
                return "已从「\(boardName)」移出"
            }
            try storage.addItem(itemID, toPinboard: boardID)
            return "已归档到「\(boardName)」"
        }
    }

    @objc private func ctxNewPinboardForItem(_ sender: NSMenuItem) {
        guard let itemID = sender.representedObject as? String else { return }
        pinboardTabBar.promptCreatePinboard { [weak self] name, hex in
            self?.changeHistory { storage in
                let board = try storage.createPinboard(name: name, colorHex: hex, itemID: itemID)
                return "已创建并归档到「\(board.name)」"
            }
        }
    }

    @objc private func ctxRemoveFromCurrentPinboard(_ sender: NSMenuItem) {
        guard let tuple = sender.representedObject as? (String, String) else { return }
        changeHistory { storage in
            try storage.removeItem(tuple.0, fromPinboard: tuple.1)
            return nil
        }
    }

    @objc private func ctxRenameTitle(_ sender: NSMenuItem) {
        let index = sender.tag
        guard index >= 0, index < items.count else { return }
        let item = items[index].preview

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "重命名卡片标题"
        alert.informativeText = "留空则恢复显示默认类型名："
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = item.contentType.displayName
        field.stringValue = item.previewMeta.customTitle ?? ""
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        if alert.runModal() == .alertFirstButtonReturn {
            changeHistory { [title = field.stringValue] storage in
                try storage.updateCustomTitle(itemID: item.id, customTitle: title)
                return nil
            }
        }
    }

    @objc private func ctxEditPlainText(_ sender: NSMenuItem) {
        withFullItem(at: sender.tag, perform: editPlainText)
    }

    private func editPlainText(_ item: ClipItem) {
        let alert = NSAlert()
        alert.messageText = "编辑纯文本内容"
        alert.informativeText = "修改后仅保留纯文本，原有格式将被移除。"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 180))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        let textView = NSTextView(frame: scroll.bounds)
        textView.font = .systemFont(ofSize: 13)
        let originalText = item.plainText ?? item.title
        textView.string = originalText
        textView.isRichText = false
        scroll.documentView = textView

        alert.accessoryView = scroll
        alert.window.initialFirstResponder = textView

        if alert.runModal() == .alertFirstButtonReturn, !textView.string.utf8.elementsEqual(originalText.utf8) {
            changeHistory { [text = textView.string] storage in
                try storage.updatePlainText(itemID: item.id, newText: text)
                return "已更新文本内容"
            }
        }
    }

    @objc private func ctxRevealInFinder(_ sender: NSMenuItem) {
        guard let paths = sender.representedObject as? [String] else { return }
        let urls = paths.map { URL(fileURLWithPath: $0) }
        hide(restoreFocus: false)
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    @objc private func ctxDeleteItem(_ sender: NSMenuItem) {
        guard let itemID = sender.representedObject as? String else { return }
        changeHistory { storage in
            try storage.deleteItem(id: itemID)
            return nil
        }
    }

    // MARK: - Screen & Event Monitors

    private func targetScreen(for app: NSRunningApplication?) -> NSScreen? {
        let screens = NSScreen.screens
        // 快捷键操作时鼠标可能停在另一台显示器。只在多屏时查询前台应用最靠前的普通窗口。
        if screens.count > 1, let app,
           let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                     kCGNullWindowID) as? [[String: Any]],
           let window = windows.first(where: {
               $0[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier &&
               $0[kCGWindowLayer as String] as? Int == 0
           }),
           let bounds = window[kCGWindowBounds as String] as? [String: Any],
           let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
           let index = Self.screenIndex(for: frame, screens: screens.map(\.frame)) {
            return screens[index]
        }
        let mouseLocation = NSEvent.mouseLocation
        return screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) })
            ?? NSScreen.main
            ?? screens.first
    }

    static func screenIndex(for window: CGRect, screens: [CGRect]) -> Int? {
        // Quartz 以主屏左上角为原点，AppKit 以左下角为原点。跨屏窗口取可见面积最大的一侧。
        guard let primary = screens.first else { return nil }
        var frame = window
        frame.origin.y = primary.maxY - window.maxY
        var best: Int?
        var largest: CGFloat = 0
        for (index, screen) in screens.enumerated() {
            let overlap = screen.intersection(frame)
            let area = overlap.width * overlap.height
            if area > largest {
                largest = area
                best = index
            }
        }
        return best
    }

    private func installMonitors() {
        removeMonitors()
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.panel.isVisible else { return }
                if self.quickLookController.isVisible || self.pinboardTabBar.isPopoverShown || NSApp.modalWindow != nil { return }
                let mouseLoc = NSEvent.mouseLocation
                if !self.panel.frame.contains(mouseLoc) {
                    self.hide(restoreFocus: false)
                }
            }
        }
        // Local key monitor handles Space / Esc when QLPreviewPanel is frontmost
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self, self.panel.isVisible else { return event }
            if self.quickLookController.isVisible {
                let code = Int(event.keyCode)
                if code == ShelfKeyRouter.kVK_Space || code == ShelfKeyRouter.kVK_Escape {
                    self.quickLookController.closeIfVisible()
                    self.panel.makeKey()
                    return nil
                }
            }
            return event
        }
    }

    private func removeMonitors() {
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMonitor = nil
        }
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
    }
}

extension ShelfWindowController: NSSearchFieldDelegate {
    public func controlTextDidChange(_ obj: Notification) {
        if hasSearchMarkedText {
            cancelReload()
            return
        }
        searchQuery = searchField.stringValue
        selectedIndex = 0
        reloadItems(debounce: true)
    }
}

extension ShelfWindowController: NSCollectionViewDataSource, NSCollectionViewDelegate {
    public func collectionView(_ collectionView: NSCollectionView, willDisplay item: NSCollectionViewItem,
                               forRepresentedObjectAt indexPath: IndexPath) {
        loadMoreIfNeeded(at: indexPath.item)
    }

    public func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        items.count
    }

    public func collectionView(
        _ collectionView: NSCollectionView,
        itemForRepresentedObjectAt indexPath: IndexPath
    ) -> NSCollectionViewItem {
        let cell = collectionView.makeItem(
            withIdentifier: ClipCardViewItem.identifier,
            for: indexPath
        ) as! ClipCardViewItem

        let idx = indexPath.item
        if idx < items.count {
            configure(cell, at: idx)
            cell.onDoubleClick = { [weak self] in
                self?.performCardAction(at: idx, mode: .originalFormat, simulatePaste: true)
            }
            cell.onContextMenu = { [weak self] _ in
                self?.makeContextMenu(for: idx)
            }
        }
        return cell
    }

    private func configure(_ card: ClipCardViewItem, at index: Int) {
        // 只有看板视图使用看板色，历史中的收藏仍显示来源和时间。
        let color = selectedPinboardID.flatMap { id in pinboards.first { $0.id == id }?.colorHex }
        card.configure(with: items[index].preview, index: index, storage: storage, boardColorHex: color,
                       showShortcutHint: isCommandHeld && !loadingFromEnd, wrapTextPreviews: wrapTextPreviews)
    }

    public func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        if let first = indexPaths.first {
            selectedIndex = first.item
        }
    }

    public func collectionView(
        _ collectionView: NSCollectionView,
        pasteboardWriterForItemAt indexPath: IndexPath
    ) -> (any NSPasteboardWriting)? {
        guard indexPath.item < items.count else { return nil }
        let pbItem = NSPasteboardItem()
        pbItem.setString(items[indexPath.item].id, forType: ClioDragType.itemID)
        return pbItem
    }
}
