import AppKit
@testable import ClipCapture
import ClipCore
import ClipStorage
import Foundation
import ImageIO
import Testing

@Suite("ClipCapture Privacy & Classification Tests")
struct ClipCaptureTests {
    @Test("Icon sampling preserves hue through transparency and skips transparent pixels")
    func iconAccent() throws {
        func accent(red: CGFloat, alpha: CGFloat) throws -> String {
            let context = try #require(CGContext(data: nil, width: 24, height: 24, bitsPerComponent: 8,
                bytesPerRow: 96, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(red: red, green: 0, blue: 0, alpha: alpha)
            context.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
            let icon = NSImage(cgImage: try #require(context.makeImage()), size: NSSize(width: 24, height: 24))
            return try #require(AppIconColorExtractor.shared.dominantAccentHex(
                forBundleID: "com.reclip.test.\(UUID())", icon: icon))
        }
        let red = try accent(red: 1, alpha: 1)
        #expect(red.dropFirst().prefix(2) > red.suffix(2))
        #expect(try accent(red: 1, alpha: 0.75) == red)
        #expect(try accent(red: 1, alpha: 0.25) == "#7A7A80")
        #expect(try accent(red: 0, alpha: 1) == "#0B0B0D")
    }

    @MainActor
    @Test("Disabling image capture strips embedded images but keeps ordinary formatted text")
    func embeddedImages() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for mask in 0..<4 {
            let htmlImage = mask & 1 != 0
            let rtfImage = mask & 2 != 0
            board.clearContents()
            board.setString("正文", forType: .string)
            board.setString(htmlImage ? "<IMG src='data:image/png;base64,AA=='>" : "<b>正文</b>", forType: .html)
            board.setString(rtfImage ? #"{\rtf1 {\pict 00}}"# : #"{\rtf1 hello}"#, forType: .rtf)
            var snapshot = try #require(PasteboardMonitor.readSnapshot(from: board, rawTypes: board.types!.map(\.rawValue),
                settings: ClioSettings(captureImages: false), bundleID: nil))
            let omitted = PasteboardMonitor.stripEmbeddedImages(&snapshot.representations, fallback: &snapshot.fallback,
                hasImageType: false)
            #expect(omitted == (htmlImage || rtfImage))
            let kept = snapshot.representations.map(\.uti)
            #expect(kept.contains("public.html") == !htmlImage)
            #expect(kept.contains("public.rtf") == !rtfImage)
            #expect(snapshot.representations.first?.data == Data("正文".utf8))
        }
    }

    private func sampleBitmap() throws -> NSBitmapImageRep {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        memset(bitmap.bitmapData!, 128, bitmap.bytesPerRow * bitmap.pixelsHigh)
        return bitmap
    }

    @MainActor
    @Test("PNG and TIFF share one stored image and restore both formats")
    func compactImages() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let bitmap = try sampleBitmap()
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        let tiff = try #require(bitmap.tiffRepresentation)
        let compact = try #require(ClipboardImageEncoding.compactPNG(from: tiff))
        #expect(compact.count < tiff.count)
        #expect(ClipboardImageEncoding.compactPNG(from: png) == nil)
        board.setData(png, forType: .png)
        board.setData(tiff, forType: .tiff)
        let snapshot = try #require(PasteboardMonitor.readSnapshot(from: board, rawTypes: board.types!.map(\.rawValue),
            settings: ClioSettings(), bundleID: nil))
        #expect(snapshot.representations == [.init(uti: "public.png", data: png)])
        board.clearContents()
        board.setData(Data([0]), forType: .png)
        board.setData(tiff, forType: .tiff)
        let fallback = try #require(PasteboardMonitor.readSnapshot(from: board, rawTypes: board.types!.map(\.rawValue),
            settings: ClioSettings(), bundleID: nil))
        #expect(fallback.representations == [.init(uti: "public.tiff", data: tiff)])

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try DatabaseManager(baseDirectory: dir)
        let item = try db.upsertClip(NewClipPayload(contentHash: "dual", contentType: .image, title: "image",
            representations: snapshot.representations, imageDataForThumbnail: png)).item
        let executor = PasteExecutor(storage: db, monitor: nil)
        _ = try executor.writeToPasteboard(board, item: item, mode: .originalFormat, representations: snapshot.representations)
        #expect(board.data(forType: .png) == png)
        let restored = try #require(board.data(forType: .tiff))
        #expect(NSBitmapImageRep(data: restored)?.pixelsWide == 256)
    }

    @MainActor
    @Test("Generic and legacy clipboard images use a single known format and honor image settings")
    func genericClipboardImages() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let bitmap = try sampleBitmap()
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        let tiff = try #require(bitmap.tiffRepresentation)
        for (type, bytes, expected) in [("public.image", png, "public.png"),
                                        ("Apple PNG pasteboard type", png, "public.png"),
                                        ("public.image", tiff, "public.tiff"),
                                        ("NSTIFFPboardType", tiff, "public.tiff"),
                                        ("NeXT TIFF v4.0 pasteboard type", tiff, "public.tiff")] {
            board.clearContents()
            try #require(board.setData(bytes, forType: .init(type)))
            // AppKit 会把 NSTIFFPboardType 改写成标准名称。只有仍可读取原名称时才模拟单独声明旧名。
            let declared = try #require(board.types?.map(\.rawValue))
            let types = declared.contains(type) ? [type] : declared
            let snapshot = try #require(PasteboardMonitor.readSnapshot(from: board, rawTypes: types,
                settings: ClioSettings(), bundleID: nil))
            #expect(snapshot.representations == [.init(uti: expected, data: bytes)], "来源格式 \(type)")
            let disabled = PasteboardMonitor.readSnapshot(from: board, rawTypes: types,
                settings: ClioSettings(captureImages: false), bundleID: nil)
            #expect(disabled?.representations.isEmpty ?? true)
        }
        board.clearContents()
        board.setData(Data([0]), forType: .init("public.image"))
        board.setString("caption", forType: .string)
        let caption = try #require(PasteboardMonitor.readSnapshot(from: board, rawTypes: board.types!.map(\.rawValue),
            settings: ClioSettings(), bundleID: nil))
        #expect(caption.representations.map(\.uti) == ["public.utf8-plain-text"])
    }

    @MainActor
    @Test("JPEG 2000 and icon copies retain their original format and respect image capture settings")
    func originalImageFormats() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let bitmap = try sampleBitmap()
        let image = try #require(bitmap.cgImage)
        let tiff = try #require(bitmap.tiffRepresentation)
        for (uti, filename) in [("public.jpeg-2000", "photo.JP2"), ("com.apple.icns", "app.icns"),
                                ("com.microsoft.ico", "favicon.ico")] {
            let data = NSMutableData()
            let destination = try #require(CGImageDestinationCreateWithData(data, uti as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, nil)
            try #require(CGImageDestinationFinalize(destination))
            board.clearContents()
            try #require(board.setData(data as Data, forType: .init(uti)))
            try #require(board.setData(tiff, forType: .tiff))
            let types = try #require(board.types?.map(\.rawValue))
            let snapshot = try #require(PasteboardMonitor.readSnapshot(from: board, rawTypes: types,
                settings: ClioSettings(), bundleID: nil))
            #expect(snapshot.representations.first == .init(uti: uti, data: data as Data))
            let disabled = PasteboardMonitor.readSnapshot(from: board, rawTypes: types,
                settings: ClioSettings(captureImages: false), bundleID: nil)
            #expect(disabled?.representations.isEmpty ?? true)
            #expect(ContentClassifier.classify(plainText: filename, hasImage: true).contentType == .image)
        }
    }

    @MainActor
    @Test("WeChat attachments and multiple files keep their file URLs")
    func weChatFiles() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for names in [["photo.png"], ["document.pdf"], ["first.png", "second.jpg"]] {
            let urls = names.map { URL(fileURLWithPath: "/tmp/" + $0) }
            let items = urls.map { url in
                let item = NSPasteboardItem()
                item.setString(url.absoluteString, forType: .fileURL)
                if names != ["photo.png"] { item.setData(Data([1]), forType: .tiff) }
                return item
            }
            board.clearContents()
            try #require(board.writeObjects(items))
            let types = try #require(board.types?.map(\.rawValue))
            let snapshot = try #require(PasteboardMonitor.readSnapshot(from: board, rawTypes: types,
                settings: ClioSettings(), bundleID: "com.tencent.xinWeChat"))
            #expect(snapshot.fileURLs == urls)
            #expect(PasteboardMonitor.readSnapshot(from: board, rawTypes: types,
                settings: ClioSettings(captureFiles: false), bundleID: "com.tencent.xinWeChat") == nil)
        }
    }

    @MainActor
    @Test("WeChat message images paste as pixels even when the temporary file is gone",
          arguments: ["png", "JPEG", "tif", "webp"])
    func weChatImage(ext: String) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try DatabaseManager(baseDirectory: dir)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let source = "com.tencent.xinWeChat"
        let url = dir.appendingPathComponent("expired.\(ext)")
        let gif = try #require(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="))
        let tiff = try #require(NSImage(data: gif)?.tiffRepresentation)
        let input = NSPasteboardItem()
        input.setData(tiff, forType: .tiff)
        input.setString(url.absoluteString, forType: .fileURL)
        try #require(board.writeObjects([input]))

        let types = try #require(board.types?.map(\.rawValue))
        let snapshot = try #require(PasteboardMonitor.readSnapshot(from: board, rawTypes: types,
            settings: ClioSettings(captureFiles: false), bundleID: source))
        #expect(snapshot.fileURLs.isEmpty)
        #expect(snapshot.fallback == nil)
        #expect(snapshot.representations == [.init(uti: "public.tiff", data: tiff)])
        let result = ContentClassifier.classify(plainText: snapshot.fallback, hasImage: true,
            imageFormat: "TIFF", fileURLs: snapshot.fileURLs)
        #expect(result.contentType == .image)
        #expect(PasteboardMonitor.readSnapshot(from: board, rawTypes: types,
            settings: ClioSettings(captureImages: false), bundleID: source) == nil)
        let finder = try #require(PasteboardMonitor.readSnapshot(from: board, rawTypes: types,
            settings: ClioSettings(), bundleID: "com.apple.finder"))
        #expect(finder.fileURLs == [url])

        let executor = PasteExecutor(storage: db, monitor: nil)
        for legacy in [false, true] {
            let item = try db.upsertClip(NewClipPayload(contentHash: legacy ? "old" : "new",
                contentType: legacy ? .file : result.contentType, title: result.title,
                sourceBundleID: source, previewMeta: legacy ? .init(filePaths: [url.path]) : result.previewMeta,
                representations: legacy ? finder.representations : snapshot.representations)).item
            let reps = try PasteExecutor.prepareRepresentations(item: item, mode: .originalFormat, storage: db)
            _ = try executor.writeToPasteboard(board, item: item, mode: .originalFormat, representations: reps)
            #expect(board.data(forType: .tiff) == tiff)
            let png = try #require(board.data(forType: .png))
            #expect(NSBitmapImageRep(data: png)?.pixelsWide == 1)
            #expect(board.data(forType: .fileURL) == nil)
            #expect(board.string(forType: .string) == nil)
        }
    }

    @MainActor
    @Test("Terminal image paste supplies a readable local file instead of a source link",
          arguments: ["com.mitchellh.ghostty", "com.apple.Terminal", "com.googlecode.iterm2"], [true, false])
    func terminalImagePaste(target: String, screenshot: Bool) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try DatabaseManager(baseDirectory: dir)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let gif = try #require(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="))
        let image = try #require(NSBitmapImageRep(data: gif))
        let png = try #require(image.representation(using: .png, properties: [:]))
        let originalImage = screenshot ? try #require(image.tiffRepresentation) : png
        let type: NSPasteboard.PasteboardType = screenshot ? .tiff : .png
        var reps = [ClipRepresentationInput(uti: type.rawValue, data: originalImage)]
        if !screenshot {
            reps.append(.init(uti: "public.utf8-plain-text", data: Data("https://example.org/photo".utf8)))
        }
        let item = try db.upsertClip(NewClipPayload(contentHash: "image", contentType: .image,
            title: "image", representations: reps)).item
        let executor = PasteExecutor(storage: db, monitor: nil)
        let prepared = try PasteExecutor.prepareRepresentations(item: item, mode: .originalFormat,
                                                              storage: db, pasteTarget: target)
        _ = try executor.writeToPasteboard(board, item: item, mode: .originalFormat, representations: prepared)
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        let url = try #require(urls?.first)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(url.pathExtension == "png")
        let file = try Data(contentsOf: url)
        if screenshot {
            #expect(file.starts(with: [0x89, 0x50, 0x4e, 0x47]))
            #expect(NSBitmapImageRep(data: file)?.pixelsWide == image.pixelsWide)
        } else {
            #expect(file == png)
        }
        #expect(board.string(forType: .string) == url.path)
        #expect(board.data(forType: type) == originalImage)
        for other in [nil, "com.apple.Notes"] {
            let original = try PasteExecutor.prepareRepresentations(item: item, mode: .originalFormat,
                                                                    storage: db, pasteTarget: other)
            #expect(original == reps)
        }
    }

    @MainActor
    @Test("Missing image data must not send accompanying text to a terminal")
    func missingTerminalImage() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try DatabaseManager(baseDirectory: dir)
        let item = try db.upsertClip(NewClipPayload(contentHash: "missing", contentType: .image,
            title: "image", representations: [.init(uti: "public.utf8-plain-text", data: Data("photo.png".utf8))])).item
        #expect(throws: CocoaError.self) {
            try PasteExecutor.prepareRepresentations(item: item, mode: .originalFormat,
                                                      storage: db, pasteTarget: "com.mitchellh.ghostty")
        }
    }

    @MainActor
    @Test("Finder desktop copies only; folders, rename and search fields still allow paste")
    func finderPaste() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let desktop = PasteExecutor.allowsFinderPaste(role: "AXGroup", subrole: nil, windowSubrole: nil)
        let result = PasteExecutor.delayedPaste(on: board, writtenCount: board.changeCount,
                                                targetPID: 1, frontPID: 1, allowPaste: desktop) {
            Issue.record("不应向桌面发送粘贴快捷键")
            return true
        }
        #expect(result == .copiedOnly)
        #expect(!PasteExecutor.allowsFinderPaste(role: nil, subrole: nil, windowSubrole: nil))
        #expect(PasteExecutor.allowsFinderPaste(role: "AXTextField", subrole: nil, windowSubrole: nil))
        #expect(PasteExecutor.allowsFinderPaste(role: nil, subrole: "AXSearchField", windowSubrole: nil))
        #expect(PasteExecutor.allowsFinderPaste(role: "AXOutline", subrole: nil, windowSubrole: "AXStandardWindow"))
    }

    @MainActor
    @Test("Delayed paste requires both the original clipboard and the intended frontmost app")
    func delayedPaste() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("selected", forType: .string)
        let written = board.changeCount
        // 按 PID 缺失、非正、正值相等或不同划分，穷举版本、焦点、授权和发送结果。
        let pids: [pid_t?] = [nil, -1, 0, 1, 2]
        for changed in [false, true] {
            if changed {
                board.clearContents()
                board.setString("new", forType: .string)
            }
            for target in pids {
                for front in pids {
                    for mask in 0..<4 {
                        let allowed = mask & 1 != 0
                        let succeeds = mask & 2 != 0
                        let shouldPost = !changed && allowed && (target ?? 0) > 0 && target == front
                        var posted = false
                        let result = PasteExecutor.delayedPaste(on: board, writtenCount: written,
                            targetPID: target, frontPID: front, allowPaste: allowed) {
                            posted = true
                            return succeeds
                        }
                        #expect(posted == shouldPost)
                        switch result {
                        case .failed: #expect(changed || (shouldPost && !succeeds))
                        case .copiedOnly: #expect(!changed && !shouldPost)
                        case .pasted: #expect(shouldPost && succeeds)
                        case .copiedOnlyAccessibilityDenied: Issue.record("此阶段不应改变辅助功能授权结果")
                        }
                    }
                }
            }
            #expect(board.string(forType: .string) == (changed ? "new" : "selected"))
        }
    }

    @Test("PrivacyGuard blocks concealed, transient, 1Password, internal, and blacklisted sources")
    func privacyGuardFiltering() {
        let guardEngine = PrivacyGuard(ignoredBundleIDs: ["com.1password.1password", "com.apple.Passwords"])

        let plain = "public.utf8-plain-text"
        let blocked = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
                       "org.nspasteboard.AutoGeneratedType", "com.agilebits.onepassword",
                       ClioConstants.internalSourceUTI, "Vendor.CONCEALED", "OnePassword.custom"]
        for type in blocked {
            for types in [[type], [plain, type], [type, plain]] {
                #expect(guardEngine.shouldIgnore(pasteboardTypes: types, sourceBundleID: "com.apple.Notes"))
            }
        }
        for id in ["com.1password.1password", "com.apple.Passwords"] {
            #expect(guardEngine.shouldIgnore(pasteboardTypes: [plain], sourceBundleID: id))
        }
        #expect(!guardEngine.shouldIgnore(pasteboardTypes: [plain], sourceBundleID: "com.apple.Notes"))
    }

    @Test("PrivacyGuard pause and resume lifecycle")
    func privacyGuardPauseResume() {
        let guardEngine = PrivacyGuard(ignoredBundleIDs: [])
        let start = Date(timeIntervalSince1970: 10_000)
        for (duration, seconds) in [(PauseDuration.fifteenMinutes, 900.0), (.oneHour, 3600.0)] {
            for elapsed in [0, seconds - 1, seconds, seconds + 1] {
                guardEngine.pause(for: .untilResumed, now: start)
                guardEngine.pause(for: duration, now: start)
                let now = start.addingTimeInterval(elapsed)
                #expect(guardEngine.shouldIgnore(pasteboardTypes: [], sourceBundleID: nil, now: now) == (elapsed < seconds))
            }
            guardEngine.pause(for: duration, now: start)
            guardEngine.pause(for: .untilResumed, now: start)
            #expect(guardEngine.pausedUntilDate == nil)
            #expect(guardEngine.shouldIgnore(pasteboardTypes: [], sourceBundleID: nil, now: start.addingTimeInterval(999_999)))
            guardEngine.resume()
            #expect(!guardEngine.isPaused)
        }
    }

    @MainActor
    @Test("Timed and manual resume skip clipboard changes made while paused")
    func pausedMonitor() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try DatabaseManager(baseDirectory: dir)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let monitor = PasteboardMonitor(storage: db, pasteboard: board, privacyGuard: PrivacyGuard(ignoredBundleIDs: []))
        monitor.start()
        defer { monitor.stop() }
        monitor.pause(for: .untilResumed)
        board.clearContents()
        board.setString("private", forType: .string)
        monitor.resume()
        try await Task.sleep(for: .milliseconds(600))
        #expect(try db.fetchHistory().isEmpty)

        var resumed = false
        monitor.onMonitoringChanged = { [weak monitor] in resumed = monitor?.privacyGuard.isPaused == false }
        monitor.pause(for: .fifteenMinutes, now: Date().addingTimeInterval(-899.8))
        board.clearContents()
        board.setString("also private", forType: .string)
        for _ in 0..<40 where !resumed { try await Task.sleep(for: .milliseconds(50)) }
        try #require(resumed)
        try await Task.sleep(for: .milliseconds(600))
        #expect(try db.fetchHistory().isEmpty)
        board.clearContents()
        board.setString("public", forType: .string)
        for _ in 0..<40 {
            if try !db.fetchHistory().isEmpty { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(try db.fetchHistory().map(\.plainText) == ["public"])
    }

    private final class DeferredText: NSObject, NSPasteboardItemDataProvider {
        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
            #expect(Thread.isMainThread)
            item.setString("mixed", forType: type)
        }
    }

    @MainActor
    @Test("An image accompanying a file promise is captured only when both capture settings allow it")
    func promisedImage() async throws {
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
        let store = SettingsStore(defaults: defaults)
        let monitor = PasteboardMonitor(storage: db, pasteboard: board,
            privacyGuard: PrivacyGuard(ignoredBundleIDs: []), settingsStore: store)
        monitor.start()
        defer { monitor.stop() }
        let gif = try #require(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="))
        for (files, images) in [(false, false), (false, true), (true, false), (true, true)] {
            store.update {
                $0.captureFiles = files
                $0.captureImages = images
            }
            let item = NSPasteboardItem()
            item.setData(Data([1]), forType: .init("com.apple.pasteboard.promised-file-url"))
            item.setData(gif, forType: .init("com.compuserve.gif"))
            board.clearContents()
            try #require(board.writeObjects([item]))
            try await Task.sleep(for: .milliseconds(600))
            if !files || !images { #expect(try db.fetchHistory().isEmpty) }
        }
        let clip = try #require(try db.fetchHistory().first)
        #expect(clip.contentType == .image)
        let reps = try db.fetchRepresentations(forItemID: clip.id)
        let original = try #require(reps.first { $0.uti == "com.compuserve.gif" })
        #expect(try db.loadRepresentationData(original) == gif)
        #expect(!reps.contains { $0.uti == "com.apple.pasteboard.promised-file-url" })
    }

    @MainActor
    @Test("Capture settings filter file copies and mixed formats without losing plain text")
    func captureSettings() async throws {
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
        let store = SettingsStore(defaults: defaults)
        let monitor = PasteboardMonitor(storage: db, pasteboard: board,
            privacyGuard: PrivacyGuard(ignoredBundleIDs: []), settingsStore: store)
        monitor.start()
        defer { monitor.stop() }
        store.update {
            $0.captureFiles = false
            $0.captureImages = false
            $0.preserveRichText = false
        }
        board.clearContents()
        board.setString("file:///tmp/private", forType: .fileURL)
        board.setString("/tmp/private", forType: .string)
        try await Task.sleep(for: .milliseconds(600))
        board.clearContents()
        board.setData(Data([1]), forType: .png)
        board.setData(Data([1]), forType: .init("com.compuserve.gif"))
        try await Task.sleep(for: .milliseconds(600))
        board.clearContents()
        board.setData(Data([1]), forType: .init("public.image"))
        board.setString("data:image/png;base64,AA==", forType: .string)
        try await Task.sleep(for: .milliseconds(600))
        #expect(try db.fetchHistory().isEmpty)

        let provider = DeferredText()
        for (index, text) in ["mixed", "html", "rtf"].enumerated() {
            board.clearContents()
            if index == 0 {
                let mixed = NSPasteboardItem()
                mixed.setData(Data([1]), forType: .png)
                mixed.setString("<b>\(text)</b>", forType: .html)
                try #require(mixed.setDataProvider(provider, forTypes: [.string]))
                try #require(board.writeObjects([mixed]))
            } else if index == 1 {
                board.setString("<b>\(text)</b>", forType: .html)
            } else {
                board.setData(Data("{\\rtf1 rtf}".utf8), forType: .rtf)
            }
            for _ in 0..<40 {
                if try db.fetchHistory().count > index { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            let item = try #require(try db.fetchHistory().first)
            #expect(item.plainText == text)
            #expect(try db.fetchRepresentations(forItemID: item.id).map(\.uti) == ["public.utf8-plain-text"])
        }

        store.update { $0.preserveRichText = true }
        board.clearContents()
        board.setString("<p>caption</p><img src='data:image/png;base64,AA=='>", forType: .html)
        board.setString("data:image/png;base64,AA==", forType: .string)
        for _ in 0..<40 {
            if try db.fetchHistory().count > 3 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let caption = try #require(try db.fetchHistory().first)
        #expect(caption.plainText == "caption")
        #expect(try db.fetchRepresentations(forItemID: caption.id).map(\.uti) == ["public.utf8-plain-text"])

        store.update { $0.captureImages = true }
        let gif = try #require(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="))
        let mixed = NSPasteboardItem()
        mixed.setData(gif, forType: .init("com.compuserve.gif"))
        mixed.setString("https://example.org/photo", forType: .string)
        board.clearContents()
        board.writeObjects([mixed])
        for _ in 0..<40 {
            if try db.fetchHistory().count > 4 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let captured = try #require(try db.fetchHistory().first)
        #expect(captured.contentType == .image)
        #expect(captured.previewMeta.imageFormat == "GIF")
        let reps = try PasteExecutor.prepareRepresentations(item: captured, mode: .originalFormat, storage: db)
        #expect(reps.first { $0.uti == "com.compuserve.gif" }?.data == gif)
    }

    @Test("Image copies with URLs or filenames remain images; documents and files keep their types")
    func compositeImages() {
        let web = ContentClassifier.classify(plainText: "https://example.org/photo", hasHTML: true, hasImage: true)
        #expect(web.contentType == .image)
        #expect(web.previewMeta.linkURL == nil)
        #expect(ContentClassifier.classify(plainText: "Photo 1.HEIC", hasImage: true).contentType == .image)
        #expect(ContentClassifier.classify(plainText: "Report", hasRTF: true, hasImage: true).contentType == .rtf)
        #expect(ContentClassifier.classify(plainText: "Article", hasHTML: true, hasImage: true).contentType == .html)
        let file = URL(fileURLWithPath: "/tmp/photo.webp")
        #expect(ContentClassifier.classify(plainText: nil, hasImage: true, fileURLs: [file]).contentType == .file)
    }

    @Test("Large clips keep full-text classification, Unicode counts and first-line titles")
    func longTextClassification() {
        let first = String(repeating: "👩‍💻e\u{301}", count: 41)
        let title = String(first.prefix(80))
        #expect(ContentClassifier.classify(plainText: title).title == title)
        #expect(ContentClassifier.classify(plainText: first).title == title + "…")
        let text = " \r\n" + first + "\r\n" + String(repeating: "日志\n", count: 4096)
            + "\u{85}\u{2028}\u{2029}\u{B}\u{C}func example() -> Int"
        let result = ContentClassifier.classify(plainText: text)
        #expect(result.contentType == .code)
        #expect(result.title == title + "…")
        #expect(result.plainText == text)
        #expect(result.previewMeta.charCount == text.count)
        #expect(result.previewMeta.lineCount == text.components(separatedBy: .newlines).count)
        #expect(ContentClassifier.looksLikeCode("let let let ") == false)
        #expect(ContentClassifier.looksLikeCode("A:\u{2028}  B -> C"))
        #expect(ContentClassifier.looksLikeCode("A:  B -> C") == false)
        #expect(ContentClassifier.looksLikeCode(#"{"key":true}"#))
        #expect(ContentClassifier.classify(plainText: "a  \r\nb\n").previewMeta.lineCount == 4)
    }

    @Test("Long code markers can cross the prefix boundary and must match in full")
    func longCodeMarkers() {
        let prefix = String(repeating: "x", count: 4094)
        #expect(ContentClassifier.looksLikeCode(prefix + "func f() -> Int"))
        #expect(!ContentClassifier.looksLikeCode(prefix + "fu un nc c ->"))
        #expect(!ContentClassifier.looksLikeCode("let " + prefix + "let "))
    }

    @Test("ContentClassifier recognizes color, link, code, file, image, and plain text")
    func contentClassification() {
        let hexColor = ContentClassifier.classify(plainText: "#FF5733")
        #expect(hexColor.contentType == .color)
        #expect(hexColor.previewMeta.colorHex == "#FF5733")
        #expect(hexColor.previewMeta.colorRGB == "rgb(255, 87, 51)")

        let rgbColor = ContentClassifier.classify(plainText: "rgb(10, 20, 30)")
        #expect(rgbColor.contentType == .color)
        #expect(rgbColor.previewMeta.colorHex == "#0A141E")

        let link = ContentClassifier.classify(plainText: "https://developer.apple.com/documentation/appkit")
        #expect(link.contentType == .link)
        #expect(link.previewMeta.linkDomain == "developer.apple.com")

        let code = ContentClassifier.classify(plainText: """
        import Foundation
        func greet(name: String) -> String {
            return "Hello, \\(name)"
        }
        """)
        #expect(code.contentType == .code)

        let file = ContentClassifier.classify(
            plainText: nil,
            fileURLs: [URL(fileURLWithPath: "/tmp/report.pdf"), URL(fileURLWithPath: "/tmp/notes.md")]
        )
        #expect(file.contentType == .file)
        #expect(file.previewMeta.fileCount == 2)

        let image = ContentClassifier.classify(plainText: nil, hasImage: true, imageFormat: "PNG")
        #expect(image.contentType == .image)

        let plain = ContentClassifier.classify(plainText: "今天下午三点开产品评审会")
        #expect(plain.contentType == .text)
        #expect(plain.previewMeta.charCount == 12)
    }
}
