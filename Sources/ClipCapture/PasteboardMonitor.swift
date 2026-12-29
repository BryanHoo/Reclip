import AppKit
import ClipCore
import ClipStorage
import Foundation
import ImageIO
import os

enum WeChatImage {
    static let bundleID = "com.tencent.xinWeChat"

    static func isSingleImage(_ paths: [String]) -> Bool {
        paths.count == 1 && ClipboardImage.isImageFile(paths[0])
    }
}

public final class PasteboardMonitor: @unchecked Sendable {
    private static let imageAliases: [NSPasteboard.PasteboardType: [String]] = [
        .png: ["Apple PNG pasteboard type"],
        .tiff: ["NeXT TIFF v4.0 pasteboard type", "NSTIFFPboardType"]
    ]
    private static let imageTypes = Set(ClipboardImage.utis + imageAliases.values.joined() + ["public.image"])

    private static let allowedUTIs: [NSPasteboard.PasteboardType] = [
        NSPasteboard.PasteboardType("public.utf8-plain-text"),
        NSPasteboard.PasteboardType("public.rtf"),
        NSPasteboard.PasteboardType("public.html"),
    ] + ClipboardImage.utis.map { NSPasteboard.PasteboardType($0) } + [
        NSPasteboard.PasteboardType("public.file-url"),
        NSPasteboard.PasteboardType("public.url")
    ]

    private static let promisedUTI = "com.apple.pasteboard.promised-file-url"

    private let storage: any ClipStorageProtocol
    private let pasteboard: NSPasteboard
    public let privacyGuard: PrivacyGuard
    private let ocrService: (any OCRServiceProtocol)?
    private let linkService: (any LinkMetadataServiceProtocol)?
    private let settingsProvider: @Sendable () -> ClioSettings

    private let pollQueue = DispatchQueue(label: "com.reclip.pasteboard.poll", qos: .utility)
    private let ingestQueue = DispatchQueue(label: "com.reclip.pasteboard.ingest", qos: .utility, autoreleaseFrequency: .workItem)

    @MainActor private var timer: DispatchSourceTimer?
    @MainActor private var resumeTimer: Timer?
    @MainActor private var appNapActivity: NSObjectProtocol?
    @MainActor public var onMonitoringChanged: (() -> Void)?

    private struct MonitorState: Sendable {
        var lastChangeCount: Int
        var ignoredChangeCount: Int?
        var generation = 0
    }
    private let state: OSAllocatedUnfairLock<MonitorState>

    public var onClipCaptured: (@Sendable (UpsertResult) -> Void)?

    public init(
        storage: any ClipStorageProtocol,
        pasteboard: NSPasteboard = .general,
        privacyGuard: PrivacyGuard = PrivacyGuard(),
        ocrService: (any OCRServiceProtocol)? = nil,
        linkService: (any LinkMetadataServiceProtocol)? = nil,
        settingsStore: SettingsStore? = nil,
        deduplicationPolicyProvider: @escaping @Sendable () -> DeduplicationPolicy = { .default }
    ) {
        self.storage = storage
        self.pasteboard = pasteboard
        self.privacyGuard = privacyGuard
        self.ocrService = ocrService
        self.linkService = linkService
        self.settingsProvider = {
            settingsStore?.current ?? ClioSettings(deduplicationPolicy: deduplicationPolicyProvider())
        }
        self.state = OSAllocatedUnfairLock(
            initialState: MonitorState(lastChangeCount: pasteboard.changeCount)
        )
    }

    @MainActor public func start() {
        guard timer == nil, !privacyGuard.isPaused else { return }

        appNapActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "\(ClioConstants.appName) clipboard changeCount monitoring"
        )

        // 恢复时只记录当前版本，不能把暂停期间最后一次复制的内容补采进历史。
        let baseline = pasteboard.changeCount
        let generation = state.withLock { s in
            s.lastChangeCount = baseline
            s.ignoredChangeCount = nil
            return s.generation
        }

        let source = DispatchSource.makeTimerSource(queue: pollQueue)
        source.schedule(
            deadline: .now() + .milliseconds(ClioConstants.pollIntervalMilliseconds),
            repeating: .milliseconds(ClioConstants.pollIntervalMilliseconds),
            leeway: .milliseconds(25)
        )
        // 回调运行在 pollQueue，不能继承 start() 的主线程隔离。
        source.setEventHandler { @Sendable [weak self] in
            self?.pollOnce(generation: generation)
        }
        source.resume()
        timer = source
    }

    @MainActor public func stop() {
        // 取消定时器不会中断已开始的读取，旧一轮的结果也必须作废。
        state.withLock { $0.generation += 1 }
        resumeTimer?.invalidate()
        resumeTimer = nil
        timer?.cancel()
        timer = nil
        if let activity = appNapActivity {
            ProcessInfo.processInfo.endActivity(activity)
            appNapActivity = nil
        }
    }

    @MainActor public func pause(for duration: PauseDuration, now: Date = Date()) {
        privacyGuard.pause(for: duration, now: now)
        stop()
        if let deadline = privacyGuard.pausedUntilDate {
            let wakeup = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.resume() }
            }
            resumeTimer = wakeup
            RunLoop.main.add(wakeup, forMode: .common)
        }
        onMonitoringChanged?()
    }

    @MainActor public func resume() {
        resumeTimer?.invalidate()
        resumeTimer = nil
        privacyGuard.resume()
        start()
        onMonitoringChanged?()
    }

    /// Registers a changeCount generated by the app itself so it is ignored on the next poll.
    public func markInternalChangeCount(_ changeCount: Int) {
        state.withLock { s in
            s.ignoredChangeCount = changeCount
            s.lastChangeCount = changeCount
        }
    }

    private func pollOnce(generation: Int) {
        let pb = pasteboard
        let currentCount = pb.changeCount

        let shouldProcess = state.withLock { s -> Bool in
            if generation != s.generation || currentCount == s.lastChangeCount {
                return false
            }
            s.lastChangeCount = currentCount
            if let ignored = s.ignoredChangeCount, ignored == currentCount {
                s.ignoredChangeCount = nil
                return false
            }
            return true
        }

        guard shouldProcess else { return }

        // Snapshot types and source app immediately
        let rawTypes = pb.types?.map(\.rawValue) ?? []
        guard !rawTypes.isEmpty else { return }

        let frontApp = NSWorkspace.shared.frontmostApplication
        let bundleID = frontApp?.bundleIdentifier
        let appName = frontApp?.localizedName

        // Privacy filter check
        if privacyGuard.shouldIgnore(pasteboardTypes: rawTypes, sourceBundleID: bundleID) {
            return
        }

        let settings = settingsProvider()
        if !settings.captureFiles && rawTypes.contains(Self.promisedUTI) { return }
        // 只读取文件承诺旁已有的内容，不向来源应用请求生成文件。
        if rawTypes.contains(Self.promisedUTI) && !rawTypes.contains("public.file-url")
            && !rawTypes.contains("public.utf8-plain-text")
            && !(settings.captureImages && rawTypes.contains(where: Self.imageTypes.contains)) {
            return
        }

        // 延迟提供的格式会同步回调 AppKit。只在版本变化后到主线程读取，避免后台触发回调。
        DispatchQueue.main.async { [weak self] in
            self?.capture(currentCount: currentCount, generation: generation, rawTypes: rawTypes,
                          settings: settings, bundleID: bundleID, appName: appName)
        }
    }

    @MainActor
    private func capture(currentCount: Int, generation: Int, rawTypes: [String], settings: ClioSettings,
                         bundleID: String?, appName: String?) {
        let pb = pasteboard
        guard state.withLock({ $0.generation == generation }), pb.changeCount == currentCount else { return }
        guard let snapshot = Self.readSnapshot(from: pb, rawTypes: rawTypes, settings: settings, bundleID: bundleID),
              pb.changeCount == currentCount else { return }
        let timestamp = Date().timeIntervalSince1970
        ingestQueue.async { [weak self] in
            guard let self, self.state.withLock({ $0.generation == generation }) else { return }
            self.ingest(snapshot: snapshot.representations, fallback: snapshot.fallback,
                        preserveRichText: settings.preserveRichText, captureImages: settings.captureImages,
                        hasImageType: rawTypes.contains(where: Self.imageTypes.contains),
                        fileURLs: snapshot.fileURLs,
                        bundleID: bundleID, appName: appName, timestamp: timestamp)
        }
    }

    @MainActor
    static func readSnapshot(from pb: NSPasteboard, rawTypes: [String], settings: ClioSettings, bundleID: String?)
        -> (representations: [ClipRepresentationInput], fallback: String?, fileURLs: [URL])? {
        var representations: [ClipRepresentationInput] = []
        var fileURLs: [URL] = []
        var imageOnly = false
        if rawTypes.contains("public.file-url") {
            // 微信复制单张消息图片时还会提供临时文件地址。只保存图片，避免回贴时输入框选中路径。
            let hasWeChatImage = bundleID == WeChatImage.bundleID && rawTypes.contains(where: imageTypes.contains)
            guard settings.captureFiles || (hasWeChatImage && settings.captureImages) else { return nil }
            fileURLs = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
            imageOnly = hasWeChatImage && WeChatImage.isSingleImage(fileURLs.map(\.path))
            guard imageOnly ? settings.captureImages : settings.captureFiles else { return nil }
        }

        // AppKit 常同时公布标准名称和旧名称。只读取一次，入库前统一为标准 UTI，
        // 让去重、OCR、预览和粘贴共用同一套格式优先级。
        func declaredType(_ type: NSPasteboard.PasteboardType) -> NSPasteboard.PasteboardType? {
            if rawTypes.contains(type.rawValue) { return type }
            guard let alias = imageAliases[type]?.first(where: rawTypes.contains) else { return nil }
            return .init(alias)
        }
        for allowedType in Self.allowedUTIs {
            guard let sourceType = declaredType(allowedType) else { continue }
            let uti = allowedType.rawValue
            let isImage = ClipboardImage.utis.contains(uti)
            if imageOnly && !isImage { continue }
            if !settings.captureImages && isImage { continue }
            if !settings.preserveRichText && (uti == "public.rtf" || uti == "public.html")
                && representations.first?.uti == "public.utf8-plain-text" { continue }
            // PNG 排在 TIFF 前面，避免请求来源应用即时生成大幅 TIFF。损坏的 PNG 不阻止回退。
            if allowedType == .tiff, representations.contains(where: { $0.uti == "public.png" }) { continue }
            guard let data = pb.data(forType: sourceType), !data.isEmpty else { continue }
            guard data.count <= ClioConstants.maxSingleRepresentationBytes else { continue }

            if allowedType == .png, declaredType(.tiff) != nil,
               !ClipboardImageEncoding.isValidPNG(data) { continue }
            representations.append(ClipRepresentationInput(uti: uti, data: data))
        }

        // public.image 不保证实际编码。只有缺少具体图片时才向来源请求数据，
        // 按文件头识别支持的格式，避免把未知字节当成 PNG 或重复采集同一张图。
        if settings.captureImages, rawTypes.contains("public.image"),
           !representations.contains(where: { ClipboardImage.utis.contains($0.uti) }),
           let data = pb.data(forType: .init("public.image")), !data.isEmpty,
           data.count <= ClioConstants.maxSingleRepresentationBytes,
           let source = CGImageSourceCreateWithData(data as CFData, nil),
           let uti = CGImageSourceGetType(source) as String?, ClipboardImage.utis.contains(uti) {
            representations.append(.init(uti: uti, data: data))
        }

        if imageOnly {
            // 图片过大或读取失败时，只有开启文件记录才保留原文件引用。
            if representations.isEmpty { return settings.captureFiles ? ([], nil, fileURLs) : nil }
            return (representations, nil, [])
        }
        let fallback = rawTypes.contains("public.utf8-plain-text") ? nil : pb.string(forType: .string)
        return (representations, fallback, fileURLs)
    }

    // 富文本也可能携带完整图片。在后台检查并提取正文，避免大段 HTML 阻塞主线程。
    static func stripEmbeddedImages(_ representations: inout [ClipRepresentationInput],
                                    fallback: inout String?, hasImageType: Bool) -> Bool {
        var strippedHTML: String?
        var strippedRTF: Data?
        representations.removeAll { rep in
            guard rep.uti == "public.html" || rep.uti == "public.rtf" else { return false }
            let text = decodeRichText(rep.data)
            guard containsImage(text, type: .init(rep.uti)) else { return false }
            if rep.uti == "public.html" { strippedHTML = text } else { strippedRTF = rep.data }
            return true
        }
        // 仅在确实过滤图片时去掉附带的 data URI，独立复制的代码仍按文本处理。
        guard hasImageType || strippedHTML != nil || strippedRTF != nil else { return false }
        representations.removeAll {
            ($0.uti == "public.utf8-plain-text" || $0.uti == "public.url")
                && !isUsableText(String(decoding: $0.data, as: UTF8.self))
        }
        if !isUsableText(fallback), !representations.contains(where: { $0.uti == "public.utf8-plain-text" }) {
            fallback = representations.first { $0.uti == "public.url" }
                .flatMap { String(data: $0.data, encoding: .utf8) } ?? htmlBodyText(strippedHTML)
            if !isUsableText(fallback), let strippedRTF {
                fallback = NSAttributedString(rtf: strippedRTF, documentAttributes: nil)?.string
                    .replacingOccurrences(of: "\u{FFFC}", with: "")
            }
            if !isUsableText(fallback) { fallback = nil }
        }
        return true
    }

    private static func isUsableText(_ text: String?) -> Bool {
        let ignored = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
            .union(CharacterSet(charactersIn: "\u{FFFC}")) // attachment placeholder
        guard let value = text?.trimmingCharacters(in: ignored), !value.isEmpty else { return false }
        let prefix = "data:image/"
        guard value.prefix(prefix.count).lowercased() == prefix, value.contains(",") else { return true }
        return URL(string: value, encodingInvalidCharacters: false) == nil
    }

    private static func decodeRichText(_ data: Data) -> String {
        if data.starts(with: [0xFE, 0xFF]) || data.starts(with: [0xFF, 0xFE]) {
            return String(data: data, encoding: .utf16) ?? ""
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func containsImage(_ text: String, type: NSPasteboard.PasteboardType) -> Bool {
        let bytes = Data(text.lowercased().utf8)
        let markers = type == .html
            ? ["<img", "<picture", "<svg", "data:image/"]
            : ["\\pict", "\\objdata", "\\nextgraphic"]
        return markers.contains { bytes.range(of: Data($0.utf8)) != nil }
    }

    private static func htmlBodyText(_ html: String?) -> String? {
        guard let html,
              let doc = try? XMLDocument(xmlString: html, options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever]),
              let nodes = try? doc.nodes(forXPath: "//body//text()[not(ancestor::script or ancestor::style)]") else { return nil }
        return nodes.compactMap(\.stringValue).joined().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func ingest(snapshot: [ClipRepresentationInput], fallback: String?, preserveRichText: Bool,
                        captureImages: Bool, hasImageType: Bool,
                        fileURLs: [URL], bundleID: String?, appName: String?, timestamp: TimeInterval) {
        var representations = snapshot
        var fallback = fallback
        let omittedImage = !captureImages && Self.stripEmbeddedImages(
            &representations, fallback: &fallback, hasImageType: hasImageType)
        let rtf = representations.first { $0.uti == "public.rtf" }?.data
        let html = representations.first { $0.uti == "public.html" }?.data
        var plainText = representations.first { $0.uti == "public.utf8-plain-text" }
            .flatMap { String(data: $0.data, encoding: .utf8) } ?? fallback
        // 仅提供富文本的应用也应保留可粘贴的文字。解析 HTML 时不加载外部资源。
        if !preserveRichText {
            representations.removeAll { $0.uti == "public.rtf" || $0.uti == "public.html" }
            if plainText == nil, let rtf {
                plainText = NSAttributedString(rtf: rtf, documentAttributes: nil)?.string
            }
            if plainText == nil, let html,
               let doc = try? XMLDocument(data: html, options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever]) {
                plainText = try? doc.nodes(forXPath: "//text()[not(ancestor::head or ancestor::script or ancestor::style)]")
                    .compactMap(\.stringValue).joined(separator: " ")
            }
        }
        if let str = plainText, !str.isEmpty {
            if !representations.contains(where: { $0.uti == "public.utf8-plain-text" }),
               let data = str.data(using: .utf8), data.count <= ClioConstants.maxSingleRepresentationBytes {
                representations.append(ClipRepresentationInput(uti: "public.utf8-plain-text", data: data))
            }
        }

        // Preserve file URL list in representations if readObjects found multiple files
        if !fileURLs.isEmpty && !representations.contains(where: { $0.uti == "public.file-url" }) {
            let joined = fileURLs.map(\.absoluteString).joined(separator: "\n")
            if let data = joined.data(using: .utf8) {
                representations.append(ClipRepresentationInput(uti: "public.file-url", data: data))
            }
        }

        guard !representations.isEmpty else { return }
        let image = ClipboardImage.formats.first { format in snapshot.contains { $0.uti == format.uti } }
        var imageData = snapshot.first { $0.uti == image?.uti }?.data
        let accentHex = AppIconColorExtractor.shared.dominantAccentHex(forBundleID: bundleID)

        let classification = ContentClassifier.classify(
            plainText: plainText,
            hasRTF: preserveRichText && rtf != nil,
            hasHTML: preserveRichText && html != nil,
            hasImage: imageData != nil,
            imageFormat: image?.name,
            fileURLs: fileURLs,
            sourceAccentHex: accentHex
        )

        let policy = settingsProvider().deduplicationPolicy
        var previewMeta = classification.previewMeta
        // 保存复制时的选择，避免以后重新打开卡片台时自动读取这张图片。文件仍按路径粘贴。
        if !captureImages, fileURLs.count == 1, let file = fileURLs.first, ClipboardImage.isImageFile(file.path) {
            previewMeta.fileReferenceOnly = true
        }
        if classification.contentType == .image {
            // 展示复制时的主图大小。仅后台压缩单帧 TIFF，失败或无收益时保留原始数据。
            previewMeta.imageByteSize = imageData.map { Int64($0.count) }
            if image?.uti == "public.tiff", let index = representations.firstIndex(where: { $0.uti == image?.uti }),
               let png = ClipboardImageEncoding.compactPNG(from: representations[index].data) {
                representations[index] = .init(uti: "public.png", data: png)
                imageData = png
                previewMeta.imageFormat = "PNG"
            }
        }

        let contentHash = computeContentHash(
            contentType: classification.contentType,
            plainText: classification.plainText,
            fileURLs: fileURLs,
            imageData: imageData,
            representations: representations
        )

        let payload = NewClipPayload(
            contentHash: contentHash,
            contentType: classification.contentType,
            title: classification.title,
            plainText: classification.plainText,
            sourceBundleID: bundleID,
            sourceAppName: appName,
            previewMeta: previewMeta,
            representations: representations,
            imageDataForThumbnail: classification.contentType == .image ? imageData : nil,
            timestamp: timestamp
        )

        do {
            let result = try storage.upsertClip(payload, policy: policy)
            onClipCaptured?(result)

            if !result.wasDeduplicated {
                if classification.contentType == .image {
                    ocrService?.enqueueOCR(forItemID: result.item.id)
                }
                if !omittedImage, classification.contentType == .link,
                   let urlString = classification.previewMeta.linkURL,
                   let url = URL(string: urlString) {
                    linkService?.enqueueLinkMetadata(for: result.item, url: url)
                }
            }
        } catch {
            // Silently ignore transient write errors in background monitor
        }
    }

    private func computeContentHash(
        contentType: ContentType,
        plainText: String?,
        fileURLs: [URL],
        imageData: Data?,
        representations: [ClipRepresentationInput]
    ) -> String {
        let data: Data?
        switch contentType {
        case .file:
            let canonical = fileURLs.map(\.path).sorted().joined(separator: "\n")
            data = Data(canonical.utf8)
        case .image:
            data = imageData
        default:
            data = plainText.map { Data($0.utf8) }
        }
        return DeduplicationFingerprint.contentHash(type: contentType, data: data ?? representations.first?.data ?? Data())
    }
}
