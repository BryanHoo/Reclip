import ClipCore
@testable import ClipCapture
@testable import ClipStorage
import GRDB
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@Suite("ClipStorage Engine Tests")
struct ClipStorageTests {
    private func makeTempDB() throws -> (DatabaseManager, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClioTests-\(UUID().uuidString)", isDirectory: true)
        let db = try DatabaseManager(baseDirectory: dir)
        return (db, dir)
    }

    private func makeSamplePNG(width: Int = 800, height: Int = 600) -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cgImage = ctx.makeImage()!

        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, cgImage, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
    }

    @Test("Reclip uses its own directory and never opens the legacy Clio database", arguments: [0, 1, 4096])
    func independentStorage(size: Int) throws {
        #expect(DatabaseManager.defaultBaseDirectory().lastPathComponent == "Reclip")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 旧库即使无法打开，也不应阻止新库初始化或被替换。
        let legacy = dir.appendingPathComponent("clio.sqlite")
        let original = Data(repeating: 0xFF, count: size)
        try original.write(to: legacy)
        let db = try DatabaseManager(baseDirectory: dir)
        #expect(db.databaseURL.lastPathComponent == "reclip.sqlite")
        #expect(try db.fetchHistory().isEmpty)
        #expect(try Data(contentsOf: legacy) == original)
    }

    // 独立连接先取得写锁，待被测操作开始后再提交，让读快照能看到提交前的记录。
    private func duringWrite<T: Sendable>(in db: DatabaseManager,
        edit: @escaping @Sendable (Database) throws -> Void,
        operation: @escaping @Sendable () throws -> T) async throws -> T {
        let other = try DatabaseQueue(path: db.databaseURL.path)
        let started = DispatchSemaphore(value: 0)
        let work = try await other.write { connection in
            try edit(connection)
            let task = Task.detached {
                started.signal()
                return try operation()
            }
            try #require(started.wait(timeout: .now() + 2) == .success)
            Thread.sleep(forTimeInterval: 0.15)
            return task
        }
        return try await work.value
    }

    @Test("A capture survives a short write lock held by a second SQLite connection")
    func captureDuringWriteLock() async throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let saved = try await duringWrite(in: db, edit: { connection in
            try connection.execute(sql: "UPDATE pinboards SET sort_order = sort_order")
        }) {
            try db.upsertClip(NewClipPayload(contentHash: "busy", contentType: .text,
                title: "busy", plainText: "busy", representations: []))
        }
        #expect(try db.fetchHistory().map(\.id) == [saved.item.id])
    }

    @Test("Rebuilding image fingerprints preserves an edit committed during the scan")
    func editDuringRebuild() async throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let png = makeSamplePNG()
        let item = try db.upsertClip(NewClipPayload(contentHash: "photo", contentType: .image,
            title: "photo", representations: [.init(uti: "public.png", data: png)]),
            policy: .init(deduplicateImagesByPixels: false)).item
        try await duringWrite(in: db, edit: { connection in
            try connection.execute(sql: "UPDATE clip_items SET preview_meta_json = ? WHERE id = ?",
                arguments: [PreviewMetadata(customTitle: "new").toJSONString(), item.id])
        }) {
            try db.rebuildDedupKeys(policy: .default)
        }
        let meta = try #require(db.fetchItem(id: item.id)?.previewMeta)
        #expect(meta.customTitle == "new")
        #expect(meta.imagePixelHash == ImagePixelHasher.pixelHash(from: png))
    }

    @Test("A scan with current fingerprints needs no write lock")
    func cachedScanDuringWriteLock() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let policy = DeduplicationPolicy(strategy: .disabled)
        for text in ["sample", " sample "] {
            _ = try db.upsertClip(NewClipPayload(contentHash: text, contentType: .text,
                title: text, plainText: text, representations: []), policy: policy)
        }
        try db.rebuildDedupKeys(policy: policy)
        let other = try DatabaseQueue(path: db.databaseURL.path)
        try other.write { connection in
            try connection.execute(sql: "UPDATE pinboards SET sort_order = sort_order")
            #expect(try db.scanDuplicates(policy: policy).totalDuplicateItemCount == 1)
        }
    }

    @Test("Moving a card keeps the source on failure and handles existing membership")
    func movePinboardItem() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let item = try db.upsertClip(NewClipPayload(
            contentHash: "card", contentType: .text, title: "card", plainText: "card",
            representations: [.init(uti: "public.utf8-plain-text", data: Data("card".utf8))]
        )).item
        #expect(throws: (any Error).self) {
            _ = try db.createPinboard(name: "Missing card", itemID: "missing")
        }
        #expect(try db.fetchPinboards().isEmpty)
        let source = try db.createPinboard(name: "A", itemID: item.id)
        let target = try db.createPinboard(name: "B")
        #expect(throws: (any Error).self) {
            try db.moveItem(item.id, fromPinboard: source.id, toPinboard: "missing")
        }
        #expect(try db.pinboardIDs(forItemID: item.id) == [source.id])
        try db.moveItem(item.id, fromPinboard: source.id, toPinboard: target.id)
        #expect(try db.pinboardIDs(forItemID: item.id) == [target.id])
        try db.addItem(item.id, toPinboard: source.id)
        try db.moveItem(item.id, fromPinboard: source.id, toPinboard: target.id)
        #expect(try db.pinboardIDs(forItemID: item.id) == [target.id])
    }

    @Test("Shelf queries search complete records but only return previews, including after OCR refresh")
    func shelfSearchProjection() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        // 模拟未保存字符数的旧记录，组合字符和 CRLF 的计数应与采集时一致。
        let text = String(repeating: "👩‍💻e\u{301}\r\n", count: 2_000) + "正文末尾"
        let item = try db.upsertClip(NewClipPayload(contentHash: "legacy", contentType: .code,
            title: "Log", plainText: text, sourceAppName: "Notes", previewMeta: PreviewMetadata(customTitle: "charCount"),
            representations: [])).item
        let board = try db.createPinboard(name: "Work", itemID: item.id)
        let result = try db.searchShelfClips(query: "正文末尾", contentType: .code, pinboardID: board.id,
                                             sourceApp: "Notes", limit: 1, fromEnd: true)
        let card = try #require(result.first)
        #expect(card.id == item.id)
        #expect(card.preview.plainText?.unicodeScalars.count == 2048)
        #expect(card.preview.previewMeta.charCount == text.count)
        #expect(!card.hasOCR)
        let ocr = String(repeating: "recognized ", count: 5_000) + "识别末尾"
        try db.updateOCRText(itemID: item.id, ocrText: ocr)
        let refreshed = try #require(try db.fetchShelfItem(id: item.id))
        #expect(refreshed.hasOCR)
        #expect(refreshed.preview.ocrText == nil)
        #expect(refreshed.preview.plainText == card.preview.plainText)
        #expect(try db.searchShelfClips(query: "识别末尾").map(\.id) == [item.id])
        #expect(try db.searchShelfClips(query: "末尾").map(\.id) == [item.id])
        let full = try #require(try db.searchClips(query: "识别末尾").first)
        #expect(full.plainText == text)
        #expect(full.ocrText == ocr)
        #expect(full.previewMeta.charCount == nil)
        try db.updatePlainText(itemID: item.id, newText: "edited")
        try db.updateCustomTitle(itemID: item.id, customTitle: "New title")
        try db.touchItem(id: item.id, at: 999)
        var edited = try #require(try db.fetchItem(id: item.id))
        edited.ocrText = nil
        #expect(try db.fetchShelfItem(id: item.id) == ShelfClip(preview: edited, hasOCR: true))
        try db.deleteItem(id: item.id)
        #expect(try db.fetchShelfItem(id: item.id) == nil)
    }

    @Test("Plain edits replace stale paste formats and preserve unmodified rich text")
    func editRichText() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let item = try db.upsertClip(NewClipPayload(
            contentHash: "rich", contentType: .rtf, title: "old", plainText: "old",
            representations: [
                .init(uti: "public.utf8-plain-text", data: Data("old".utf8)),
                .init(uti: "public.rtf", data: Data("{\\rtf1 old}".utf8)),
                .init(uti: "public.html", data: Data("<b>old</b>".utf8))
            ]
        )).item
        try db.updatePlainText(itemID: item.id, newText: "old")
        #expect(try db.fetchRepresentations(forItemID: item.id).count == 3)
        try db.updatePlainText(itemID: item.id, newText: "new")
        let updated = try #require(try db.fetchItem(id: item.id))
        #expect(updated.contentType == .text)
        let reps = try PasteExecutor.prepareRepresentations(item: updated, mode: .originalFormat, storage: db)
        #expect(reps.map(\.uti) == ["public.utf8-plain-text"])
        #expect(reps.first?.data == Data("new".utf8))
    }

    @Test("Cached scans match rebuilt image keys and do not mix different text policies")
    func cachedDuplicateKeys() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let strict = DeduplicationPolicy(strategy: .disabled, ignoreWhitespaceDifferences: false,
                                          deduplicateImagesByPixels: false)
        let image = NewClipPayload(contentHash: "same-image", contentType: .image, title: "Image",
            representations: [.init(uti: "public.png", data: makeSamplePNG())])
        _ = try db.upsertClip(image, policy: strict)
        try db.rebuildDedupKeys(policy: strict)
        _ = try db.upsertClip(image, policy: strict)
        #expect(try db.scanDuplicates(policy: strict).totalDuplicateItemCount == 1)
        _ = try db.upsertClip(NewClipPayload(contentHash: "a", contentType: .text, title: "a",
            plainText: "a", representations: []), policy: strict)
        var relaxed = strict
        relaxed.ignoreWhitespaceDifferences = true
        _ = try db.upsertClip(NewClipPayload(contentHash: "b", contentType: .text, title: "b",
            plainText: " a ", representations: []), policy: relaxed)
        #expect(try db.scanDuplicates(policy: strict).totalDuplicateItemCount == 1)
        #expect(try db.scanDuplicates(policy: relaxed).totalDuplicateItemCount == 2)
    }

    @Test("Concurrent duplicate scans each use the requested matching rules", arguments: [true, false])
    func concurrentDuplicateScans(separateConnections: Bool) async throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        for text in ["one", " one "] {
            _ = try db.upsertClip(NewClipPayload(contentHash: text, contentType: .text,
                title: text, plainText: text, representations: []), policy: .init(strategy: .disabled))
        }
        let other = separateConnections ? try DatabaseManager(baseDirectory: dir) : db
        try await withThrowingTaskGroup(of: Void.self) { group in
            for ignoreWhitespace in [false, true] {
                group.addTask {
                    let policy = DeduplicationPolicy(ignoreWhitespaceDifferences: ignoreWhitespace)
                    let storage = ignoreWhitespace ? db : other
                    for _ in 0..<50 {
                        let report = try storage.scanDuplicates(policy: policy)
                        #expect(report.totalDuplicateItemCount == (ignoreWhitespace ? 1 : 0))
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    @Test("Switching to strict whitespace matching never merges a stale relaxed key",
          arguments: DeduplicationScope.allCases)
    func strictCapture(scope: DeduplicationScope) throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let strict = DeduplicationPolicy(scope: scope, ignoreWhitespaceDifferences: false)
        for (index, space) in [" ", "\t", "\r\n", "\u{3000}"].enumerated() {
            let text = "sample-\(index)"
            let padded = space + text + space
            _ = try db.upsertClip(.init(contentHash: padded, contentType: .text, title: text,
                                        plainText: padded, representations: []))
            try db.rebuildDedupKeys(policy: .default)
            // 设置已生效，后台重算尚未开始。旧指纹碰巧等于这次严格匹配的目标。
            let incoming = NewClipPayload(contentHash: text, contentType: .text, title: text,
                                          plainText: text, representations: [])
            let result = try db.upsertClip(incoming, policy: strict)
            #expect(!result.wasDeduplicated)
            #expect(try db.upsertClip(incoming, policy: strict).wasDeduplicated)
        }
        #expect(try db.scanDuplicates(policy: strict).totalDuplicateItemCount == 0)
        #expect(try db.scanDuplicates(policy: .default).totalDuplicateItemCount == 4)
    }

    @Test("A stale match cannot hide an older exact copy inside the selected time range",
          arguments: DeduplicationScope.allCases, [86_399, 86_400, 86_401])
    func exactCapture(scope: DeduplicationScope, age: Int) throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        func payload(_ text: String, at time: Int) -> NewClipPayload {
            NewClipPayload(contentHash: text, contentType: .text, title: text,
                           plainText: text, representations: [], timestamp: Double(time))
        }
        let disabled = DeduplicationPolicy(strategy: .disabled)
        let first = try db.upsertClip(payload("a", at: 0), policy: disabled).item
        _ = try db.upsertClip(payload(" a ", at: 1), policy: disabled)
        try db.rebuildDedupKeys(policy: .default)
        let copied = try db.upsertClip(payload("a", at: age),
            policy: .init(scope: scope, ignoreWhitespaceDifferences: false))
        let match = scope == .allHistory || (scope == .recent24Hours && age <= 86_400)
        #expect(copied.wasDeduplicated == match)
        #expect((copied.item.id == first.id) == match)
    }

    @Test("Text edits preserve exact UTF-8 even for canonically equivalent Unicode")
    func exactEdits() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        for text in ["é", "안녕", "Ångström"] {
            let original = text.decomposedStringWithCanonicalMapping
            let item = try db.upsertClip(.init(contentHash: text, contentType: .html, title: text,
                plainText: original, representations: [.init(uti: "public.html", data: Data(original.utf8))])).item
            for edited in [text, original] {
                try db.updatePlainText(itemID: item.id, newText: edited)
                let current = try #require(try db.fetchItem(id: item.id))
                #expect(current.plainText.map { Data($0.utf8) } == Data(edited.utf8))
                let reps = try PasteExecutor.prepareRepresentations(item: current, mode: .originalFormat, storage: db)
                #expect(reps == [.init(uti: "public.utf8-plain-text", data: Data(edited.utf8))])
            }
        }
    }

    @Test("Manual titles edited after a scan survive cleanup", arguments: [true, false], ["changed", "é"])
    func staleTitleEdit(editPrimary: Bool, suffix: String) throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        for name in ["first", "second"] {
            let item = try db.upsertClip(.init(contentHash: "same", contentType: .text, title: "same",
                plainText: "same", representations: []), policy: .init(strategy: .disabled)).item
            try db.updateCustomTitle(itemID: item.id, customTitle: name + "e\u{301}")
        }
        let group = try #require(db.scanDuplicates(policy: .default).groups.first)
        let edited = editPrimary ? group.primaryItem : group.duplicateItems[0]
        let title = String(edited.title.dropLast()) + suffix
        try db.updateCustomTitle(itemID: edited.id, customTitle: title)
        #expect(try db.mergeDuplicateGroups([group]).removedItemCount == 0)
        #expect(try db.fetchItem(id: edited.id)?.previewMeta.customTitle?.utf8.elementsEqual(title.utf8) == true)
    }

    @Test("A stale duplicate scan cannot merge edited cards", arguments: [true, false])
    func staleDuplicateScan(editPrimary: Bool) throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let payload = NewClipPayload(contentHash: "same", contentType: .text, title: "same",
                                     plainText: "same", representations: [])
        for _ in 0..<2 {
            _ = try db.upsertClip(payload, policy: .init(strategy: .disabled))
        }
        let group = try #require(db.scanDuplicates(policy: .default).groups.first)
        let edited = editPrimary ? group.primaryItem : group.duplicateItems[0]
        try db.updatePlainText(itemID: edited.id, newText: "unique")
        let report = try db.mergeDuplicateGroups([group])
        #expect(report.removedItemCount == 0)
        #expect(try db.fetchItem(id: edited.id)?.plainText == "unique")
        #expect(try db.fetchHistory().count == 2)
    }

    @Test("Editing a URL replaces its fingerprint and rejects late previews")
    func editLink() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = "https://example.org/old"
        let new = "https://example.org/new"
        let payload = NewClipPayload(contentHash: "old", contentType: .link, title: "example.org",
            plainText: old, previewMeta: .init(linkURL: old, sourceAccentHex: "#ABCDEF"), representations: [])
        let item = try db.upsertClip(payload).item
        try db.updateCustomTitle(itemID: item.id, customTitle: "Manual")
        try db.updatePlainText(itemID: item.id, newText: new)
        try db.updateLinkMetadata(itemID: item.id, title: "Old page", previewMeta: item.previewMeta,
                                  thumbnail: Data([1]))
        let updated = try #require(try db.fetchItem(id: item.id))
        #expect(updated.previewMeta.linkURL == new)
        #expect(updated.previewMeta.linkThumbnailPath == nil)
        #expect(updated.title == "Manual")
        #expect(updated.contentHash == BlobStore.sha256Hex(for: Data("link\0\(new)".utf8)))
        #expect(try !db.upsertClip(payload).wasDeduplicated)
        try db.updatePlainText(itemID: item.id, newText: "#abc")
        let color = try #require(try db.fetchItem(id: item.id))
        #expect(color.contentType == .color)
        #expect(color.previewMeta.colorHex == "#AABBCC")
        #expect(color.previewMeta.sourceAccentHex == "#ABCDEF")
        #expect(color.previewMeta.linkURL == nil)
        try db.updatePlainText(itemID: item.id, newText: "ordinary text")
        try db.updateCustomTitle(itemID: item.id, customTitle: nil)
        #expect(try db.fetchItem(id: item.id)?.title == "ordinary text")
        #expect(try db.fetchItem(id: item.id)?.previewMeta.colorHex == nil)
    }

    @Test("Link previews preserve manual titles; clearing restores the indexed page title")
    func linkTitle() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = "https://example.org/"
        let item = try db.upsertClip(NewClipPayload(contentHash: "link", contentType: .link,
            title: "example.org", plainText: url, previewMeta: .init(linkURL: url), representations: [])).item
        try db.updateCustomTitle(itemID: item.id, customTitle: "MyBookmark")
        try db.updateLinkMetadata(itemID: item.id, title: "Page title", previewMeta: item.previewMeta)
        let updated = try #require(try db.fetchItem(id: item.id))
        #expect(updated.previewMeta.customTitle == "MyBookmark")
        #expect(updated.title == "MyBookmark")
        #expect(updated.previewMeta.linkTitle == "Page title")
        try db.updateCustomTitle(itemID: item.id, customTitle: "AnotherName")
        try db.updateCustomTitle(itemID: item.id, customTitle: "  ")
        #expect(try db.searchClips(query: "AnotherName").isEmpty)
        #expect(try db.searchClips(query: "Page title").first?.id == item.id)
    }

    @Test("Content, deduplication and blob hashes retain the stored lowercase SHA-256 format")
    func storedHashFormat() {
        // 固定旧版输出，覆盖前导零和 0x00，避免多个入口共用编码器后互相掩盖错误。
        let expected = "306f89347195cc05509ddca47462e259aac6fd01943d2557004ea6f26370cd58"
        #expect(BlobStore.sha256Hex(for: Data("text\0hello".utf8)) == expected)
        #expect(DeduplicationFingerprint.contentHash(type: .text, data: Data("hello".utf8)) == expected)
        #expect(DeduplicationFingerprint.computeKey(contentType: .text, plainText: " hello ",
            previewMeta: .init(), policy: .default) == expected)
    }

    @Test("Compressed blobs keep their original content address, reject corruption and read legacy data")
    func compressedBlobs() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = db.blobStore
        let bytes = Data(String(repeating: "<p>剪贴板</p>", count: 8000).utf8)
        let hash = try store.writeBlob(bytes)
        let url = store.blobURL(for: hash)
        let stored = try Data(contentsOf: url)
        #expect(hash == BlobStore.sha256Hex(for: bytes))
        try #require(stored.count * 10 <= bytes.count * 9)
        #expect(try store.readBlob(hash: hash) == bytes)

        // 旧版允许任意原始字节，恰好以压缩头开头的内容也要能原样读回。
        let legacyHash = BlobStore.sha256Hex(for: stored)
        let legacyURL = store.blobURL(for: legacyHash)
        try FileManager.default.createDirectory(at: legacyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try stored.write(to: legacyURL)
        #expect(try store.readBlob(hash: legacyHash) == stored)

        var oversized = stored
        oversized.replaceSubrange(8..<16, with: repeatElement(UInt8.max, count: 8))
        for invalid in [oversized, Data(stored.prefix(16)), Data(stored.dropLast(8))] {
            try invalid.write(to: url)
            #expect(throws: CocoaError.self) { _ = try store.readBlob(hash: hash) }
        }
    }

    @Test("Backup rejects missing and corrupted blobs before replacing or importing data", arguments: [true, false])
    func damagedBackup(missing: Bool) throws {
        let (db, dir) = try makeTempDB()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: dir) }
        let bytes = Data(repeating: 1, count: 70 * 1024)
        let hash = BlobStore.sha256Hex(for: bytes)
        let item = try db.upsertClip(NewClipPayload(contentHash: "rich", contentType: .rtf, title: "Rich",
            representations: [.init(uti: "public.rtf", data: bytes)])).item
        let zip = dir.appendingPathComponent("backup.zip")
        try db.exportBackup(to: zip)
        let original = try Data(contentsOf: zip)
        let staging = dir.appendingPathComponent("staging")
        let damaged = dir.appendingPathComponent("damaged.zip")
        func ditto(_ args: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            process.arguments = args
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }
        try ditto(["-x", "-k", zip.path, staging.path])
        let staged = try BlobStore(baseDirectory: staging)
        // 只在导出快照中展开压缩文件，旧版可直接按原始内容哈希验证 ZIP。
        #expect(try Data(contentsOf: staged.blobURL(for: hash)) == bytes)
        #expect(try Data(contentsOf: db.blobStore.blobURL(for: hash)).count < bytes.count)
        for file in [staged.blobURL(for: hash), db.blobStore.blobURL(for: hash)] {
            if missing {
                try fm.removeItem(at: file)
            } else {
                try Data(repeating: 2, count: bytes.count).write(to: file)
            }
        }
        try ditto(["-c", "-k", staging.path, damaged.path])
        let target = try DatabaseManager(baseDirectory: dir.appendingPathComponent("target"))
        let error = #expect(throws: (any Error).self) { _ = try target.importBackup(from: damaged) }
        #expect((error as NSError?)?.domain == "ClioBackup")
        #expect((error as NSError?)?.code == 3)
        #expect(try target.fetchItem(id: item.id) == nil)
        #expect(!fm.fileExists(atPath: target.blobStore.blobURL(for: hash).path))
        #expect(throws: (any Error).self) { try db.exportBackup(to: zip) }
        #expect(try Data(contentsOf: zip) == original)
    }

    @Test("Paste preparation rejects missing image payloads before touching the pasteboard")
    func missingPastePayload() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bytes = Data(repeating: 1, count: 70 * 1024)
        let item = try db.upsertClip(NewClipPayload(
            contentHash: "missing", contentType: .image, title: "Screenshot",
            representations: [ClipRepresentationInput(uti: "public.png", data: bytes)]
        )).item
        let loaded = try PasteExecutor.prepareRepresentations(item: item, mode: .originalFormat, storage: db)
        #expect(loaded.first?.data == bytes)
        try db.deleteItem(id: item.id)
        #expect(throws: CocoaError.self) {
            _ = try PasteExecutor.prepareRepresentations(item: item, mode: .originalFormat, storage: db)
        }
    }

    @Test("Concurrent GC preserves committed blobs and link thumbnails")
    func concurrentMediaCleanup() async throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bytes = Data(repeating: 2, count: 70 * 1024)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<12 {
                group.addTask {
                    let item = try db.upsertClip(NewClipPayload(
                        contentHash: "link-\(i)", contentType: .link, title: "Link",
                        plainText: "https://example.org/\(i)",
                        representations: [ClipRepresentationInput(uti: "public.html", data: bytes)]
                    )).item
                    try db.updateLinkMetadata(itemID: item.id, title: nil, previewMeta: item.previewMeta,
                                              thumbnail: bytes, favicon: bytes)
                }
                group.addTask { _ = try db.runGarbageCollection(policy: .default) }
            }
            try await group.waitForAll()
        }
        let items = try db.fetchHistory()
        #expect(items.count == 12)
        for item in items {
            let rep = try #require(db.fetchRepresentations(forItemID: item.id).first)
            #expect(try db.loadRepresentationData(rep) == bytes)
            let thumb = try #require(item.previewMeta.linkThumbnailPath)
            let icon = try #require(item.previewMeta.linkFaviconPath)
            #expect(try Data(contentsOf: db.thumbnailURL(for: thumb)) == bytes)
            #expect(try Data(contentsOf: db.thumbnailURL(for: icon)) == bytes)
            try db.deleteItem(id: item.id)
            #expect(!FileManager.default.fileExists(atPath: db.thumbnailURL(for: thumb).path))
            #expect(!FileManager.default.fileExists(atPath: db.thumbnailURL(for: icon).path))
        }
    }

    @Test("SHA-256 deduplication bumps existing item to top")
    func deduplicationAndBumpToTop() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        func copy(_ text: String, at time: TimeInterval, source: Bool = false) throws -> UpsertResult {
            let data = Data(text.utf8)
            return try db.upsertClip(.init(contentHash: DeduplicationFingerprint.contentHash(type: .text, data: data),
                contentType: .text, title: text, plainText: text,
                sourceBundleID: source ? "com.apple.TextEdit" : nil, sourceAppName: source ? "TextEdit" : nil,
                representations: [.init(uti: "public.utf8-plain-text", data: data)], timestamp: time))
        }
        let first = try copy("Hello Clio", at: 1000, source: true)
        #expect(!first.wasDeduplicated)
        let second = try copy("Second Clip", at: 2000)
        let again = try copy("Hello Clio", at: 3000)
        #expect(again.wasDeduplicated && again.item.id == first.item.id)
        #expect(again.item.sourceBundleID == first.item.sourceBundleID)
        #expect(again.item.sourceAppName == first.item.sourceAppName)
        #expect(try db.fetchHistory().map(\.id) == [first.item.id, second.item.id])
        #expect(again.item.lastCopiedAt == 3000 && again.item.duplicateCount == 1)
        let card = try #require(try db.searchShelfClips(query: "", contentType: .text, limit: 1).first)
        #expect(card.preview.lastCopiedAt == 3000)
        #expect(card.preview.duplicateCount == again.item.duplicateCount)
    }

    @Test("Large payload (>64KB) uses BlobStore and generates 480px thumbnail")
    func blobStoreAndThumbnail() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let largeData = Data(repeating: 0xAB, count: 100 * 1024) // 100 KB > 64 KB
        let pngData = makeSamplePNG(width: 960, height: 640)

        let payload = NewClipPayload(
            contentHash: "hash-large-img",
            contentType: .image,
            title: "Large Image",
            representations: [
                ClipRepresentationInput(uti: "public.png", data: largeData)
            ],
            imageDataForThumbnail: pngData,
            timestamp: 1000
        )

        let result = try db.upsertClip(payload)
        let reps = try db.fetchRepresentations(forItemID: result.item.id)
        #expect(reps.count == 1)
        #expect(reps[0].inlineData == nil)
        #expect(reps[0].blobHash != nil)

        let loaded = try db.loadRepresentationData(reps[0])
        #expect(loaded == largeData)

        let thumbPath = try #require(result.item.thumbnailPath)
        let thumbURL = db.thumbnailURL(for: thumbPath)
        #expect(FileManager.default.fileExists(atPath: thumbURL.path))
        #expect(result.item.previewMeta.imageWidth == 960)
        #expect(result.item.previewMeta.imageHeight == 640)
    }

    @Test("Short searches treat SQL wildcards and the escape character literally")
    func literalSearch() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let symbols = ["!", "%", "_", "a"]
        let texts = symbols.flatMap { a in symbols.map { a + $0 } } + ["50%", "a_b", "wow!", "other"]
        for text in texts {
            _ = try db.upsertClip(NewClipPayload(contentHash: text, contentType: .text,
                title: text, plainText: text, representations: []))
        }
        for query in symbols + ["_b"] + texts.prefix(16) {
            let expected = Set(texts.filter { $0.contains(query) })
            #expect(try Set(db.searchClips(query: query).map(\.title)) == expected)
            #expect(try Set(db.searchShelfClips(query: query).map(\.preview.title)) == expected)
        }
    }

    @Test("Pinyin backfill preserves existing Reclip history and remains searchable on reopen")
    func pinyinBackfill() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = try DatabaseQueue(path: dir.appendingPathComponent("reclip.sqlite").path)
        try SchemaMigrations.makeMigrator().migrate(queue, upTo: "v5_consistent_fallback_keys")
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO clip_items(id, content_hash, content_type, title, plain_text, created_at, last_copied_at)
                VALUES ('old', 'old', 'text', '剪贴板', '历史正文', 1, 1)
                """)
        }
        try queue.close()
        let storage = try DatabaseManager(baseDirectory: dir)
        #expect(try storage.searchClips(query: "jtb").map(\.id) == ["old"])
        #expect(try storage.searchShelfClips(query: "jtb").first?.preview.plainText == "历史正文")
        try storage.updateCustomTitle(itemID: "old", customTitle: "发票")
        let reopened = try DatabaseManager(baseDirectory: dir)
        #expect(try reopened.searchClips(query: "jtb").isEmpty)
        #expect(try reopened.searchClips(query: "fapiao").map(\.id) == ["old"])
        #expect(try reopened.fetchShelfItem(id: "old")?.preview.previewMeta.customTitle == "发票")
    }

    @Test("FTS5 trigram search and short-query fallback including OCR text")
    func fts5SearchAndOCR() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let r1 = try db.upsertClip(NewClipPayload(
            contentHash: "hash-cn",
            contentType: .text,
            title: "剪贴板管理工具",
            plainText: "Clio 是一款原生 macOS 剪贴板管理工具",
            sourceAppName: "Notes",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Clio".utf8))],
            timestamp: 1000
        ))

        let r2 = try db.upsertClip(NewClipPayload(
            contentHash: "hash-img-ocr",
            contentType: .image,
            title: "Screenshot",
            sourceAppName: "Preview",
            representations: [ClipRepresentationInput(uti: "public.png", data: Data([1, 2, 3]))],
            timestamp: 2000
        ))

        try db.updateOCRText(itemID: r2.item.id, ocrText: "发票金额 1280 元 报销凭证")

        // >= 3 chars FTS5 trigram match (Chinese substring)
        let cnHits = try db.searchClips(query: "剪贴板", contentType: nil, pinboardID: nil, limit: 10)
        #expect(cnHits.count == 1)
        #expect(cnHits[0].id == r1.item.id)

        for query in ["jiantieban", "Jian Tie Ban", "jtb", "jt"] {
            #expect(try db.searchClips(query: query, sourceApp: "Notes").map(\.id) == [r1.item.id])
            #expect(try db.searchClips(query: query, sourceApp: "Preview").isEmpty)
        }
        #expect(try db.searchClips(query: "bxpz", contentType: .image).map(\.id) == [r2.item.id])

        // OCR FTS5 match
        let ocrHits = try db.searchClips(query: "报销凭证", contentType: nil, pinboardID: nil, limit: 10)
        #expect(ocrHits.count == 1)
        #expect(ocrHits[0].id == r2.item.id)

        // < 3 chars fallback match
        let shortHits = try db.searchClips(query: "发票", contentType: nil, pinboardID: nil, limit: 10)
        #expect(shortHits.count == 1)
        #expect(shortHits[0].id == r2.item.id)
        try db.updateOCRText(itemID: r2.item.id, ocrText: "剪贴板 jtb")
        #expect(try db.searchClips(query: "bxpz").isEmpty)
        #expect(try db.searchShelfClips(query: "jtb").map(\.id) == [r2.item.id, r1.item.id])
        #expect(try db.searchClips(query: "jtb", limit: 1, offset: 1).map(\.id) == [r1.item.id])
        #expect(try db.searchClips(query: "jtb", limit: 1, fromEnd: true).map(\.id) == [r1.item.id])
    }

    @Test("Pinyin matches track text and OCR changes without duplicating or losing pages")
    func sparsePinyin() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ids = try (0..<8).map { i in
            try db.upsertClip(.init(contentHash: String(i), contentType: .text, title: "note",
                plainText: "note \(i)", representations: [], timestamp: 1)).item.id
        }
        // 同一时间的记录交替从空拼音变为正文、OCR 或两者命中。查询顺序以记录插入顺序为准。
        for phase in 0...3 {
            var expected: [String] = []
            for (index, id) in ids.enumerated() {
                let mask = (index + phase) % 4
                try db.updatePlainText(itemID: id, newText: mask & 1 == 0 ? "note" : "剪贴板 jtb")
                try db.updateOCRText(itemID: id, ocrText: mask & 2 == 0 ? "" : "剪贴板")
                if mask != 0 { expected.append(id) }
            }
            for query in ["jt", "J T B", "jtb", "jiantieban"] {
                #expect(try db.searchClips(query: query).map(\.id) == expected)
                for reverse in [true, false] {
                    let order = reverse ? Array(expected.reversed()) : expected
                    let pages = try stride(from: 0, to: ids.count, by: 2).flatMap {
                        try db.searchShelfClips(query: query, limit: 2, offset: $0, fromEnd: reverse).map(\.id)
                    }
                    #expect(pages == order)
                }
            }
        }
    }

    @Test("Migration, deletion and GC preserve every live thumbnail reference", arguments: 1...7)
    func sharedThumbnails(mask: Int) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = try DatabaseQueue(path: dir.appendingPathComponent("reclip.sqlite").path)
        try SchemaMigrations.makeMigrator().migrate(queue, upTo: "v5_consistent_fallback_keys")
        let name = "shared.jpg"
        let ids = (0..<3).filter { mask & (1 << $0) != 0 }
        // 主图、网页缩略图、网站图标可跨记录共用同一文件。旧版无效 JSON 不能中断升级。
        try queue.write { db in
            for i in ids {
                let meta = PreviewMetadata(linkThumbnailPath: i == 1 ? name : nil, linkFaviconPath: i == 2 ? name : nil)
                try db.execute(sql: """
                    INSERT INTO clip_items(id, content_hash, content_type, title, thumbnail_path, preview_meta_json,
                                           created_at, last_copied_at, duplicate_count)
                    VALUES (?, 'hash', 'text', 'old', ?, ?, 1, 1, ?)
                    """, arguments: [String(i), i == 0 ? name : nil, i == 0 ? "{" : meta.toJSONString(), i])
            }
        }
        try queue.close()
        let db = try DatabaseManager(baseDirectory: dir)
        _ = try db.saveThumbnailData(Data([1]), filename: name)
        let policy = RetentionPolicy(maxItemCount: nil, maxAgeDays: nil, maxStorageBytes: nil)
        for (index, id) in ids.enumerated() {
            let live = ids[index...]
            #expect(try db.deduplicationStats() == DeduplicationStats(
                totalDeduplicatedHits: live.reduce(0, +), itemsWithDuplicates: live.filter { $0 > 0 }.count))
            _ = try db.runGarbageCollection(policy: policy)
            #expect(try Data(contentsOf: db.thumbnailURL(for: name)) == Data([1]))
            try db.deleteItem(id: String(id))
            #expect(FileManager.default.fileExists(atPath: db.thumbnailURL(for: name).path) == (live.count > 1))
        }
        #expect(try db.deduplicationStats() == DeduplicationStats(totalDeduplicatedHits: 0, itemsWithDuplicates: 0))
    }

    @Test("History cleanup agrees with the newest fitting prefix and is idempotent", arguments: 0..<8)
    func retentionModel(mask: Int) throws {
        for budget in 1...6 {
            let (db, dir) = try makeTempDB()
            defer { try? FileManager.default.removeItem(at: dir) }
            let board = try db.createPinboard(name: "saved")
            var expected: [String] = []
            var remaining = budget
            // 时间相同，以插入顺序打破平局。单条超过预算的记录跳过，总量超限后不能用旧小条目填空。
            for (i, size) in [2, 4, 1].enumerated() {
                let id = try db.upsertClip(.init(contentHash: String(i), contentType: .text, title: String(i),
                    plainText: String(i), representations: [.init(uti: "public.utf8-plain-text",
                    data: Data(repeating: 65, count: size))], timestamp: 1)).item.id
                if mask & (1 << i) != 0 {
                    try db.addItem(id, toPinboard: board.id)
                } else {
                    if size > budget { continue }
                    remaining -= size
                    if remaining < 0 { continue }
                }
                expected.append(id)
            }
            let policy = RetentionPolicy(maxItemCount: nil, maxAgeDays: nil, maxStorageBytes: Int64(budget))
            let report = try db.runGarbageCollection(policy: policy)
            #expect(report.deletedItemCount == 3 - expected.count)
            #expect(try db.fetchHistory().map(\.id) == expected)
            #expect(try db.runGarbageCollection(policy: policy).deletedItemCount == 0)
        }
    }

    @Test("Backup replay and duplicate cleanup preserve board membership and original representations",
          arguments: [true, false])
    func backupMerge(keepRicher: Bool) throws {
        let (source, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let policy = DeduplicationPolicy(strategy: .disabled)
        let plain = ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("same".utf8))
        let rich = ClipRepresentationInput(uti: "public.html", data: Data(repeating: 65, count: 70_000))
        let old = try source.upsertClip(.init(contentHash: "html", contentType: .html, title: "same",
            plainText: "same", representations: [plain, rich], timestamp: 1), policy: policy).item
        let new = try source.upsertClip(.init(contentHash: "text", contentType: .text, title: "same",
            plainText: "same", representations: [plain], timestamp: 2), policy: policy).item
        var union = Set<String>()
        for mask in 0...3 {
            let board = try source.createPinboard(name: String(mask))
            if mask & 1 != 0 { try source.addItem(old.id, toPinboard: board.id) }
            if mask & 2 != 0 { try source.addItem(new.id, toPinboard: board.id) }
            if mask != 0 { union.insert(board.id) }
        }
        let zip = dir.appendingPathComponent("archive.zip")
        try source.exportBackup(to: zip)
        let db = try DatabaseManager(baseDirectory: dir.appendingPathComponent("target"))
        #expect(try db.importBackup(from: zip).importedItems == 2)
        try db.updateCustomTitle(itemID: new.id, customTitle: "local")
        #expect(try db.importBackup(from: zip) == BackupImportReport(importedItems: 0, importedPinboards: 0))
        let groups = try db.scanDuplicates(policy: policy).groups
        let report = try db.mergeDuplicateGroups(groups, keepRicherFormat: keepRicher)
        #expect(report.removedItemCount == 1 && report.preservedPinboardLinks == 1)
        #expect(try db.pinboardIDs(forItemID: new.id) == union)
        let merged = try #require(try db.fetchItem(id: new.id))
        #expect(merged.title == "local" && merged.duplicateCount == 1)
        let reps = try PasteExecutor.prepareRepresentations(item: merged, mode: .originalFormat, storage: db)
        #expect(reps == (keepRicher ? [plain, rich] : [plain]))
        #expect(try db.mergeDuplicateGroups(groups).removedItemCount == 0)
    }

    @Test("Allocated storage counts shared blobs once and separates mixed formats")
    func allocatedStorage() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let data = Data(repeating: 42, count: 80000)
        func insert(_ uti: String, _ id: String) throws {
            _ = try db.upsertClip(NewClipPayload(contentHash: id, contentType: .text, title: id, plainText: id,
                representations: [.init(uti: uti, data: data)]))
        }
        try insert("public.png", "first")
        let bytes = try db.storageStats().imageBytes
        #expect(bytes > 0)
        try insert("public.png", "second")
        #expect(try db.storageStats().imageBytes == bytes)
        try insert("public.html", "third")
        let stats = try db.storageStats()
        #expect(stats.otherBytes == bytes && stats.blobsBytes == bytes)
        #expect(stats.totalBytes == stats.databaseBytes + bytes)
    }

    @Test("Storage limit keeps the newest history up to the exact byte limit and protects Pinboards")
    func storageLimit() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        func insert(_ text: String, size: Int, time: TimeInterval) throws -> ClipItem {
            try db.upsertClip(NewClipPayload(
                contentHash: text, contentType: .text, title: text, plainText: text,
                representations: [.init(uti: "public.utf8-plain-text", data: Data(repeating: 1, count: size))],
                timestamp: time
            )).item
        }
        let large = ClioConstants.inlineDataThresholdBytes + 1
        let pinned = try insert("pinned", size: large + 2, time: 5)
        _ = try db.createPinboard(name: "Keep", itemID: pinned.id)
        _ = try insert("old", size: 1, time: 1)
        let middle = try insert("middle", size: large, time: 2)
        let recent = try insert("recent", size: 3, time: 3)
        _ = try insert("oversized", size: large + 4, time: 4)

        let policy = RetentionPolicy(maxItemCount: nil, maxAgeDays: nil, maxStorageBytes: Int64(large + 3))
        let report = try db.runGarbageCollection(policy: policy)
        #expect(report.deletedItemCount == 2)
        #expect(report.deletedBlobCount == 1)
        #expect(try db.fetchHistory().map(\.id) == [pinned.id, recent.id, middle.id])
        #expect(try db.runGarbageCollection(policy: policy).deletedItemCount == 0)
    }

    @Test("Retention GC protects Pinboard items and cleans orphan blobs")
    func retentionGCProtectsPinboards() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let now: TimeInterval = 1_000_000
        let oldTimestamp = now - 40 * 86_400 // 40 days ago

        let largePinned = Data(repeating: 0x11, count: 80 * 1024)
        let largeExpired = Data(repeating: 0x22, count: 80 * 1024)

        func oldClip(_ text: String, data: Data) throws -> ClipItem {
            try db.upsertClip(.init(contentHash: text, contentType: .text, title: text, plainText: text,
                representations: [.init(uti: "public.utf8-plain-text", data: data)], timestamp: oldTimestamp)).item
        }
        let pinnedItem = try oldClip("Important snippet", data: largePinned)
        let expiredItem = try oldClip("Delete me", data: largeExpired)

        let board = try db.createPinboard(name: "代码片段", colorHex: "#FF9500")
        try db.addItem(pinnedItem.id, toPinboard: board.id)

        let policy = RetentionPolicy(maxItemCount: 100, maxAgeDays: 30)
        let report = try db.runGarbageCollection(policy: policy, now: now)

        #expect(report.deletedItemCount == 1)
        #expect(report.deletedBlobCount == 1)

        #expect(try db.fetchHistory().map(\.id) == [pinnedItem.id])
        #expect(try db.fetchItem(id: expiredItem.id) == nil)

        // Pinned item's blob must still be readable
        let pinnedReps = try db.fetchRepresentations(forItemID: pinnedItem.id)
        let loadedPinned = try db.loadRepresentationData(pinnedReps[0])
        #expect(loadedPinned == largePinned)
    }
}
