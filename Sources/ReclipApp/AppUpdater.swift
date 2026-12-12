import AppKit
import ClipCore
import Sparkle

@MainActor
final class AppUpdater: NSObject, SPUUpdaterDelegate {
    private let reminders = UpdateReminders()
    private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil
    )

    func checkOnFirstLaunch() {
        // 系统启动 UUID 不受睡眠、校时或退出后重开的影响。读取失败时仍可手动更新。
        var bytes = [UInt8](repeating: 0, count: MemoryLayout<uuid_string_t>.size)
        var size = bytes.count
        guard Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") != nil,
              sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0,
              let bootID = UUID(uuidString: String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)),
              reminders.beginAutomaticCheck(bootID: bootID.uuidString) else { return }
        controller.updater.checkForUpdatesInBackground()
    }

    func checkManually() {
        controller.checkForUpdates(nil)
    }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice,
                 forUpdate item: SUAppcastItem, state: SPUUserUpdateState) {
        if choice == .skip {
            reminders.ignoredVersion = item.displayVersionString
        }
    }

    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate item: SUAppcastItem,
                 updateCheck: SPUUpdateCheck) throws {
        guard reminders.shouldOffer(version: item.displayVersionString, userInitiated: updateCheck == .updates)
        else { throw CancellationError() }
    }
}
