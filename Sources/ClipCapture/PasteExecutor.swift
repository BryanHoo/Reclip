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
        Task { [storage] in
            do {
                let reps = try await Task.detached(priority: .userInitiated) {
                    try Self.prepareRepresentations(item: item, mode: mode, storage: storage)
                }.value
                // 加载大文件时，用户可能已复制新内容，不能覆盖新的剪贴板。
                guard NSPasteboard.general.changeCount == changeCount else {
                    completion?(.failed("剪贴板内容已变化"))
                    return
                }
                let writtenCount = try writeToPasteboard(item: item, mode: mode, representations: reps)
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
        // Release app activation immediately so the target app regains keyboard focus cleanly
        if NSApplication.shared.isActive {
            NSApplication.shared.deactivate()
        }
        if let targetApplication,
           targetApplication.bundleIdentifier != Bundle.main.bundleIdentifier {
            targetApplication.activate(options: [])
        }

        guard simulatePaste else {
            completion?(.copiedOnly)
            return
        }

        guard Self.isAccessibilityTrusted(prompt: false) else {
            completion?(.copiedOnlyAccessibilityDenied)
            return
        }

        let delayMs = max(30, min(pasteDelayMilliseconds, 250))
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs)) {
            let result = Self.delayedPaste(on: .general, writtenCount: writtenCount, post: Self.postCommandV)
            completion?(result)
        }
    }

    @MainActor
    static func delayedPaste(on board: NSPasteboard, writtenCount: Int, post: () -> Bool) -> PasteResult {
        // 等待目标应用恢复焦点期间可能发生新的复制，不能把新内容发送给原目标。
        guard board.changeCount == writtenCount else { return .failed("剪贴板已变化，已取消直贴") }
        return post() ? .pasted : .failed("CGEvent 模拟粘贴失败")
    }

    static func prepareRepresentations(item: ClipItem, mode: PasteMode,
                                       storage: any ClipStorageProtocol) throws -> [ClipRepresentationInput] {
        if mode == .plainText || (item.contentType == .file && item.previewMeta.filePaths?.isEmpty == false) {
            return []
        }
        let reps = try storage.fetchRepresentations(forItemID: item.id)
        let loaded = try reps.compactMap { rep -> ClipRepresentationInput? in
            guard let data = try storage.loadRepresentationData(rep) else { return nil }
            return ClipRepresentationInput(uti: rep.uti, data: data)
        }
        if loaded.isEmpty && item.plainText == nil { throw CocoaError(.fileReadNoSuchFile) }
        return loaded
    }

    @MainActor
    private func writeToPasteboard(item: ClipItem, mode: PasteMode, representations: [ClipRepresentationInput]) throws -> Int {
        let pb = NSPasteboard.general
        let marker = NSPasteboard.PasteboardType(ClioConstants.internalSourceUTI)
        if mode == .originalFormat, item.contentType == .file, let paths = item.previewMeta.filePaths, !paths.isEmpty {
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
