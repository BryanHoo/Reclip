import Foundation

public struct UpdateReminders {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func beginAutomaticCheck(bootID: String) -> Bool {
        let key = "com.reclip.updates.lastBoot"
        guard defaults.string(forKey: key) != bootID else { return false }
        defaults.set(bootID, forKey: key)
        return true
    }

    // 手动检查会清空 Sparkle 自带的跳过记录，但查看版本不代表撤销忽略。
    public var ignoredVersion: String? {
        get { defaults.string(forKey: "com.reclip.updates.ignoredVersion") }
        nonmutating set { defaults.set(newValue, forKey: "com.reclip.updates.ignoredVersion") }
    }

    public func shouldOffer(version: String, userInitiated: Bool) -> Bool {
        userInitiated || ignoredVersion != version
    }
}
