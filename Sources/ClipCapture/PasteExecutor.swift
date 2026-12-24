import AppKit
@preconcurrency import ApplicationServices
import Carbon.HIToolbox
import ClipCore
import Foundation

public final class PasteExecutor: @unchecked Sendable {
    private let storage: any ClipStorageProtocol
    private weak var monitor: PasteboardMonitor?
    public var pasteDelayMilliseconds: Int
    public var moveToTopOnPaste: Bool

    public init(
        storage: any ClipStorageProtocol,
        monitor: PasteboardMonitor?,
        pasteDelayMilliseconds: Int = 70,
        moveToTopOnPaste: Bool = true
    ) {
        self.storage = storage
        self.monitor = monitor
        self.pasteDelayMilliseconds = pasteDelayMilliseconds
        self.moveToTopOnPaste = moveToTopOnPaste
    }

    public static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        if prompt {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        return AXIsProcessTrusted()
    }

    public static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @MainActor
    public func execute(
        item: ClipItem,
        mode: PasteMode,
        simulatePaste: Bool,
        targetApplication: NSRunningApplication?,
        completion: (@MainActor (PasteResult) -> Void)? = nil
    ) {
        let changeCount = NSPasteboard.general.changeCount
        let pasteTarget = simulatePaste ? targetApplication?.bundleIdentifier : nil
        Task { [storage] in
            do {
                let reps = try await Task.detached(priority: .userInitiated) {
                    try Self.prepareRepresentations(item: item, mode: mode, storage: storage, pasteTarget: pasteTarget)
                }.value
                // 加载大文件时，用户可能已复制新内容，不能覆盖新的剪贴板。
                guard NSPasteboard.general.changeCount == changeCount else {
                    completion?(.failed("剪贴板内容已变化"))
                    return
                }
                let writtenCount = try writeToPasteboard(.general, item: item, mode: mode, representations: reps)
                if moveToTopOnPaste {
                    let timestamp = Date().timeIntervalSince1970
                    Task.detached { try? storage.touchItem(id: item.id, at: timestamp) }
                }
                finishPaste(simulatePaste: simulatePaste, writtenCount: writtenCount,
                            targetApplication: targetApplication, completion: completion)
            } catch {
                completion?(.failed(error.localizedDescription))
            }
        }
    }

    @MainActor
    private func finishPaste(simulatePaste: Bool, writtenCount: Int, targetApplication: NSRunningApplication?,
                             completion: (@MainActor (PasteResult) -> Void)?) {
        // 加载期间若用户已切到第三个应用，不再抢回焦点或发送粘贴事件。
        if NSApplication.shared.isActive {
            NSApplication.shared.deactivate()
            if let targetApplication, targetApplication.bundleIdentifier != Bundle.main.bundleIdentifier {
                targetApplication.activate(options: [])
            }
        }

        guard simulatePaste, let targetApplication else {
            completion?(.copiedOnly)
            return
        }

        guard Self.isAccessibilityTrusted(prompt: false) else {
            completion?(.copiedOnlyAccessibilityDenied)
            return
        }

        let delayMs = max(30, min(pasteDelayMilliseconds, 250))
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs)) {
            // Finder 焦点检查也可能耗时，在发送快捷键前再确认实际前台进程。
            let allowed = Self.allowsPaste(in: targetApplication)
            let result = Self.delayedPaste(on: .general, writtenCount: writtenCount,
                                           targetPID: targetApplication.processIdentifier,
                                           frontPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                                           allowPaste: allowed, post: Self.postCommandV)
            completion?(result)
        }
    }

    @MainActor
    static func delayedPaste(on board: NSPasteboard, writtenCount: Int, targetPID: pid_t?,
                             frontPID: pid_t?, allowPaste: Bool = true,
                             post: () -> Bool) -> PasteResult {
        // 等待目标应用恢复焦点期间可能发生新的复制，不能把新内容发送给原目标。
        guard board.changeCount == writtenCount else { return .failed("剪贴板已变化，已取消直贴") }
        guard allowPaste, let targetPID, targetPID > 0, frontPID == targetPID else { return .copiedOnly }
        return post() ? .pasted : .failed("CGEvent 模拟粘贴失败")
    }

    private static func allowsPaste(in app: NSRunningApplication?) -> Bool {
        guard let app, app.bundleIdentifier == "com.apple.finder" else { return true }
        func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
            return value
        }
        func child(_ element: AXUIElement, _ key: String) -> AXUIElement? {
            guard let value = attribute(element, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! AXUIElement)
        }
        // 桌面也属于 Finder。只看焦点元素所属的窗口，不能把后台文件夹误判为目标窗口。
        let finder = AXUIElementCreateApplication(app.processIdentifier)
        guard let focus = child(finder, kAXFocusedUIElementAttribute) else { return false }
        let window = child(focus, kAXWindowAttribute)
        return allowsFinderPaste(role: attribute(focus, kAXRoleAttribute) as? String,
                                 subrole: attribute(focus, kAXSubroleAttribute) as? String,
                                 windowSubrole: window.flatMap { attribute($0, kAXSubroleAttribute) as? String })
    }

    static func allowsFinderPaste(role: String?, subrole: String?, windowSubrole: String?) -> Bool {
        role == kAXTextFieldRole || role == kAXTextAreaRole || role == kAXComboBoxRole
            || subrole == kAXSearchFieldSubrole || windowSubrole == kAXStandardWindowSubrole
    }

    static func prepareRepresentations(item: ClipItem, mode: PasteMode, storage: any ClipStorageProtocol,
                                       pasteTarget: String? = nil) throws -> [ClipRepresentationInput] {
        if mode == .plainText { return [] }
        let fromWeChat = item.sourceBundleID == WeChatImage.bundleID
        var isImage = item.contentType == .image
        let reps: [ClipRepresentation]
        if item.contentType == .file, let paths = item.previewMeta.filePaths, !paths.isEmpty {
            // 旧版把微信图片存为文件。即使临时文件已失效，仍可从历史中取回图片数据。
            guard fromWeChat, WeChatImage.isSingleImage(paths) else { return [] }
            reps = try storage.fetchRepresentations(forItemID: item.id).filter { ClipboardImage.utis.contains($0.uti) }
            if reps.isEmpty { return [] }
            isImage = true
        } else {
            reps = try storage.fetchRepresentations(forItemID: item.id)
        }
        var loaded = try reps.compactMap { rep -> ClipRepresentationInput? in
            guard let data = try storage.loadRepresentationData(rep) else { return nil }
            return ClipRepresentationInput(uti: rep.uti, data: data)
        }
        if loaded.isEmpty && item.plainText == nil { throw CocoaError(.fileReadNoSuchFile) }
        if isImage, let pasteTarget,
           ["com.mitchellh.ghostty", "com.apple.Terminal", "com.googlecode.iterm2"].contains(pasteTarget) {
            return try terminalImage(loaded)
        }
        // 微信通常只提供 TIFF，同时提供 PNG 供网页输入框读取。
        if fromWeChat, loaded.count == 1, loaded[0].uti == "public.tiff",
           let png = NSBitmapImageRep(data: loaded[0].data)?.representation(using: .png, properties: [:]) {
            loaded.insert(.init(uti: "public.png", data: png), at: 0)
        }
        return loaded
    }

    private static func terminalImage(_ representations: [ClipRepresentationInput]) throws -> [ClipRepresentationInput] {
        // 终端通常读取文件 URL 或文本。仅保留原图格式，避免把网页附带的链接或文件名当作命令输入。
        let images = ClipboardImage.formats.compactMap { format in
            representations.first { $0.uti == format.uti && !$0.data.isEmpty }
        }
        guard let image = images.first, let format = ClipboardImage.formats.first(where: { $0.uti == image.uti }) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        // 部分截图只有 TIFF，终端里的工具更常接受 PNG。转换失败时仍提供原始文件。
        let png = format.ext == "tiff"
            ? NSBitmapImageRep(data: image.data)?.representation(using: .png, properties: [:]) : nil
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Reclip-\(UUID()).\(png == nil ? format.ext : "png")")
        try (png ?? image.data).write(to: url, options: .atomic)
        // 命令行程序可能在提交输入后才读取文件，不能在发出粘贴快捷键时立即删除。
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3600) {
            try? FileManager.default.removeItem(at: url)
        }
        return [
            .init(uti: "public.file-url", data: Data(url.absoluteString.utf8)),
            .init(uti: "public.utf8-plain-text", data: Data(url.path.utf8))
        ] + images
    }

    @MainActor
    func writeToPasteboard(_ pb: NSPasteboard, item: ClipItem, mode: PasteMode,
                           representations: [ClipRepresentationInput]) throws -> Int {
        let marker = NSPasteboard.PasteboardType(ClioConstants.internalSourceUTI)
        if mode == .originalFormat, item.contentType == .file, representations.isEmpty,
           let paths = item.previewMeta.filePaths, !paths.isEmpty {
            let urls = paths.map { URL(fileURLWithPath: $0) as NSURL }
            pb.clearContents()
            guard pb.writeObjects(urls) else { throw CocoaError(.fileWriteUnknown) }
            pb.setData(Data([1]), forType: marker)
        } else {
            let prepared = NSPasteboardItem()
            if representations.isEmpty {
                guard prepared.setString(item.plainText ?? item.title, forType: .string) else {
                    throw CocoaError(.fileWriteUnknown)
                }
            } else {
                for rep in representations {
                    guard prepared.setData(rep.data, forType: NSPasteboard.PasteboardType(rep.uti)) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                }
            }
            ClipboardImageEncoding.offerTIFF(on: prepared)
            prepared.setData(Data([1]), forType: marker)
            pb.clearContents()
            guard pb.writeObjects([prepared]) else { throw CocoaError(.fileWriteUnknown) }
        }
        let writtenCount = pb.changeCount
        monitor?.markInternalChangeCount(writtenCount)
        return writtenCount
    }
    /// Maccy-verified HID tap Cmd+V injection (reliable across browsers, Electron, terminals & native inputs).
    private static func postCommandV() -> Bool {
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            return false
        }
        source.localEventsSuppressionInterval = 0.0

        let vKeyCode = CGKeyCode(kVK_ANSI_V)
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: false) else {
            return false
        }

        // Explicitly clean modifier flags to .maskCommand so Shift/Option from Shift+Enter never leak
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand

        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        return true
    }
}
