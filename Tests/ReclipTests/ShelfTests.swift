import AppKit
@testable import ClipCapture
import ClipCore
import ClipStorage
@testable import ClipUI
import SwiftUI
import Testing

@MainActor
private func descendants<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
    view.subviews.compactMap { $0 as? T } + view.subviews.flatMap { descendants(type, in: $0) }
}

@MainActor
@Test("Shelf follows the front window across horizontal and stacked displays")
func shelfTargetScreen() {
    let screens = [
        CGRect(x: 0, y: 0, width: 1440, height: 900),
        CGRect(x: -1280, y: 0, width: 1280, height: 800),
        CGRect(x: 0, y: 900, width: 1920, height: 1080)
    ]
    // 跨屏窗口水平移动，左右可见面积相同时优先主屏。再按比例缩放，选择应保持不变。
    for scale: CGFloat in [0.5, 1, 2] {
        let transform = CGAffineTransform(scaleX: scale, y: scale)
        let scaled = screens.map { $0.applying(transform) }
        for x in stride(from: -800, through: 0, by: 20) {
            let frame = CGRect(x: x, y: 200, width: 800, height: 500).applying(transform)
            #expect(ShelfWindowController.screenIndex(for: frame, screens: scaled) == (x < -400 ? 1 : 0))
        }
    }
    #expect(ShelfWindowController.screenIndex(for: CGRect(x: 40, y: -750, width: 900, height: 800), screens: screens) == 2)
    #expect(ShelfWindowController.screenIndex(for: CGRect(x: 0, y: 0, width: 1440, height: 900), screens: screens) == 0)
    #expect(ShelfWindowController.screenIndex(for: CGRect(x: 2000, y: 20, width: 900, height: 800), screens: screens) == nil)
}

// 打开真实面板会影响同一进程中离屏列表的滚动回调，这些界面测试需要分开运行。
@Suite(.serialized)
@MainActor
struct ShelfWindowTests {
    @Test("Settings tabs respond across the full height of the navigation bar")
    func settingsTabHitAreas() async throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let defaults = try #require(UserDefaults(suiteName: dir.lastPathComponent))
        defer {
            defaults.removePersistentDomain(forName: dir.lastPathComponent)
            try? FileManager.default.removeItem(at: dir)
        }
        let model = SettingsViewModel(settingsStore: SettingsStore(defaults: defaults),
            storage: try DatabaseManager(baseDirectory: dir), onDataChanged: {})
        let controller = NSHostingController(rootView: SettingsView(viewModel: model, onCheckForUpdates: {}))
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.makeKeyAndOrderFront(nil)
        controller.view.layoutSubtreeIfNeeded()
        await Task.yield()

        // 沿标签上、下内边距和中心从右向左点击，三条轨迹应按同样的次序切换所有设置页。
        // 事件只发送给测试窗口，不移动指针，也不向系统事件队列注入点击。
        let bounds = controller.view.bounds
        for offset: CGFloat in [34, 45, 56] {
            var visited: [SettingsTab] = []
            for x in stride(from: bounds.maxX - 24, through: 180, by: -16) {
                let point = NSPoint(x: x, y: bounds.height - offset)
                let before = model.selectedTab
                for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                    let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                    window.sendEvent(event)
                }
                await Task.yield()
                if model.selectedTab != before { visited.append(model.selectedTab) }
            }
            #expect(visited == Array(SettingsTab.allCases.reversed()), "纵向偏移 \(offset)")
        }
    }

    @Test("Changed and deleted clips cancel the action and refresh filtered results", arguments: [true, false])
    func staleShelfAction(delete: Bool) async throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try DatabaseManager(baseDirectory: dir)
        let item = try db.upsertClip(NewClipPayload(contentHash: "before", contentType: .text,
            title: "before", plainText: "before", representations: [])).item
        let shelf = ShelfWindowController(storage: db, pasteExecutor: PasteExecutor(storage: db, monitor: nil))
        let root = try #require(shelf.panel.contentView)
        let list = try #require(descendants(NSCollectionView.self, in: root).first)
        shelf.setContentTypeFilter(.text)
        for _ in 0..<100 where list.numberOfItems(inSection: 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
        try #require(list.numberOfItems(inSection: 0) == 1)
        if delete {
            try db.deleteItem(id: item.id)
        } else {
            try db.updatePlainText(itemID: item.id, newText: "#123456")
        }
        shelf.withFullItem(at: 0) { _ in Issue.record("An outdated card must not supply content") }
        for _ in 0..<100 where list.numberOfItems(inSection: 0) > 0 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(list.numberOfItems(inSection: 0) == 0)
    }

    @Test("Shelf actions load full multi-megabyte text and OCR and cancel pending reads when hidden")
    func shelfOriginalContent() async throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try DatabaseManager(baseDirectory: dir)
        let text = String(repeating: "0123456789abcdef", count: 131_072) + "末尾"
        let item = try db.upsertClip(NewClipPayload(contentHash: "large", contentType: .text, title: "Large",
            plainText: text, previewMeta: PreviewMetadata(charCount: text.count), representations: [])).item
        let ocr = String(repeating: "OCR content ", count: 1_000)
        try db.updateOCRText(itemID: item.id, ocrText: ocr)
        let executor = PasteExecutor(storage: db, monitor: nil)
        let shelf = ShelfWindowController(storage: db, pasteExecutor: executor)
        let root = try #require(shelf.panel.contentView)
        let list = try #require(descendants(NSCollectionView.self, in: root).first)
        shelf.prepareForOpen()
        for _ in 0..<100 where list.isHidden { try await Task.sleep(for: .milliseconds(20)) }
        try #require(list.numberOfItems(inSection: 0) == 1)
        let card = shelf.collectionView(list, itemForRepresentedObjectAt: IndexPath(item: 0, section: 0))
        let labels = descendants(NSTextField.self, in: card.view)
        #expect(labels.contains { $0.stringValue == "\(text.count) 个字符" })
        #expect(labels.contains { $0.stringValue == String(text.prefix(1024)) + "…" })

        shelf.withFullItem(at: 0) { _ in Issue.record("Hidden shelf must discard pending content") }
        shelf.isScreenSharingMode = true
        await Task.yield()
        shelf.isScreenSharingMode = false
        var loaded: ClipItem?
        shelf.withFullItem(at: 0) { loaded = $0 }
        for _ in 0..<100 where loaded == nil { try await Task.sleep(for: .milliseconds(20)) }
        let original = try #require(loaded)
        #expect(original.ocrText == ocr)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        // 没有其他格式时，原格式粘贴也必须回退到完整正文。
        for mode: PasteMode in [.plainText, .originalFormat] {
            let reps = try PasteExecutor.prepareRepresentations(item: original, mode: mode, storage: db)
            _ = try executor.writeToPasteboard(board, item: original, mode: mode, representations: reps)
            #expect(board.string(forType: .string) == text)
        }
    }

    @Test("Reopening the nonactivating shelf follows the active full-screen Space")
    func shelfSpaceBehavior() async throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try DatabaseManager(baseDirectory: dir)
        let shelf = ShelfWindowController(storage: db, pasteExecutor: PasteExecutor(storage: db, monitor: nil))
        defer { shelf.isScreenSharingMode = true }
        let panel = shelf.panel
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.collectionBehavior.contains([.moveToActiveSpace, .canJoinAllApplications, .fullScreenAuxiliary]))
        #expect(!panel.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(panel.animationBehavior == .none)

        shelf.toggle()
        try #require(panel.isVisible && panel.isOnActiveSpace)
        shelf.toggle()
        for _ in 0..<50 where panel.isVisible {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(!panel.isVisible)
        shelf.toggle()
        #expect(panel.isVisible && panel.isOnActiveSpace)
    }

    @Test("Scrolling past 200 records, refreshing and changing source filters")
    func shelfPages() async throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try DatabaseManager(baseDirectory: dir)
        let board = try db.createPinboard(name: "Work")
        for i in 0..<205 {
            let text = "entry \(i)"
            let item = try db.upsertClip(NewClipPayload(contentHash: text, contentType: .text,
                title: text, plainText: text, sourceAppName: i < 3 ? "Notes" : "Mail",
                representations: [], timestamp: Double(i))).item
            if i < 5 { try db.addItem(item.id, toPinboard: board.id) }
        }
        #expect(try db.sourceAppNames() == ["Mail", "Notes"])
        let page = try db.searchClips(query: "entry", contentType: .text, pinboardID: board.id,
                                      sourceApp: "Notes", limit: 2, offset: 1)
        #expect(page.map(\.title) == ["entry 1", "entry 0"])
        let reverse = try db.searchClips(query: "entry", contentType: .text, pinboardID: board.id,
                                         sourceApp: "Notes", limit: 2, fromEnd: true)
        #expect(reverse.map(\.title) == ["entry 0", "entry 1"])
        #expect(try db.searchClips(query: "", pinboardID: board.id, limit: 2, fromEnd: true)
            .map(\.title) == ["entry 4", "entry 3"])
        let shelf = ShelfWindowController(storage: db, pasteExecutor: PasteExecutor(storage: db, monitor: nil))
        let root = try #require(shelf.panel.contentView)
        let list = try #require(descendants(NSCollectionView.self, in: root).first)
        func waitForCount(_ count: Int) async throws {
            for _ in 0..<100 {
                root.layoutSubtreeIfNeeded()
                if !list.isHidden && list.numberOfItems(inSection: 0) == count { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(list.numberOfItems(inSection: 0) == count)
        }
        shelf.prepareForOpen()
        try await waitForCount(40)
        #expect(shelf.dispatch(.jumpToEnd))
        for _ in 0..<100 where list.selectionIndexPaths.first?.item != 39 {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(list.selectionIndexPaths.first?.item == 39)
        let lastCard = shelf.collectionView(list, itemForRepresentedObjectAt: IndexPath(item: 39, section: 0))
        #expect(descendants(NSTextField.self, in: lastCard.view).contains { $0.stringValue == "entry 0" })
        list.scrollToItems(at: [IndexPath(item: 0, section: 0)], scrollPosition: .left)
        try await waitForCount(80)
        #expect(list.selectionIndexPaths.first?.item == 79)
        #expect(shelf.dispatch(.jumpToStart))
        try await waitForCount(40)
        #expect(list.selectionIndexPaths.first?.item == 0)
        let firstCard = shelf.collectionView(list, itemForRepresentedObjectAt: IndexPath(item: 0, section: 0))
        #expect(descendants(NSTextField.self, in: firstCard.view).contains { $0.stringValue == "entry 204" })
        for count in [80, 120, 160, 200, 205] {
            let last = IndexPath(item: list.numberOfItems(inSection: 0) - 1, section: 0)
            list.scrollToItems(at: [last], scrollPosition: .right)
            try await waitForCount(count)
        }
        shelf.setSourceAppFilter("Notes")
        try await waitForCount(3)
        try db.deleteItem(id: page[0].id)
        shelf.reloadItems()
        try await waitForCount(2)
        shelf.setContentTypeFilter(.image)
        try await waitForCount(0)
        shelf.prepareForOpen()
        try await waitForCount(40)
        _ = try db.upsertClip(NewClipPayload(contentHash: "latest", contentType: .text,
            title: "latest", plainText: "latest", sourceAppName: "Mail", representations: [], timestamp: 300))
        list.scrollToItems(at: [IndexPath(item: 39, section: 0)], scrollPosition: .right)
        try await waitForCount(80)
        let card = shelf.collectionView(list, itemForRepresentedObjectAt: IndexPath(item: 0, section: 0))
        #expect(descendants(NSTextField.self, in: card.view).contains { $0.stringValue == "latest" })
    }

    @Test("Screen sharing closes the shelf, blocks reopening and keeps recording until unlocked")
    func shelfScreenSharing() async throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try DatabaseManager(baseDirectory: dir)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let monitor = PasteboardMonitor(storage: db, pasteboard: board, privacyGuard: PrivacyGuard(ignoredBundleIDs: []))
        monitor.start()
        defer { monitor.stop() }
        let shelf = ShelfWindowController(storage: db, pasteExecutor: PasteExecutor(storage: db, monitor: monitor))
        let status = StatusBarController(monitor: monitor, storage: db, isVisible: false,
            onScreenSharingModeChanged: { shelf.isScreenSharingMode = $0 },
            onToggleShelf: { shelf.toggle() }, onOpenSettings: {}, onHistoryCleared: {})
        let menu = NSMenu()
        status.menuNeedsUpdate(menu)
        shelf.show()
        defer { shelf.isScreenSharingMode = true }
        try #require(shelf.isVisible)
        let index = try #require(menu.items.firstIndex { $0.title == "屏幕共享模式" })
        menu.performActionForItem(at: index)
        #expect(!shelf.isVisible)
        status.menuNeedsUpdate(menu)
        #expect(menu.item(withTitle: "屏幕共享模式")?.state == .on)
        #expect(menu.item(withTitle: "打开 Reclip")?.isEnabled == false)
        shelf.toggle()
        #expect(!shelf.isVisible)
        #expect(!shelf.dispatch(.toggleQuickLook))

        board.clearContents()
        board.setString("shared", forType: .string)
        for _ in 0..<40 {
            if try !db.fetchHistory().isEmpty { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(try db.fetchHistory().map(\.plainText) == ["shared"])
        menu.performActionForItem(at: index)
        #expect(!shelf.isVisible)
        status.menuNeedsUpdate(menu)
        menu.performActionForItem(at: try #require(menu.items.firstIndex { $0.title == "打开 Reclip" }))
        #expect(shelf.isVisible)
    }

    @Test("Wake and display changes recover the shelf without opening history during screen sharing")
    func shelfDisplayRecovery() throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try DatabaseManager(baseDirectory: dir)
        let shelf = ShelfWindowController(storage: db, pasteExecutor: PasteExecutor(storage: db, monitor: nil))
        defer { shelf.isScreenSharingMode = true }
        let original = shelf.panel
        let root = try #require(original.contentView)
        shelf.isScreenSharingMode = true
        // 各种唤醒与屏幕重配序列都不能解除屏幕共享锁定。
        for sequence in 0..<8 {
            for step in 0..<3 {
                if sequence & (1 << step) == 0 {
                    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared)
                } else {
                    NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
                }
                shelf.toggle()
                #expect(!shelf.isVisible)
            }
        }
        shelf.isScreenSharingMode = false
        shelf.toggle()
        let awake = shelf.panel
        #expect(awake !== original)
        #expect(awake.sharingType == .none)
        #expect(awake.contentView === root)
        #expect(awake.isVisible && awake.isOnActiveSpace)

        // 模拟显示器重配时系统改变窗口层级，已打开的面板应继续可用。
        awake.level = .normal
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        #expect(shelf.panel.level == .statusBar)
        #expect(shelf.isVisible)
        shelf.isScreenSharingMode = true
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        shelf.setHideFromScreenCapture(false)
        shelf.isScreenSharingMode = false
        shelf.show()
        #expect(shelf.panel !== awake)
        #expect(shelf.panel.sharingType == .readOnly)
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
            timestamp: 1, windowNumber: shelf.panel.windowNumber, context: nil, characters: "f",
            charactersIgnoringModifiers: "f", isARepeat: false, keyCode: UInt16(ShelfKeyRouter.kVK_F)))
        #expect(shelf.panel.performKeyEquivalent(with: event))
        #expect(descendants(NSSearchField.self, in: root).first?.currentEditor() != nil)
    }

    @Test("Toast follows the active Space and a new message replaces the previous one")
    func toastSpaceBehavior() async throws {
        let app = NSApplication.shared
        func showToast() throws -> NSWindow {
            let text = UUID().uuidString
            ToastHUD.shared.show(message: text, duration: 0.1)
            return try #require(app.windows.first { window in
                guard window.isVisible, let view = window.contentView else { return false }
                return descendants(NSTextField.self, in: view).contains { $0.stringValue == text }
            })
        }
        let first = try showToast()
        let second = try showToast()
        defer { second.orderOut(nil) }
        #expect(first === second || !first.isVisible)
        #expect(second.isOnActiveSpace)
        #expect(second.collectionBehavior.contains([.moveToActiveSpace, .fullScreenAuxiliary]))
        #expect(!second.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(second.sharingType == .none)
        for _ in 0..<60 where second.isVisible {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!second.isVisible)
    }
}

@MainActor
@Test("File cards resolve icons asynchronously, remember missing apps and respect reuse")
func fileCardIcons() async throws {
    _ = NSApplication.shared
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let db = try DatabaseManager(baseDirectory: dir)
    let url = dir.appendingPathComponent("notes.txt")
    try Data("notes".utf8).write(to: url)
    let missing = "com.reclip.missing.\(UUID())"
    var meta = PreviewMetadata(filePaths: [url.path])
    var item = ClipItem(contentHash: "file", contentType: .file, title: "notes.txt", sourceBundleID: missing,
                        previewMetaJSON: meta.toJSONString(), byteSize: 5)
    let card = ClipCardViewItem()
    let view = card.view
    card.configure(with: item, index: 0, storage: db)
    let name = try #require(descendants(NSTextField.self, in: view).first { $0.stringValue == "notes.txt" })
    let body = try #require(name.superview)
    let icon = try #require(body.subviews.compactMap { $0 as? NSImageView }.first { !$0.isHidden })
    let placeholder = try #require(icon.image)
    let extractor = AppIconColorExtractor.shared
    for _ in 0..<100 where icon.image === placeholder || extractor.cachedAppearance(forBundleID: missing) == nil {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(icon.image != nil && icon.image !== placeholder)
    let cached = try #require(extractor.cachedAppearance(forBundleID: missing))
    #expect(cached.icon == nil && cached.accent == nil)

    // 同一条记录改为仅保留引用时，前一次异步图标查询不应再更新卡片。
    card.configure(with: item, index: 0, storage: db)
    meta.fileReferenceOnly = true
    item.previewMetaJSON = meta.toJSONString()
    card.configure(with: item, index: 0, storage: db)
    let genericIcon = try #require(icon.image)
    try await Task.sleep(for: .milliseconds(100))
    #expect(icon.image === genericIcon)
}

@MainActor
@Test("Image file cards respect capture settings on initial copy and subsequent merges")
func fileImageCapture() async throws {
    _ = NSApplication.shared
    let suite = "ReclipTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    let board = NSPasteboard.withUniqueName()
    defer {
        board.releaseGlobally()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }
    let db = try DatabaseManager(baseDirectory: dir)
    let url = dir.appendingPathComponent("private.gif")
    let gif = try #require(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="))
    try gif.write(to: url)
    let store = SettingsStore(defaults: defaults)
    let monitor = PasteboardMonitor(storage: db, pasteboard: board,
        privacyGuard: PrivacyGuard(ignoredBundleIDs: []), settingsStore: store)
    monitor.start()
    defer { monitor.stop() }
    let card = ClipCardViewItem()
    let view = card.view
    for (index, enabled) in [false, true, false].enumerated() {
        store.update { $0.captureImages = enabled }
        board.clearContents()
        try #require(board.writeObjects([url as NSURL]))
        for _ in 0..<50 {
            if try db.fetchHistory().first?.duplicateCount == index { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        let item = try #require(try db.fetchHistory().first)
        try #require(item.duplicateCount == index)
        #expect(item.contentType == .file)
        if index == 0 {
            try db.updateCustomTitle(itemID: item.id, customTitle: "备注")
        } else {
            #expect(item.previewMeta.customTitle == "备注")
        }
        card.configure(with: item, index: 0, storage: db)
        let name = try #require(descendants(NSTextField.self, in: view).first { $0.stringValue == url.lastPathComponent })
        if enabled {
            for _ in 0..<50 where !name.stringValue.contains("1 × 1") {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(name.stringValue.contains("1 × 1"))
        } else {
            let icons = try #require(name.superview).subviews.compactMap { $0 as? NSImageView }
            #expect(icons.contains { !$0.isHidden && $0.image != nil })
        }
    }
    monitor.stop()
    let file = try #require(try db.fetchHistory().first)
    let reps = try PasteExecutor.prepareRepresentations(item: file, mode: .originalFormat, storage: db)
    let executor = PasteExecutor(storage: db, monitor: nil)
    _ = try executor.writeToPasteboard(board, item: file, mode: .originalFormat, representations: reps)
    #expect(board.string(forType: .fileURL) == url.absoluteString)
}

@MainActor
@Test("Image caption shows original bytes and reserves shortcut space on narrow cards", arguments: [182, 215, 260])
func imageCaption(width: Int) throws {
    _ = NSApplication.shared
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let db = try DatabaseManager(baseDirectory: dir)
    var meta = PreviewMetadata(imageWidth: 12000, imageHeight: 10000)
    meta.imageByteSize = 123456
    let item = ClipItem(contentHash: "caption", contentType: .image, title: "image", ocrText: "文字",
                        previewMetaJSON: meta.toJSONString(), byteSize: 9000000)
    let card = ClipCardViewItem()
    let view = card.view
    view.setFrameSize(NSSize(width: width, height: 230))
    card.configure(with: item, index: 0, storage: db)
    view.layoutSubtreeIfNeeded()
    let labels = descendants(NSTextField.self, in: view)
    let caption = try #require(labels.first { $0.stringValue.hasPrefix("12000 × 10000") })
    #expect(caption.stringValue.contains(ByteCountFormatter.string(fromByteCount: 123456, countStyle: .file)))
    let frame = caption.convert(caption.bounds, to: view)
    card.setShortcutHintVisible(true)
    view.layoutSubtreeIfNeeded()
    let key = try #require(labels.first { $0.stringValue == "⌘1" })
    #expect(frame.width > 0 && frame.maxX < key.convert(key.bounds, to: view).minX)
    #expect(frame == caption.convert(caption.bounds, to: view))
}

@MainActor
@Test("Log previews stop after twelve lines and keep the original character count")
func boundedLogPreview() throws {
    _ = NSApplication.shared
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let db = try DatabaseManager(baseDirectory: dir)
    let text = String(repeating: "日志行\r\n", count: 50_000)
    let item = ClipItem(contentHash: "log", contentType: .code, title: "Log", plainText: text,
                        previewMetaJSON: PreviewMetadata(charCount: text.count).toJSONString(), byteSize: Int64(text.utf8.count))
    let card = ClipCardViewItem()
    let view = card.view
    card.configure(with: item, index: 0, storage: db)
    let labels = descendants(NSTextField.self, in: view)
    let preview = try #require(labels.first { $0.stringValue.hasPrefix("日志行") })
    #expect(preview.stringValue.split(whereSeparator: \.isNewline).count == 12)
    #expect(preview.stringValue.hasSuffix("…"))
    #expect(labels.contains { $0.stringValue == "\(text.count) 个字符" })
}

@MainActor
@Test("Long text wraps within the card before truncating the last visible line")
func cardTextWrapping() throws {
    _ = NSApplication.shared
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let db = try DatabaseManager(baseDirectory: dir)
    let text = String(repeating: "这是一段没有手动换行的长文本。", count: 20)
    let item = ClipItem(contentHash: "long", contentType: .text, title: "Long",
                        plainText: text, byteSize: Int64(text.utf8.count))
    let card = ClipCardViewItem()
    let view = card.view
    card.configure(with: item, index: 0, storage: db)
    view.layoutSubtreeIfNeeded()
    let preview = try #require(descendants(NSTextField.self, in: view).first { $0.stringValue == text })
    let font = try #require(preview.font)
    #expect(preview.frame.height > 2 * font.pointSize)
    #expect(preview.frame.height < view.bounds.height)
    #expect(preview.cell?.truncatesLastVisibleLine == true)

    card.configure(with: item, index: 0, storage: db, wrapTextPreviews: false)
    view.layoutSubtreeIfNeeded()
    #expect(preview.frame.height > 0)
    #expect(preview.frame.height < 2 * font.pointSize)
}

@Test("Reclip starts with defaults and leaves Clio settings and update reminders untouched",
      arguments: ["{}", "invalid", #"{"showMenuBarIcon":false,"fetchLinkThumbnails":true}"#])
func independentPreferences(legacy: String) throws {
    let suite = "ReclipTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    // 把旧键放入隔离的测试域，确保即使旧值可见，也不会回退读取或覆盖它们。
    let old = Data(legacy.utf8)
    defaults.set(old, forKey: "com.clio.settings.v1")
    defaults.set("first", forKey: "com.clio.updates.lastBoot")
    defaults.set("1.0", forKey: "com.clio.updates.ignoredVersion")

    let store = SettingsStore(defaults: defaults)
    let reminders = UpdateReminders(defaults: defaults)
    #expect(store.current == ClioSettings())
    #expect(reminders.ignoredVersion == nil)
    #expect(reminders.beginAutomaticCheck(bootID: "first"))
    store.update { $0.captureImages = false }
    reminders.ignoredVersion = "2.0"
    #expect(reminders.beginAutomaticCheck(bootID: "second"))
    #expect(SettingsStore(defaults: defaults).current == ClioSettings(captureImages: false))
    #expect(defaults.data(forKey: "com.clio.settings.v1") == old)
    #expect(defaults.string(forKey: "com.clio.updates.lastBoot") == "first")
    #expect(defaults.string(forKey: "com.clio.updates.ignoredVersion") == "1.0")
}

@MainActor
@Test("New and partial Reclip settings default to 500 MB and manual cleanup uses the saved limit")
func storageLimitSettings() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let defaults = try #require(UserDefaults(suiteName: dir.lastPathComponent))
    defer {
        defaults.removePersistentDomain(forName: dir.lastPathComponent)
        try? FileManager.default.removeItem(at: dir)
    }
    let db = try DatabaseManager(baseDirectory: dir)
    #expect(SettingsStore(defaults: defaults).current.retentionPolicy.maxStorageBytes == 500_000_000)
    let partial = Data(#"{"retentionPolicy":{"maxItemCount":500,"maxAgeDays":7}}"#.utf8)
    defaults.set(partial, forKey: "com.reclip.settings.v1")
    let model = SettingsViewModel(settingsStore: SettingsStore(defaults: defaults), storage: db, onDataChanged: {})
    #expect(model.maxStorageBytes == 500_000_000)
    model.maxStorageBytes = 4
    model.saveGeneralSettings()

    let restored = SettingsStore(defaults: defaults)
    #expect(restored.current.retentionPolicy == RetentionPolicy(maxItemCount: 500, maxAgeDays: 7, maxStorageBytes: 4))
    let reopened = SettingsViewModel(settingsStore: restored, storage: db, onDataChanged: {})
    for text in ["old", "new"] {
        _ = try db.upsertClip(NewClipPayload(contentHash: text, contentType: .text, title: text,
            plainText: text, representations: [.init(uti: "public.utf8-plain-text", data: Data(text.utf8))]))
    }
    reopened.runGCNow()
    for _ in 0..<100 where reopened.isMaintaining { try await Task.sleep(for: .milliseconds(20)) }
    #expect(try db.fetchHistory().map(\.title) == ["new"])
    reopened.maxStorageBytes = 0
    reopened.saveGeneralSettings()
    #expect(SettingsStore(defaults: defaults).current.retentionPolicy.maxStorageBytes == nil)
}

@MainActor
@Test("Rapid policy changes leave the final duplicate scan and fingerprint rules active")
func latestDedupScan() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let defaults = try #require(UserDefaults(suiteName: dir.lastPathComponent))
    defer {
        defaults.removePersistentDomain(forName: dir.lastPathComponent)
        try? FileManager.default.removeItem(at: dir)
    }
    let db = try DatabaseManager(baseDirectory: dir)
    for text in ["original", " original ", "unique"] {
        _ = try db.upsertClip(NewClipPayload(contentHash: text, contentType: .text, title: text,
            plainText: text, representations: []), policy: .init(strategy: .disabled))
    }
    let model = SettingsViewModel(settingsStore: SettingsStore(defaults: defaults), storage: db, onDataChanged: {})
    for ignore in [false, true, false, true] {
        model.ignoreWhitespaceDifferences = ignore
        model.saveDeduplicationSettings()
    }
    for _ in 0..<100 where model.isScanningDuplicates { try await Task.sleep(for: .milliseconds(20)) }
    let report = try #require(model.duplicateScanReport)
    #expect(report.scannedItemCount == 3)
    #expect(report.totalDuplicateItemCount == 1)
    #expect(try db.scanDuplicates(policy: .default).totalDuplicateItemCount == 1)
    #expect(try db.scanDuplicates(policy: .init(ignoreWhitespaceDifferences: false)).groups.isEmpty)
}

@MainActor
@Test("Opening restores history and preferred selection, including source on pinned cards")
func shelfReopen() async throws {
    _ = NSApplication.shared
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let db = try DatabaseManager(baseDirectory: dir)
    let board = try db.createPinboard(name: "Test", colorHex: "#336699")
    let samples = ["First", "#00AAFF"]
    for text in samples {
        let classification = ContentClassifier.classify(plainText: text)
        let item = try db.upsertClip(NewClipPayload(contentHash: text, contentType: classification.contentType,
            title: text, plainText: text, sourceAppName: "TestApp", previewMeta: classification.previewMeta, representations: [],
            timestamp: Date().timeIntervalSince1970 - 125)).item
        if text == "First" { try db.addItem(item.id, toPinboard: board.id) }
    }
    let shelf = ShelfWindowController(storage: db, pasteExecutor: PasteExecutor(storage: db, monitor: nil))
    let root = try #require(shelf.panel.contentView)
    let list = try #require(descendants(NSCollectionView.self, in: root).first)
    let field = try #require(descendants(NSSearchField.self, in: root).first)

    func waitForOpen() async throws {
        for _ in 0..<100 where list.isHidden { try await Task.sleep(for: .milliseconds(20)) }
        try #require(list.numberOfItems(inSection: 0) == 2)
    }
    shelf.prepareForOpen()
    try await waitForOpen()
    #expect(list.selectionIndexPaths == [IndexPath(item: 1, section: 0)])
    for index in 0..<2 {
        let card = shelf.collectionView(list, itemForRepresentedObjectAt: IndexPath(item: index, section: 0))
        let fields = descendants(NSTextField.self, in: card.view)
        #expect(fields.contains { !$0.isHidden && $0.stringValue.contains("TestApp") && $0.stringValue.contains("分钟前") })
    }
    // 结果数不变时也要在文本与色卡之间正确切换，不得叠加上一次搜索的内容。
    for query in samples + ["First"] {
        field.stringValue = query
        shelf.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        let first = IndexPath(item: 0, section: 0)
        func showsResult() -> Bool {
            root.layoutSubtreeIfNeeded()
            guard list.numberOfItems(inSection: 0) == 1, let card = list.item(at: first) else { return false }
            let labels = descendants(NSTextField.self, in: card.view).filter { !$0.isHiddenOrHasHiddenAncestor }
            return labels.map(\.stringValue).filter(samples.contains) == [query]
        }
        for _ in 0..<100 where !showsResult() { try await Task.sleep(for: .milliseconds(20)) }
        try #require(showsResult())
        #expect(list.selectionIndexPaths == [first])
    }
    shelf.switchPinboard(delta: 1)
    shelf.setContentTypeFilter(.image)
    field.stringValue = "missing"
    shelf.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
    shelf.selectFirstOnOpen = true
    shelf.prepareForOpen()
    #expect(field.stringValue.isEmpty)
    try await waitForOpen()
    #expect(list.selectionIndexPaths == [IndexPath(item: 0, section: 0)])
}
