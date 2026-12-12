import AppKit
import ClipCapture
import ClipCore
import ClipStorage
@testable import ClipUI
import Testing

@MainActor
private func descendants<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
    view.subviews.compactMap { $0 as? T } + view.subviews.flatMap { descendants(type, in: $0) }
}

@MainActor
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

@MainActor
@Test("Opening restores history and preferred selection, including source on pinned cards")
func shelfReopen() async throws {
    _ = NSApplication.shared
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let db = try DatabaseManager(baseDirectory: dir)
    let board = try db.createPinboard(name: "Test", colorHex: "#336699")
    for text in ["First", "Second"] {
        let item = try db.upsertClip(NewClipPayload(contentHash: text, contentType: .text,
            title: text, plainText: text, sourceAppName: "TestApp", representations: [],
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
