import Carbon.HIToolbox
import ClipCore
import Foundation
import os

@MainActor
public final class GlobalHotKeyManager {
    private static let logger = Logger(subsystem: ClioConstants.bundleIdentifier, category: "HotKey")
    nonisolated(unsafe) private var hotKeyRef: EventHotKeyRef?
    nonisolated(unsafe) private var eventHandlerRef: EventHandlerRef?
    private var onTrigger: (@MainActor () -> Void)?

    private static let signature: OSType = 0x5053544C // 'PSTL'
    private static let hotKeyID: UInt32 = 1

    public init() {}

    deinit {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
        }
    }

    /// Registers a global hotkey via Carbon RegisterEventHotKey (works without Accessibility permission).
    /// Default: Shift + Command + V (`kVK_ANSI_V`, `cmdKey | shiftKey`).
    @discardableResult
    public func register(
        keyCode: UInt32 = UInt32(kVK_ANSI_V),
        modifiers: UInt32 = UInt32(cmdKey | shiftKey),
        handler: @escaping @MainActor () -> Void
    ) -> Bool {
        unregister()

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let userData = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData -> OSStatus in
                guard let userData, let eventRef else { return noErr }
                var incomingID = EventHotKeyID()
                let status = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &incomingID
                )
                guard status == noErr,
                      incomingID.signature == GlobalHotKeyManager.signature,
                      incomingID.id == GlobalHotKeyManager.hotKeyID else {
                    return noErr
                }

                let manager = Unmanaged<GlobalHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in
                    manager.onTrigger?()
                }
                return noErr
            },
            1,
            &eventSpec,
            userData,
            &eventHandlerRef
        )

        guard installStatus == noErr else {
            Self.logger.error("InstallEventHandler 失败，OSStatus \(installStatus)")
            return false
        }

        let hkID = EventHotKeyID(signature: Self.signature, id: Self.hotKeyID)
        let regStatus = RegisterEventHotKey(
            keyCode,
            modifiers,
            hkID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        guard regStatus == noErr else {
            Self.logger.error("RegisterEventHotKey 失败，keyCode \(keyCode)，modifiers \(modifiers)，OSStatus \(regStatus)")
            // 注册失败时一并移除事件处理器，避免继续拦截其他热键。
            unregister()
            return false
        }
        onTrigger = handler
        return true
    }

    public func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
        self.onTrigger = nil
    }
}
