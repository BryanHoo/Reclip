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
