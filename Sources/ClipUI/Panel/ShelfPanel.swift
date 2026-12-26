import AppKit

public final class ShelfPanel: NSPanel {
    // 卡片台和提示浮窗都只跟随当前空间，允许出现在其他应用的全屏窗口之上。
    static let spaceBehavior: NSWindow.CollectionBehavior = [
        .moveToActiveSpace, .canJoinAllApplications, .fullScreenAuxiliary, .transient, .ignoresCycle
    ]

    public var onKeyDown: ((NSEvent) -> Bool)?
    public var onFlagsChanged: ((NSEvent.ModifierFlags) -> Void)?

    private var lastHandledKeyTimestamp: TimeInterval = -1

    public init(contentRect: NSRect, sharingType: NSWindow.SharingType = .none) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        applySpaceConfiguration()
        // 显隐由 ShelfWindowController 动画控制，直贴前 orderOut 需立即生效。
        animationBehavior = .none
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isMovable = false
        isReleasedWhenClosed = false
        self.sharingType = sharingType
    }

    func applySpaceConfiguration() {
        level = .statusBar
        collectionBehavior = Self.spaceBehavior
    }

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    public override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            if event.timestamp != lastHandledKeyTimestamp,
               let onKeyDown, onKeyDown(event) {
                lastHandledKeyTimestamp = event.timestamp
                return
            }
        } else if event.type == .flagsChanged {
            onFlagsChanged?(event.modifierFlags.intersection(.deviceIndependentFlagsMask))
        }
        super.sendEvent(event)
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, event.timestamp != lastHandledKeyTimestamp {
            if let onKeyDown, onKeyDown(event) {
                lastHandledKeyTimestamp = event.timestamp
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    public override func keyDown(with event: NSEvent) {
        if event.timestamp != lastHandledKeyTimestamp,
           let onKeyDown, onKeyDown(event) {
            lastHandledKeyTimestamp = event.timestamp
            return
        }
        super.keyDown(with: event)
    }
}
