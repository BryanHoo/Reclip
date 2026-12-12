import AppKit
import ClipCapture
import ClipCore
import ClipEnrichment
import ClipStorage
import ClipUI
import Foundation

@MainActor
final class DependencyContainer {
    let settingsStore: SettingsStore
    let storage: DatabaseManager
    let privacyGuard: PrivacyGuard
    let ocrWorker: VisionOCRWorker
    let linkWorker: LinkMetadataWorker
    let monitor: PasteboardMonitor
    let pasteExecutor: PasteExecutor
    let shelfController: ShelfWindowController
    let settingsWindowController: SettingsWindowController
    let hotKeyManager: GlobalHotKeyManager
    let statusBarController: StatusBarController
    private let updater = AppUpdater()

    private var gcTimer: Timer?
    private var registeredHotKey: HotKeyCombo
    private var activeDeduplicationPolicy: DeduplicationPolicy

    init() throws {
        self.settingsStore = SettingsStore()
        let initialSettings = settingsStore.current
        self.registeredHotKey = initialSettings.toggleShelfHotKey
        self.activeDeduplicationPolicy = initialSettings.deduplicationPolicy

        self.storage = try DatabaseManager()
        self.privacyGuard = PrivacyGuard(ignoredBundleIDs: initialSettings.ignoredBundleIDs)
        self.ocrWorker = VisionOCRWorker(storage: storage, settingsStore: settingsStore)
        self.linkWorker = LinkMetadataWorker(storage: storage, settingsStore: settingsStore)

        self.monitor = PasteboardMonitor(
            storage: storage,
            privacyGuard: privacyGuard,
            ocrService: ocrWorker,
            linkService: linkWorker,
            settingsStore: settingsStore
        )

        self.pasteExecutor = PasteExecutor(
            storage: storage,
            monitor: monitor,
            pasteDelayMilliseconds: initialSettings.pasteDelayMilliseconds,
            moveToTopOnPaste: initialSettings.moveToTopOnPaste
        )

        self.shelfController = ShelfWindowController(
            storage: storage,
            pasteExecutor: pasteExecutor
        )
        self.shelfController.setHideFromScreenCapture(initialSettings.hideFromScreenCapture)
        self.shelfController.showPasteFlipAnimation = initialSettings.showPasteFlipAnimation
        self.shelfController.defaultPasteAction = initialSettings.defaultPasteAction
        self.shelfController.selectFirstOnOpen = initialSettings.selectFirstOnOpen

        let shelf = self.shelfController
        self.settingsWindowController = SettingsWindowController(
            settingsStore: settingsStore,
            storage: storage,
            onCheckForUpdates: updater.checkManually,
            onDataChanged: { [weak shelf] in
                shelf?.reloadIfVisible()
            }
        )

        self.hotKeyManager = GlobalHotKeyManager()

        let settingsWin = self.settingsWindowController
        self.statusBarController = StatusBarController(
            monitor: monitor,
            storage: storage,
            isVisible: initialSettings.showMenuBarIcon,
            onToggleShelf: { [weak shelf] in
                shelf?.toggle()
            },
            onOpenSettings: { [weak settingsWin] in
                settingsWin?.show()
            },
            onHistoryCleared: { [weak shelf] in
                shelf?.reloadIfVisible()
            }
        )

        let guardEngine = self.privacyGuard
        let statusBar = self.statusBarController
        self.shelfController.onOpenSettings = { [weak settingsWin] in
            settingsWin?.show()
        }
        self.shelfController.isMonitoringPaused = {
            guardEngine.isPaused
        }
        self.shelfController.onTogglePause = { [weak statusBar] in
            statusBar?.togglePause()
        }

        // Live refresh shelf when clipboard, OCR, or link metadata updates
        self.monitor.onClipCaptured = { [weak shelf] _ in
            Task { @MainActor in
                shelf?.reloadIfVisible()
            }
        }
        self.ocrWorker.onOCRCompleted = { [weak shelf] id, _ in
            Task { @MainActor in
                shelf?.refreshMetadataIfVisible(itemID: id)
            }
        }
        self.linkWorker.onMetadataUpdated = { [weak shelf] id in
            Task { @MainActor in
                shelf?.refreshMetadataIfVisible(itemID: id)
            }
        }

        // Propagate live settings changes to services
        let executor = self.pasteExecutor
        let storageRef = self.storage
        self.settingsStore.onChange = { [weak self, weak shelf] updated in
            guardEngine.setIgnoredBundleIDs(updated.ignoredBundleIDs)
            executor.pasteDelayMilliseconds = updated.pasteDelayMilliseconds
            executor.moveToTopOnPaste = updated.moveToTopOnPaste
            let newHotKey = updated.toggleShelfHotKey
            let newDedupPolicy = updated.deduplicationPolicy
            Task { @MainActor in
                shelf?.setHideFromScreenCapture(updated.hideFromScreenCapture)
                shelf?.showPasteFlipAnimation = updated.showPasteFlipAnimation
                shelf?.defaultPasteAction = updated.defaultPasteAction
                shelf?.selectFirstOnOpen = updated.selectFirstOnOpen
                guard let self else { return }
                self.statusBarController.setVisible(self.settingsStore.current.showMenuBarIcon)
                if self.activeDeduplicationPolicy != newDedupPolicy {
                    self.activeDeduplicationPolicy = newDedupPolicy
                    DispatchQueue.global(qos: .utility).async {
                        try? storageRef.rebuildDedupKeys(policy: newDedupPolicy)
                    }
                }
                guard self.registeredHotKey != newHotKey else { return }
                self.registeredHotKey = newHotKey
                _ = self.hotKeyManager.register(
                    keyCode: newHotKey.keyCode,
                    modifiers: newHotKey.carbonModifiers
                ) { [weak shelf] in
                    shelf?.toggle()
                }
            }
        }
    }

    func startServices() {
        monitor.start()

        let shelf = shelfController
        let initialHotKey = settingsStore.current.toggleShelfHotKey
        _ = hotKeyManager.register(
            keyCode: initialHotKey.keyCode,
            modifiers: initialHotKey.carbonModifiers
        ) { [weak shelf] in
            shelf?.toggle()
        }

        let storageRef = self.storage
        let initialDedupPolicy = settingsStore.current.deduplicationPolicy
        DispatchQueue.global(qos: .background).async {
            try? storageRef.rebuildDedupKeys(policy: initialDedupPolicy)
        }

        runRetentionGC()
        gcTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.runRetentionGC()
            }
        }
        gcTimer?.tolerance = 180
        updater.checkOnFirstLaunch()
    }

    func stopServices() {
        gcTimer?.invalidate()
        gcTimer = nil
        monitor.stop()
        hotKeyManager.unregister()
    }

    private func runRetentionGC() {
        let storage = self.storage
        let policy = self.settingsStore.current.retentionPolicy
        DispatchQueue.global(qos: .background).async {
            _ = try? storage.runGarbageCollection(policy: policy, now: Date().timeIntervalSince1970)
        }
    }
}
