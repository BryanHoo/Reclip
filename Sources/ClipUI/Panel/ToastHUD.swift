import AppKit

@MainActor
public final class ToastHUD {
    public static let shared = ToastHUD()

    private var panel: NSPanel?

    private init() {}

    public func show(message: String, duration: TimeInterval = 2.4) {
        let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screen else { return }

        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        let textSize = (message as NSString).size(withAttributes: [.font: font])
        let width = min(max(textSize.width + 40, 220), 560)
        let height: CGFloat = 40

        let originX = screen.frame.midX - width / 2
        let originY = screen.visibleFrame.minY + 60
        let frame = NSRect(x: originX, y: originY, width: width, height: height)

        // 每条提示用独立窗口，避免沿用唤醒前的空间，也让上一条的淡出动画只影响旧窗口。
        panel?.orderOut(nil)
        let hudPanel = NSPanel(
            contentRect: frame,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        hudPanel.isFloatingPanel = true
        hudPanel.level = .statusBar
        hudPanel.collectionBehavior = ShelfPanel.spaceBehavior
        hudPanel.isOpaque = false
        hudPanel.backgroundColor = .clear
        hudPanel.hasShadow = true
        hudPanel.ignoresMouseEvents = true
        hudPanel.sharingType = .none
        panel = hudPanel

        let visualEffect = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
        visualEffect.material = .hudWindow
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active
        visualEffect.wantsLayer = true
        visualEffect.layer?.cornerRadius = height / 2
        visualEffect.layer?.masksToBounds = true

        let label = NSTextField(labelWithString: message)
        label.font = font
        label.textColor = .labelColor
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        visualEffect.addSubview(label)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor, constant: -16),
            label.centerYAnchor.constraint(equalTo: visualEffect.centerYAnchor)
        ])

        hudPanel.contentView = visualEffect
        hudPanel.alphaValue = 0
        hudPanel.orderFrontRegardless()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            hudPanel.animator().alphaValue = 1
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak hudPanel] in
            guard let hudPanel, hudPanel.isVisible else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.25
                hudPanel.animator().alphaValue = 0
            }, completionHandler: {
                Task { @MainActor in
                    hudPanel.orderOut(nil)
                    if self.panel === hudPanel { self.panel = nil }
                }
            })
        }
    }
}
