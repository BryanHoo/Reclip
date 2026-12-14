import AppKit
import ClipCore
import ClipStorage
import Foundation
import os

enum WeChatImage {
    static let bundleID = "com.tencent.xinWeChat"

    static func isSingleImage(_ paths: [String]) -> Bool {
        paths.count == 1 && ClipboardImage.isImageFile(paths[0])
    }
}

public final class PasteboardMonitor: @unchecked Sendable {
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

    private let pollQueue = DispatchQueue(label: "com.clio.pasteboard.poll", qos: .utility)
    private let ingestQueue = DispatchQueue(label: "com.clio.pasteboard.ingest", qos: .utility, autoreleaseFrequency: .workItem)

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
            && !(settings.captureImages && rawTypes.contains(where: ClipboardImage.utis.contains)) {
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
                        preserveRichText: settings.preserveRichText, fileURLs: snapshot.fileURLs,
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
            let hasWeChatImage = bundleID == WeChatImage.bundleID && rawTypes.contains(where: ClipboardImage.utis.contains)
            guard settings.captureFiles || (hasWeChatImage && settings.captureImages) else { return nil }
            fileURLs = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
            imageOnly = hasWeChatImage && WeChatImage.isSingleImage(fileURLs.map(\.path))
            guard imageOnly ? settings.captureImages : settings.captureFiles else { return nil }
        }

        for allowedType in Self.allowedUTIs {
            guard rawTypes.contains(allowedType.rawValue) else { continue }
            let uti = allowedType.rawValue
            let isImage = ClipboardImage.utis.contains(uti)
            if imageOnly && !isImage { continue }
            if !settings.captureImages && isImage { continue }
            if !settings.preserveRichText && (uti == "public.rtf" || uti == "public.html")
                && representations.first?.uti == "public.utf8-plain-text" { continue }
            guard let data = pb.data(forType: allowedType), !data.isEmpty else { continue }
            guard data.count <= ClioConstants.maxSingleRepresentationBytes else { continue }

            representations.append(ClipRepresentationInput(uti: uti, data: data))
        }

        if imageOnly {
            // 图片过大或读取失败时，只有开启文件记录才保留原文件引用。
            if representations.isEmpty { return settings.captureFiles ? ([], nil, fileURLs) : nil }
            return (representations, nil, [])
        }
        let fallback = rawTypes.contains("public.utf8-plain-text") ? nil : pb.string(forType: .string)
        return (representations, fallback, fileURLs)
    }

    private func ingest(snapshot: [ClipRepresentationInput], fallback: String?, preserveRichText: Bool,
                        fileURLs: [URL], bundleID: String?, appName: String?, timestamp: TimeInterval) {
        var representations = snapshot
        let rtf = snapshot.first { $0.uti == "public.rtf" }?.data
        let html = snapshot.first { $0.uti == "public.html" }?.data
        var plainText = snapshot.first { $0.uti == "public.utf8-plain-text" }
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
        let imageData = snapshot.first { $0.uti == image?.uti }?.data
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
        let previewMeta = classification.previewMeta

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
                if classification.contentType == .link,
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
