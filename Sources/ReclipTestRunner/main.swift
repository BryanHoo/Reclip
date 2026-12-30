import AppKit
import ClipCapture
import ClipCore
import ClipEnrichment
import ClipStorage
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Minimal Zero-Macro Test Harness (CLT-safe)

struct AssertionError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

func assertTrue(_ condition: Bool, _ message: String = "Expected true", file: StaticString = #file, line: UInt = #line) throws {
    if !condition {
        throw AssertionError(message: "\(file):\(line) - \(message)")
    }
}

func assertEqual<T: Equatable>(_ lhs: T, _ rhs: T, _ message: String = "", file: StaticString = #file, line: UInt = #line) throws {
    if lhs != rhs {
        let extra = message.isEmpty ? "" : " (\(message))"
        throw AssertionError(message: "\(file):\(line) - Expected \(rhs), got \(lhs)\(extra)")
    }
}

func makeTempDB() throws -> (DatabaseManager, URL) {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("ClioRunner-\(UUID().uuidString)", isDirectory: true)
    let db = try DatabaseManager(baseDirectory: dir)
    return (db, dir)
}

func makeSamplePNG(width: Int = 800, height: Int = 600) -> Data {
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

func makeTextPNG(text: String) -> Data {
    let size = NSSize(width: 480, height: 140)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(size.width),
        pixelsHigh: Int(size.height),
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    NSColor.white.setFill()
    NSRect(origin: .zero, size: size).fill()
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.boldSystemFont(ofSize: 48),
        .foregroundColor: NSColor.black
    ]
    (text as NSString).draw(at: NSPoint(x: 32, y: 42), withAttributes: attrs)
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

// MARK: - Test Cases

let tests: [(name: String, body: () throws -> Void)] = [
    ("Updates: check once per boot and keep skips across manual checks", {
        let suite = "ReclipTestRunner.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw AssertionError(message: "无法创建临时设置域")
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        let reminders = UpdateReminders(defaults: defaults)
        try assertTrue(reminders.beginAutomaticCheck(bootID: "first"))
        try assertTrue(reminders.shouldOffer(version: "0.4.0", userInitiated: false))
        reminders.ignoredVersion = "0.4.0"

        let reopened = UpdateReminders(defaults: defaults)
        try assertTrue(!reopened.beginAutomaticCheck(bootID: "first"))
        try assertTrue(reopened.shouldOffer(version: "0.4.0", userInitiated: true))
        try assertTrue(reopened.beginAutomaticCheck(bootID: "second"))
        try assertTrue(!reopened.shouldOffer(version: "0.4.0", userInitiated: false))
        try assertTrue(reopened.shouldOffer(version: "0.4.1", userInitiated: false))
    }),
    ("SettingsStore: menu bar icon defaults to visible and persists changes", {
        let suiteName = "ReclipTestRunner.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw AssertionError(message: "无法创建临时设置域")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let key = "com.reclip.settings.v1"
        defaults.set(Data(#"{"pasteDelayMilliseconds":150}"#.utf8), forKey: key)

        let store = SettingsStore(defaults: defaults)
        try assertEqual(store.current.pasteDelayMilliseconds, 150, "保留已保存的粘贴延迟")
        try assertTrue(store.current.showMenuBarIcon, "缺少图标选项时默认显示")
        store.update { $0.showMenuBarIcon = false }

        let reloaded = SettingsStore(defaults: defaults)
        try assertEqual(reloaded.current.showMenuBarIcon, false, "重新加载后保持隐藏")
        reloaded.update { $0.showMenuBarIcon = true }
        try assertTrue(SettingsStore(defaults: defaults).current.showMenuBarIcon, "重新加载后保持显示")
    }),
    ("SettingsStore: paste flip animation defaults to enabled and persists changes", {
        let suiteName = "ReclipTestRunner.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw AssertionError(message: "无法创建临时设置域")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        try assertTrue(SettingsStore(defaults: defaults).current.showPasteFlipAnimation, "新安装默认开启翻转动画")
        defaults.set(Data(#"{"pasteDelayMilliseconds":150}"#.utf8), forKey: "com.reclip.settings.v1")
        let store = SettingsStore(defaults: defaults)
        try assertTrue(store.current.showPasteFlipAnimation, "缺少动画选项时默认开启翻转动画")
        try assertEqual(store.current.pasteDelayMilliseconds, 150, "保留已保存的粘贴延迟")
        store.update { $0.showPasteFlipAnimation = false }

        let reloaded = SettingsStore(defaults: defaults)
        try assertEqual(reloaded.current.showPasteFlipAnimation, false, "重新加载后保持关闭")
        reloaded.update { $0.showPasteFlipAnimation = true }
        try assertTrue(SettingsStore(defaults: defaults).current.showPasteFlipAnimation, "重新加载后保持开启")
    }),
    ("SettingsStore: OCR defaults on, link downloads require opt-in and persist independently", {
        let suiteName = "ReclipTestRunner.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw AssertionError(message: "无法创建临时设置域")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fresh = SettingsStore(defaults: defaults).current
        try assertTrue(fresh.enableOCR && !fresh.fetchLinkFavicons && !fresh.fetchLinkThumbnails)
        try assertTrue(fresh.wrapTextPreviews, "文本预览默认自动换行")
        defaults.set(Data(#"{"pasteDelayMilliseconds":150}"#.utf8), forKey: "com.reclip.settings.v1")
        let store = SettingsStore(defaults: defaults)
        try assertEqual(store.current, ClioSettings(pasteDelayMilliseconds: 150))
        store.update {
            $0.enableOCR = false
            $0.fetchLinkThumbnails = true
        }
        let reloaded = SettingsStore(defaults: defaults)
        try assertEqual(reloaded.current, ClioSettings(enableOCR: false, fetchLinkThumbnails: true, pasteDelayMilliseconds: 150))
        reloaded.update {
            $0.enableOCR = true
            $0.fetchLinkFavicons = true
            $0.fetchLinkThumbnails = false
        }
        try assertEqual(SettingsStore(defaults: defaults).current, ClioSettings(fetchLinkFavicons: true, pasteDelayMilliseconds: 150))
        reloaded.update {
            $0.captureFiles = false
            $0.captureImages = false
            $0.preserveRichText = false
            $0.defaultPasteAction = .copyOnly
            $0.selectFirstOnOpen = true
            $0.wrapTextPreviews = false
            $0.blockLocalLinkPreviews = false
        }
        try assertEqual(SettingsStore(defaults: defaults).current, reloaded.current)
    }),
    ("Default paste: plain text preserves non-text items", {
        var item = ClipItem(contentHash: "x", contentType: .rtf, title: "text", plainText: "text", byteSize: 4)
        try assertEqual(DefaultPasteAction.plainText.mode(for: item), .plainText)
        try assertEqual(DefaultPasteAction.copyOnly.mode(for: item), .originalFormat)
        item.contentType = .file
        try assertEqual(DefaultPasteAction.plainText.mode(for: item), .originalFormat)
        item.contentType = .image
        item.plainText = nil
        try assertEqual(DefaultPasteAction.plainText.mode(for: item), .originalFormat)
    }),
    ("Link previews: local targets are excluded by default", {
        let suite = "ReclipTestRunner.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SettingsStore(defaults: defaults)
        let policy = LinkPreviewPolicy(settingsStore: store)
        try assertTrue(!policy.allows(URL(string: "https://1.1.1.1/")!))
        store.update { $0.fetchLinkFavicons = true }
        for host in ["localhost", "printer.local", "127.0.0.1", "10.0.0.1", "100.64.0.1", "169.254.1.1",
                     "172.31.9.1", "192.168.0.1", "[::1]", "[fc00::1]", "[::ffff:10.0.0.1]"] {
            try assertTrue(!policy.allows(URL(string: "http://\(host)/")!), host)
        }
        try assertTrue(policy.allows(URL(string: "https://1.1.1.1/")!))
        store.update { $0.blockLocalLinkPreviews = false }
        try assertTrue(policy.allows(URL(string: "http://localhost/")!))
        try assertTrue(!policy.allows(URL(string: "file:///tmp/example")!))
    }),
    ("PrivacyGuard: concealed, transient, 1Password, internal & blacklist", {
        let g = PrivacyGuard(ignoredBundleIDs: ["com.1password.1password", "com.apple.Passwords"])
        try assertTrue(g.shouldIgnore(pasteboardTypes: ["public.utf8-plain-text", "org.nspasteboard.ConcealedType"], sourceBundleID: "com.apple.Safari"))
        try assertTrue(g.shouldIgnore(pasteboardTypes: ["org.nspasteboard.TransientType"], sourceBundleID: "com.apple.Safari"))
        try assertTrue(g.shouldIgnore(pasteboardTypes: ["org.nspasteboard.AutoGeneratedType"], sourceBundleID: "com.apple.Safari"))
        try assertTrue(g.shouldIgnore(pasteboardTypes: ["com.agilebits.onepassword"], sourceBundleID: "com.apple.Safari"))
        try assertTrue(g.shouldIgnore(pasteboardTypes: ["public.utf8-plain-text", ClioConstants.internalSourceUTI], sourceBundleID: "com.apple.Notes"))
        try assertTrue(g.shouldIgnore(pasteboardTypes: ["public.utf8-plain-text"], sourceBundleID: "com.1password.1password"))
        try assertTrue(!g.shouldIgnore(pasteboardTypes: ["public.utf8-plain-text"], sourceBundleID: "com.apple.Notes"))

        let t0 = Date(timeIntervalSince1970: 10_000)
        g.pause(for: .fifteenMinutes, now: t0)
        try assertTrue(g.shouldIgnore(pasteboardTypes: ["public.utf8-plain-text"], sourceBundleID: "com.apple.Notes", now: t0.addingTimeInterval(60)))
        try assertTrue(!g.shouldIgnore(pasteboardTypes: ["public.utf8-plain-text"], sourceBundleID: "com.apple.Notes", now: t0.addingTimeInterval(16 * 60)))
        g.pause(for: .untilResumed, now: t0)
        try assertTrue(g.shouldIgnore(pasteboardTypes: ["public.utf8-plain-text"], sourceBundleID: "com.apple.Notes", now: t0.addingTimeInterval(999_999)))
        g.resume()
        try assertTrue(!g.shouldIgnore(pasteboardTypes: ["public.utf8-plain-text"], sourceBundleID: "com.apple.Notes", now: t0))
    }),

    ("ContentClassifier: color, link, code, file, image, rtf, text", {
        let c1 = ContentClassifier.classify(plainText: "#FF5733")
        try assertEqual(c1.contentType, .color)
        try assertEqual(c1.previewMeta.colorHex, "#FF5733")
        try assertEqual(c1.previewMeta.colorRGB, "rgb(255, 87, 51)")

        let c2 = ContentClassifier.classify(plainText: "rgb(10, 20, 30)")
        try assertEqual(c2.contentType, .color)
        try assertEqual(c2.previewMeta.colorHex, "#0A141E")

        let c3 = ContentClassifier.classify(plainText: "hsl(120, 100%, 50%)")
        try assertEqual(c3.contentType, .color)
        try assertEqual(c3.previewMeta.colorHex, "#00FF00")

        let link = ContentClassifier.classify(plainText: "https://developer.apple.com/documentation/appkit")
        try assertEqual(link.contentType, .link)
        try assertEqual(link.previewMeta.linkDomain, "developer.apple.com")

        let code = ContentClassifier.classify(plainText: "import Foundation\nfunc greet(name: String) -> String {\n    return name\n}")
        try assertEqual(code.contentType, .code)

        let file = ContentClassifier.classify(plainText: nil, fileURLs: [URL(fileURLWithPath: "/tmp/a.pdf"), URL(fileURLWithPath: "/tmp/b.md")])
        try assertEqual(file.contentType, .file)
        try assertEqual(file.previewMeta.fileCount, 2)

        let img = ContentClassifier.classify(plainText: nil, hasImage: true, imageFormat: "PNG")
        try assertEqual(img.contentType, .image)

        let plain = ContentClassifier.classify(plainText: "今天下午三点开产品评审会")
        try assertEqual(plain.contentType, .text)
        try assertEqual(plain.previewMeta.charCount, 12)
    }),

    ("ClipStorage: SHA-256 deduplication & bump-to-top", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let r1 = try db.upsertClip(NewClipPayload(
            contentHash: "hash-aaa",
            contentType: .text,
            title: "Hello Clio",
            plainText: "Hello Clio",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Hello Clio".utf8))],
            timestamp: 1000
        ))
        try assertEqual(r1.wasDeduplicated, false)

        _ = try db.upsertClip(NewClipPayload(
            contentHash: "hash-bbb",
            contentType: .text,
            title: "Second",
            plainText: "Second",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Second".utf8))],
            timestamp: 2000
        ))

        let r1Again = try db.upsertClip(NewClipPayload(
            contentHash: "hash-aaa",
            contentType: .text,
            title: "Hello Clio",
            plainText: "Hello Clio",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Hello Clio".utf8))],
            timestamp: 3000
        ))
        try assertEqual(r1Again.wasDeduplicated, true)
        try assertEqual(r1Again.item.id, r1.item.id)

        let history = try db.fetchHistory(limit: 10, offset: 0, contentType: nil)
        try assertEqual(history.count, 2)
        try assertEqual(history[0].id, r1.item.id)
        try assertEqual(history[0].lastCopiedAt, 3000)
    }),

    ("ClipStorage: BlobStore (>64KB) & 480px thumbnail generation", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let largeData = Data(repeating: 0xAB, count: 100 * 1024)
        let pngData = makeSamplePNG(width: 960, height: 640)

        let res = try db.upsertClip(NewClipPayload(
            contentHash: "hash-img-blob",
            contentType: .image,
            title: "Large Image",
            representations: [ClipRepresentationInput(uti: "public.png", data: largeData)],
            imageDataForThumbnail: pngData,
            timestamp: 1000
        ))

        let reps = try db.fetchRepresentations(forItemID: res.item.id)
        try assertEqual(reps.count, 1)
        try assertTrue(reps[0].inlineData == nil, "Expected external blob, not inline")
        try assertTrue(reps[0].blobHash != nil, "Expected blobHash")

        let loaded = try db.loadRepresentationData(reps[0])
        try assertEqual(loaded, largeData)
        try assertTrue(res.item.thumbnailPath != nil, "Expected thumbnailPath")
        try assertTrue(FileManager.default.fileExists(atPath: db.thumbnailURL(for: res.item.thumbnailPath!).path))
        try assertEqual(res.item.previewMeta.imageWidth, 960)
        try assertEqual(res.item.previewMeta.imageHeight, 640)
    }),

    ("ClipStorage: Pinboard CRUD + Pinboard-protected GC + orphan blob cleanup", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let now: TimeInterval = 1_000_000
        let old = now - 40 * 86_400
        let largePinned = Data(repeating: 0x11, count: 80 * 1024)
        let largeExpired = Data(repeating: 0x22, count: 80 * 1024)

        let pinned = try db.upsertClip(NewClipPayload(
            contentHash: "hash-pinned",
            contentType: .text,
            title: "Pinned Old",
            plainText: "Keep me forever",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: largePinned)],
            timestamp: old
        )).item

        _ = try db.upsertClip(NewClipPayload(
            contentHash: "hash-expired",
            contentType: .text,
            title: "Expired Old",
            plainText: "Delete me",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: largeExpired)],
            timestamp: old
        )).item

        var board = try db.createPinboard(name: "代码片段", colorHex: "#FF9500")
        try db.updatePinboard(id: board.id, name: "常用代码", colorHex: "#34C759")
        let boards = try db.fetchPinboards()
        try assertEqual(boards.count, 1)
        try assertEqual(boards[0].name, "常用代码")
        board = boards[0]

        try db.addItem(pinned.id, toPinboard: board.id)
        let boardIDs = try db.pinboardIDs(forItemID: pinned.id)
        try assertTrue(boardIDs.contains(board.id))
        let second = try db.createPinboard(name: "Pinned")
        try db.addItem(pinned.id, toPinboard: second.id)
        try assertEqual(try db.pinboardIDs(forItemIDs: []), [:])
        try assertEqual(try db.pinboardIDs(forItemIDs: [pinned.id, "missing"]), [pinned.id: [board.id, second.id]])
        try db.deletePinboard(id: second.id)

        let report = try db.runGarbageCollection(policy: RetentionPolicy(maxItemCount: 100, maxAgeDays: 30), now: now)
        try assertEqual(report.deletedItemCount, 1)
        try assertEqual(report.deletedBlobCount, 1)

        let remaining = try db.fetchHistory(limit: 10, offset: 0, contentType: nil)
        try assertEqual(remaining.count, 1)
        try assertEqual(remaining[0].id, pinned.id)

        let reps = try db.fetchRepresentations(forItemID: pinned.id)
        try assertEqual(try db.loadRepresentationData(reps[0]), largePinned)

        try db.deletePinboard(id: board.id)
        try assertEqual(try db.fetchPinboards().count, 0)
    }),

    ("ClipStorage: single deletion only reclaims unshared files of that clip", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bytes = Data(repeating: 42, count: 80 * 1024)
        let unrelated = try db.blobStore.writeBlob(Data([1, 2]))
        let payload = NewClipPayload(
            contentHash: "shared", contentType: .text, title: "shared",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: bytes)]
        )
        let disabled = DeduplicationPolicy(strategy: .disabled)
        let first = try db.upsertClip(payload, policy: disabled).item
        let second = try db.upsertClip(payload, policy: disabled).item
        let rep = try db.fetchRepresentations(forItemID: second.id)[0]
        try db.deleteItem(id: first.id)
        try assertEqual(try db.loadRepresentationData(rep), bytes)
        try db.deleteItem(id: second.id)
        try assertTrue(try db.loadRepresentationData(rep) == nil)
        try assertEqual(try db.blobStore.readBlob(hash: unrelated), Data([1, 2]))
    }),

    ("ClipStorage: FTS5 Chinese/English/OCR search + scoped filter + edit sync", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let r1 = try db.upsertClip(NewClipPayload(
            contentHash: "hash-fts-1",
            contentType: .text,
            title: "剪贴板管理工具",
            plainText: "Clio 是一款原生 macOS 剪贴板管理工具",
            sourceAppName: "Notes",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Clio".utf8))],
            timestamp: 1000
        ))
        let r2 = try db.upsertClip(NewClipPayload(
            contentHash: "hash-fts-2",
            contentType: .image,
            title: "Screenshot",
            sourceAppName: "Preview",
            representations: [ClipRepresentationInput(uti: "public.png", data: Data([1, 2, 3]))],
            timestamp: 2000
        ))
        try db.updateOCRText(itemID: r2.item.id, ocrText: "发票金额 1280 元 报销凭证")

        let board = try db.createPinboard(name: "财务", colorHex: "#007AFF")
        try db.addItem(r2.item.id, toPinboard: board.id)

        try assertEqual(try db.searchClips(query: "剪贴板", contentType: nil, pinboardID: nil, limit: 10).count, 1)
        try assertEqual(try db.searchClips(query: "报销凭证", contentType: nil, pinboardID: nil, limit: 10).count, 1)
        try assertEqual(try db.searchClips(query: "发票", contentType: nil, pinboardID: nil, limit: 10).count, 1)
        try assertEqual(try db.searchClips(query: "报销凭证", contentType: .image, pinboardID: board.id, limit: 10).count, 1)
        try assertEqual(try db.searchClips(query: "剪贴板", contentType: nil, pinboardID: board.id, limit: 10).count, 0)

        try db.touchItem(id: r1.item.id)
        try assertEqual(try db.searchClips(query: "Notes").map(\.id), [r1.item.id])
        _ = try db.upsertClip(NewClipPayload(
            contentHash: r1.item.contentHash, contentType: .text, title: r1.item.title,
            plainText: r1.item.plainText, sourceAppName: "TextEdit", representations: []
        ))
        try assertTrue(try db.searchClips(query: "Notes").isEmpty)
        try assertEqual(try db.searchClips(query: "TextEdit").map(\.id), [r1.item.id])

        // Edit plain text and verify FTS5 trigger sync
        try db.updatePlainText(itemID: r1.item.id, newText: "全新编辑后的量子计算笔记")
        try assertEqual(try db.searchClips(query: "量子计算", contentType: nil, pinboardID: nil, limit: 10).count, 1)
        try assertEqual(try db.searchClips(query: "剪贴板", contentType: nil, pinboardID: nil, limit: 10).count, 0)
    }),

    ("LinkMetadataWorker: HTML/OG/Favicon parser", {
        let html = """
        <html><head>
        <title>Fallback Title</title>
        <meta property="og:title" content="Clio &amp; macOS Clipboard">
        <meta property="og:image" content="/assets/og-card.png">
        <link rel="icon" href="/img/favicon.png">
        </head></html>
        """
        let base = URL(string: "https://clio.example.com/docs/intro")!
        let parsed = LinkMetadataWorker.parseHTMLMetadata(html: html, baseURL: base)
        try assertEqual(parsed.title, "Clio & macOS Clipboard")
        try assertEqual(parsed.ogImageURL?.absoluteString, "https://clio.example.com/assets/og-card.png")
        try assertEqual(parsed.faviconURL?.absoluteString, "https://clio.example.com/img/favicon.png")
    }),

    ("ClipStorage: StorageStats & Backup Export/Import (.zip) round-trip", {
        let (db1, dir1) = try makeTempDB()
        let (db2, dir2) = try makeTempDB()
        let zipURL = FileManager.default.temporaryDirectory.appendingPathComponent("ClioBackupTest-\(UUID().uuidString).zip")
        defer {
            try? FileManager.default.removeItem(at: dir1)
            try? FileManager.default.removeItem(at: dir2)
            try? FileManager.default.removeItem(at: zipURL)
        }

        let bigBlob = Data(repeating: 0x5A, count: 72 * 1024)
        let item = try db1.upsertClip(NewClipPayload(
            contentHash: "hash-backup-1",
            contentType: .text,
            title: "Backup Item",
            plainText: " Backup Roundtrip Payload ",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: bigBlob)],
            timestamp: 5000
        )).item
        let board = try db1.createPinboard(name: "归档", colorHex: "#AF52DE")
        try db1.addItem(item.id, toPinboard: board.id)

        let stats = try db1.storageStats()
        try assertEqual(stats.itemCount, 1)
        try assertEqual(stats.pinboardCount, 1)
        try assertEqual(item.byteSize, Int64(bigBlob.count))
        try assertTrue(stats.textBytes > 0 && stats.textBytes < item.byteSize, "Expected compressed text on disk")

        try Data("old backup".utf8).write(to: zipURL)
        try db1.exportBackup(to: zipURL)
        try assertTrue(FileManager.default.fileExists(atPath: zipURL.path))

        let strict = DeduplicationPolicy(ignoreWhitespaceDifferences: false)
        try db2.rebuildDedupKeys(policy: strict)
        let importReport = try db2.importBackup(from: zipURL)
        try assertEqual(importReport.importedItems, 1)
        try assertEqual(importReport.importedPinboards, 1)

        let restoredBoards = try db2.fetchPinboards()
        try assertEqual(restoredBoards.count, 1)
        let restoredItems = try db2.fetchItems(inPinboard: restoredBoards[0].id, contentType: nil, limit: 10, offset: 0)
        try assertEqual(restoredItems.count, 1)
        try assertEqual(try db2.fetchShelfItem(id: item.id)?.preview.plainText, item.plainText)
        let restoredReps = try db2.fetchRepresentations(forItemID: restoredItems[0].id)
        try assertEqual(try db2.loadRepresentationData(restoredReps[0]), bigBlob)
        let restoredStats = try db2.storageStats()
        try assertTrue(restoredStats.textBytes > 0 && restoredStats.textBytes < item.byteSize,
                       "Restored text should use the same compression as new captures")

        // 模拟旧版保留的未压缩文件。再次导入同一备份只能校验已有文件，不能改写。
        let localBlob = db2.blobStore.blobURL(for: BlobStore.sha256Hex(for: bigBlob))
        try bigBlob.write(to: localBlob)
        let repeated = try db2.importBackup(from: zipURL)
        try assertTrue(try Data(contentsOf: localBlob) == bigBlob, "Import changed an existing local blob")
        try assertEqual(repeated.importedItems, 0)
        try assertEqual(repeated.importedPinboards, 0)
        try assertEqual(try db2.fetchRepresentations(forItemID: item.id), restoredReps)
        try assertEqual(try db2.pinboardIDs(forItemID: item.id), [board.id])
        let trimmed = try db2.upsertClip(NewClipPayload(
            contentHash: "trimmed", contentType: .text, title: "Trimmed",
            plainText: "Backup Roundtrip Payload", representations: []
        ), policy: strict)
        try assertTrue(!trimmed.wasDeduplicated)
    }),

    ("Backup: restore distinct IDs with identical content and preserve local edits", {
        let (source, dir) = try makeTempDB()
        let (target, targetDir) = try makeTempDB()
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: targetDir)
        }
        let zip = dir.appendingPathComponent("backup.zip")
        let bytes = Data(repeating: 65, count: 72 * 1024)
        let payload = NewClipPayload(contentHash: "same", contentType: .text, title: "Same",
            plainText: "Same", representations: [.init(uti: "public.utf8-plain-text", data: bytes)])
        let disabled = DeduplicationPolicy(strategy: .disabled)
        let first = try source.upsertClip(payload, policy: disabled).item
        let second = try source.upsertClip(payload, policy: disabled).item
        let board = try source.createPinboard(name: "收藏", colorHex: "#AF52DE")
        try source.addItem(second.id, toPinboard: board.id)
        try source.exportBackup(to: zip)

        try assertEqual(try target.importBackup(from: zip).importedItems, 2)
        try assertEqual(try target.pinboardIDs(forItemID: first.id), [])
        try assertEqual(try target.pinboardIDs(forItemID: second.id), [board.id])
        for id in [first.id, second.id] {
            let reps = try target.fetchRepresentations(forItemID: id)
            try assertEqual(reps.count, 1)
            try assertEqual(try target.loadRepresentationData(reps[0]), bytes)
        }
        try target.updatePlainText(itemID: second.id, newText: "Local edit")
        try assertEqual(try target.importBackup(from: zip).importedItems, 0)
        try assertEqual(try target.fetchItem(id: second.id)?.plainText, "Local edit")
        try assertEqual(try target.fetchRepresentations(forItemID: second.id).count, 1)
        try assertEqual(try target.pinboardIDs(forItemID: first.id), [])
    }),

    ("Backup: failed replacement leaves the existing destination intact", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let destination = dir.appendingPathComponent("existing.zip", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let original = destination.appendingPathComponent("original.zip")
        try db.exportBackup(to: original)
        let bytes = try Data(contentsOf: original)
        do {
            try db.exportBackup(to: destination)
        } catch {
            try assertEqual(try Data(contentsOf: original), bytes)
            return
        }
        throw AssertionError(message: "备份不应覆盖目录")
    }),

    ("Deduplication: policy changes, relaunch and text edits", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let strict = DeduplicationPolicy(ignoreWhitespaceDifferences: false)
        let original = try db.upsertClip(NewClipPayload(
            contentHash: "original", contentType: .text, title: "alpha",
            plainText: " alpha ", representations: []
        )).item
        try db.rebuildDedupKeys(policy: .default)
        try db.rebuildDedupKeys(policy: strict)
        let reopened = try DatabaseManager(baseDirectory: dir)
        try reopened.rebuildDedupKeys(policy: strict)
        let alpha = try reopened.upsertClip(NewClipPayload(
            contentHash: "alpha", contentType: .text, title: "alpha",
            plainText: "alpha", representations: []
        ), policy: strict)
        try assertTrue(!alpha.wasDeduplicated)
        try reopened.updatePlainText(itemID: original.id, newText: " beta ")
        let beta = NewClipPayload(contentHash: "beta", contentType: .text, title: "beta",
                                  plainText: "beta", representations: [])
        let distinct = try reopened.upsertClip(beta, policy: strict)
        try assertTrue(!distinct.wasDeduplicated)
        try reopened.deleteItem(id: distinct.item.id)
        try reopened.rebuildDedupKeys(policy: .default)
        try assertEqual(try reopened.upsertClip(beta).item.id, original.id)
    }),

    ("VisionOCRWorker: local Apple Vision offline text recognition", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let png = makeTextPNG(text: "CLIO 2026")
        let item = try db.upsertClip(NewClipPayload(
            contentHash: "ocr", contentType: .image, title: "OCR",
            representations: [
                ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("text".utf8)),
                ClipRepresentationInput(uti: "public.png", data: png)
            ], imageDataForThumbnail: png
        )).item
        let suiteName = "ReclipTestRunner.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw AssertionError(message: "无法创建临时设置域")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SettingsStore(defaults: defaults)
        let worker = VisionOCRWorker(storage: db, settingsStore: store)
        let skipped = try db.upsertClip(NewClipPayload(
            contentHash: "ocr-off", contentType: .image, title: "OCR off",
            representations: [ClipRepresentationInput(uti: "public.png", data: makeTextPNG(text: "SKIP"))]
        )).item
        store.update { $0.enableOCR = false }
        worker.enqueueOCR(forItemID: skipped.id)
        store.update { $0.enableOCR = true }
        let completed = DispatchSemaphore(value: 0)
        worker.onOCRCompleted = { id, _ in
            if id == item.id { completed.signal() }
        }
        worker.enqueueOCR(forItemID: item.id)
        try assertTrue(completed.wait(timeout: .now() + 90) == .success, "OCR timed out")
        // 串行队列已处理完下一张图，关闭期间复制的图片不应被补识别。
        try assertTrue(try db.fetchItem(id: skipped.id)?.ocrText == nil)
        let recognized = try db.fetchItem(id: item.id)?.ocrText ?? ""
        try assertTrue(recognized.uppercased().contains("CLIO"), "Expected Vision OCR to recognize 'CLIO', got: '\(recognized)'")
    }),

    ("ShelfKeyRouter: Space, Enter, Cmd+F, Esc, Cmd+A/E/Home/End, IME & shortcuts", {
        let browsing = ShelfKeyContext()
        // Space -> Quick Look
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_Space, modifiers: [], characters: " ", context: browsing), .toggleQuickLook)
        // Enter / Shift+Enter -> paste original / plain text
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_Return, modifiers: [], characters: "\r", context: browsing), .pasteSelected(mode: .originalFormat, simulatePaste: true))
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_Return, modifiers: [.shift], characters: "\r", context: browsing), .pasteSelected(mode: .plainText, simulatePaste: true))
        // Jump to start / end (Ctrl+A, Cmd+A, Cmd+Left, Home, Ctrl+E, Cmd+E, Cmd+Right, End)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_A, modifiers: [.control], characters: "a", context: browsing), .jumpToStart)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_A, modifiers: [.command], characters: "a", context: browsing), .jumpToStart)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_LeftArrow, modifiers: [.command], characters: nil, context: browsing), .jumpToStart)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_Home, modifiers: [], characters: nil, context: browsing), .jumpToStart)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_E, modifiers: [.control], characters: "e", context: browsing), .jumpToEnd)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_E, modifiers: [.command], characters: "e", context: browsing), .jumpToEnd)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_RightArrow, modifiers: [.command], characters: nil, context: browsing), .jumpToEnd)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_End, modifiers: [], characters: nil, context: browsing), .jumpToEnd)
        // Cmd+F -> expand & focus search
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_F, modifiers: [.command], characters: "f", context: browsing), .expandAndFocusSearch(initialText: nil))
        // Cmd+1..9 & Shift+Cmd+1..9 & Cmd+[/] & Cmd+C
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_1, modifiers: [.command], characters: "1", context: browsing), .pasteAtIndex(index: 0, mode: .originalFormat))
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_3, modifiers: [.command, .shift], characters: "3", context: browsing), .pasteAtIndex(index: 2, mode: .plainText))
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_LeftBracket, modifiers: [.command], characters: "[", context: browsing), .switchPinboard(delta: -1))
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_RightBracket, modifiers: [.command], characters: "]", context: browsing), .switchPinboard(delta: 1))
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_C, modifiers: [.command], characters: "c", context: browsing), .pasteSelected(mode: .originalFormat, simulatePaste: false))

        // Search focused (not IME composing): Ctrl+A/E and Cmd+A/E pass through for text editing, Enter still pastes!
        let searching = ShelfKeyContext(isSearchExpanded: true, isSearchFocused: true, hasSearchQuery: true, hasMarkedText: false)
        for context in [browsing, searching] {
            try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_Comma, modifiers: .command, characters: ",", context: context), .openSettings)
            try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_Comma, modifiers: [.command, .shift], characters: "<", context: context), .passToResponder)
        }
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_Comma, modifiers: [], characters: ",", context: searching), .passToResponder)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_A, modifiers: [.command], characters: "a", context: searching), .passToResponder)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_A, modifiers: [.control], characters: "a", context: searching), .passToResponder)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_E, modifiers: [.control], characters: "e", context: searching), .passToResponder)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_LeftArrow, modifiers: [.command], characters: nil, context: searching), .jumpToStart)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_RightArrow, modifiers: [.command], characters: nil, context: searching), .jumpToEnd)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_Return, modifiers: [], characters: "\r", context: searching), .pasteSelected(mode: .originalFormat, simulatePaste: true))
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_Space, modifiers: [], characters: " ", context: searching), .passToResponder)

        // IME composing: Enter passes to IME!
        let imeComposing = ShelfKeyContext(isSearchExpanded: true, isSearchFocused: true, hasSearchQuery: false, hasMarkedText: true)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_Return, modifiers: [], characters: "\r", context: imeComposing), .passToResponder)

        // Esc 3-stage priority: Quick Look -> Search -> Hide Panel
        let qlOpen = ShelfKeyContext(isQuickLookVisible: true, isSearchExpanded: true, hasSearchQuery: true)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_Escape, modifiers: [], characters: nil, context: qlOpen), .closeQuickLook)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_Escape, modifiers: [], characters: nil, context: searching), .collapseAndClearSearch)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_Escape, modifiers: [], characters: nil, context: browsing), .hidePanel)
    }),

    ("Deduplication: strategies (bump/keepPosition/ignore/disabled) & scopes (all/24h/consecutive)", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. mergeKeepPosition
        let keepPosPolicy = DeduplicationPolicy(strategy: .mergeKeepPosition, scope: .allHistory)
        let a = try db.upsertClip(NewClipPayload(
            contentHash: "h-a",
            contentType: .text,
            title: "Alpha",
            plainText: "Alpha",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Alpha".utf8))],
            timestamp: 1000
        ), policy: keepPosPolicy)
        let b = try db.upsertClip(NewClipPayload(
            contentHash: "h-b",
            contentType: .text,
            title: "Beta",
            plainText: "Beta",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Beta".utf8))],
            timestamp: 2000
        ), policy: keepPosPolicy)
        let aDup = try db.upsertClip(NewClipPayload(
            contentHash: "h-a",
            contentType: .text,
            title: "Alpha",
            plainText: "Alpha",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Alpha".utf8))],
            timestamp: 3000
        ), policy: keepPosPolicy)
        try assertEqual(aDup.wasDeduplicated, true)
        try assertEqual(aDup.item.id, a.item.id)
        try assertEqual(aDup.item.lastCopiedAt, 1000, "mergeKeepPosition should preserve original timestamp")
        try assertEqual(aDup.item.duplicateCount, 1)

        let h1 = try db.fetchHistory(limit: 10, offset: 0, contentType: nil)
        try assertEqual(h1[0].id, b.item.id, "Beta should remain at top")

        // 2. consecutiveOnly: Alpha is NOT latest (Beta is latest), so Alpha creates a new entry
        let consecutivePolicy = DeduplicationPolicy(strategy: .mergeAndBumpToTop, scope: .consecutiveOnly)
        let aNonConsecutive = try db.upsertClip(NewClipPayload(
            contentHash: "h-a",
            contentType: .text,
            title: "Alpha",
            plainText: "Alpha",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Alpha".utf8))],
            timestamp: 4000
        ), policy: consecutivePolicy)
        try assertEqual(aNonConsecutive.wasDeduplicated, false)

        // Immediately repeating Alpha now IS consecutive -> deduplicated
        let aConsecutive = try db.upsertClip(NewClipPayload(
            contentHash: "h-a",
            contentType: .text,
            title: "Alpha",
            plainText: "Alpha",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Alpha".utf8))],
            timestamp: 4500
        ), policy: consecutivePolicy)
        try assertEqual(aConsecutive.wasDeduplicated, true)
        try assertEqual(aConsecutive.item.id, aNonConsecutive.item.id)

        // 3. recent24Hours: >24h later creates new entry
        let recent24Policy = DeduplicationPolicy(strategy: .mergeAndBumpToTop, scope: .recent24Hours)
        let aLater = try db.upsertClip(NewClipPayload(
            contentHash: "h-a",
            contentType: .text,
            title: "Alpha",
            plainText: "Alpha",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Alpha".utf8))],
            timestamp: 4500 + 90_000
        ), policy: recent24Policy)
        try assertEqual(aLater.wasDeduplicated, false)

        // 4. disabled: always inserts new entry
        let disabledPolicy = DeduplicationPolicy(strategy: .disabled)
        let aDisabled = try db.upsertClip(NewClipPayload(
            contentHash: "h-a",
            contentType: .text,
            title: "Alpha",
            plainText: "Alpha",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Alpha".utf8))],
            timestamp: 4500 + 90_100
        ), policy: disabledPolicy)
        try assertEqual(aDisabled.wasDeduplicated, false)
    }),

    ("Deduplication: cross-format text upgrade, whitespace/URL/color normalization & image pixel hash", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let policy = DeduplicationPolicy.default

        // Cross-format text + whitespace normalization + richer format upgrade
        let plainRes = try db.upsertClip(NewClipPayload(
            contentHash: "raw-plain",
            contentType: .text,
            title: "Hello World",
            plainText: "  Hello\r\nWorld  ",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("  Hello\r\nWorld  ".utf8))],
            timestamp: 1000
        ), policy: policy)
        try assertEqual(plainRes.wasDeduplicated, false)

        let rtfRes = try db.upsertClip(NewClipPayload(
            contentHash: "raw-rtf",
            contentType: .rtf,
            title: "Hello World",
            plainText: "Hello\nWorld",
            representations: [
                ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Hello\nWorld".utf8)),
                ClipRepresentationInput(uti: "public.rtf", data: Data("{\\rtf1 Hello}".utf8))
            ],
            timestamp: 2000
        ), policy: policy)
        try assertEqual(rtfRes.wasDeduplicated, true)
        try assertEqual(rtfRes.item.id, plainRes.item.id)
        try assertEqual(rtfRes.item.contentType, .rtf, "Expected plain text to upgrade to RTF")

        // Color semantic normalization (#fff vs rgb(255, 255, 255))
        let c1 = ContentClassifier.classify(plainText: "#fff")
        let c2 = ContentClassifier.classify(plainText: "rgb(255, 255, 255)")
        let k1 = DeduplicationFingerprint.computeKey(contentType: c1.contentType, plainText: c1.plainText, previewMeta: c1.previewMeta, policy: policy)
        let k2 = DeduplicationFingerprint.computeKey(contentType: c2.contentType, plainText: c2.plainText, previewMeta: c2.previewMeta, policy: policy)
        try assertEqual(k1, k2, "Equivalent colors should produce identical dedup key")

        // URL semantic normalization
        let u1 = ContentClassifier.classify(plainText: "https://Example.COM:443/docs/")
        let u2 = ContentClassifier.classify(plainText: "https://example.com/docs")
        let uk1 = DeduplicationFingerprint.computeKey(contentType: u1.contentType, plainText: u1.plainText, previewMeta: u1.previewMeta, policy: policy)
        let uk2 = DeduplicationFingerprint.computeKey(contentType: u2.contentType, plainText: u2.plainText, previewMeta: u2.previewMeta, policy: policy)
        try assertEqual(uk1, uk2, "Equivalent URLs should produce identical dedup key")

        // Image pixel hash: same image in PNG vs TIFF
        let pngData = makeSamplePNG(width: 800, height: 600)
        let rep = NSBitmapImageRep(data: pngData)!
        let tiffData = rep.tiffRepresentation!
        let pngPx = ImagePixelHasher.pixelHash(from: pngData)
        let tiffPx = ImagePixelHasher.pixelHash(from: tiffData)
        try assertTrue(pngPx != nil && pngPx == tiffPx, "PNG and TIFF of identical image should share pixel hash")

        let img1 = try db.upsertClip(NewClipPayload(
            contentHash: "raw-img-png",
            contentType: .image,
            title: "PNG",
            representations: [ClipRepresentationInput(uti: "public.png", data: pngData)],
            imageDataForThumbnail: pngData,
            timestamp: 3000
        ), policy: policy)
        let img2 = try db.upsertClip(NewClipPayload(
            contentHash: "raw-img-tiff",
            contentType: .image,
            title: "TIFF",
            representations: [ClipRepresentationInput(uti: "public.tiff", data: tiffData)],
            imageDataForThumbnail: tiffData,
            timestamp: 4000
        ), policy: policy)
        try assertEqual(img2.wasDeduplicated, true)
        try assertEqual(img2.item.id, img1.item.id)
        try assertTrue(tiffData.count > ClioConstants.inlineDataThresholdBytes)
        let tiffHash = BlobStore.sha256Hex(for: tiffData)
        try assertTrue(try db.blobStore.readBlob(hash: tiffHash) == nil, "Duplicate TIFF must not leave an orphan blob")
    }),

    ("Deduplication: historical scan & merge preserves Pinboards, OCR, customTitle & cleans orphans", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let disabled = DeduplicationPolicy(strategy: .disabled)
        let bigData = Data(repeating: 0x42, count: 70 * 1024)

        let older = try db.upsertClip(NewClipPayload(
            contentHash: "hist-1",
            contentType: .text,
            title: "Duplicate Note",
            plainText: "Duplicate Note\r\n",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: bigData)],
            timestamp: 1000
        ), policy: disabled).item
        try db.updateCustomTitle(itemID: older.id, customTitle: "重要备注")
        try db.updateOCRText(itemID: older.id, ocrText: "OCR 保留文本")

        let board = try db.createPinboard(name: "核心看板", colorHex: "#007AFF")
        try db.addItem(older.id, toPinboard: board.id)

        let newer = try db.upsertClip(NewClipPayload(
            contentHash: "hist-2",
            contentType: .rtf,
            title: "Duplicate Note",
            plainText: "Duplicate Note",
            representations: [
                ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Duplicate Note".utf8)),
                ClipRepresentationInput(uti: "public.rtf", data: Data("{\\rtf1 Duplicate Note}".utf8))
            ],
            timestamp: 2000
        ), policy: disabled).item

        let scan = try db.scanDuplicates(policy: .default)
        try assertEqual(scan.groups.count, 1)
        try assertEqual(scan.totalDuplicateItemCount, 1)
        try assertEqual(scan.groups[0].primaryItem.id, newer.id)

        let cleanup = try db.mergeDuplicateGroups(scan.groups, keepRicherFormat: true)
        try assertEqual(cleanup.mergedGroupCount, 1)
        try assertEqual(cleanup.removedItemCount, 1)
        try assertEqual(cleanup.preservedPinboardLinks, 1)
        try assertEqual(cleanup.deletedBlobCount, 1)

        // Verify Pinboard link, customTitle, OCR, and stats were all preserved on the surviving item
        let boardItems = try db.fetchItems(inPinboard: board.id, contentType: nil, limit: 10, offset: 0)
        try assertEqual(boardItems.count, 1)
        try assertEqual(boardItems[0].id, newer.id)
        try assertEqual(boardItems[0].previewMeta.customTitle, "重要备注")
        try assertEqual(boardItems[0].ocrText, "OCR 保留文本")
        try assertEqual(boardItems[0].duplicateCount, 1)

        let stats = try db.deduplicationStats()
        try assertEqual(stats.totalDeduplicatedHits, 1)
        try assertEqual(stats.itemsWithDuplicates, 1)

        let scanAfter = try db.scanDuplicates(policy: .default)
        try assertEqual(scanAfter.groups.count, 0)
    })
]

// MARK: - Runner

var passed = 0
var failed = 0
let start = Date()

print("==> Running ReclipTestRunner (\(tests.count) tests)...")
for test in tests {
    let t0 = Date()
    do {
        try test.body()
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        print("  ✔ \(test.name) (\(ms)ms)")
        passed += 1
    } catch {
        print("  ✘ \(test.name): \(error)")
        failed += 1
    }
}

let totalMs = Int(Date().timeIntervalSince(start) * 1000)
print("==> Summary: \(passed) passed, \(failed) failed (\(totalMs)ms)")
if failed > 0 {
    exit(1)
}
