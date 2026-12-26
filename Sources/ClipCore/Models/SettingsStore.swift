import Foundation
import os

public final class SettingsStore: @unchecked Sendable {
    // 旧版与 Clio 共用偏好域，无法确认设置归属。新域没有本项目的设置时只用默认值。
    private static let defaultsKey = "com.reclip.settings.v1"

    private let defaults: UserDefaults
    private let lock = OSAllocatedUnfairLock(initialState: ClioSettings())
    public var onChange: (@Sendable (ClioSettings) -> Void)?

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode(ClioSettings.self, from: data) {
            lock.withLock { $0 = decoded }
        }
    }

    public var current: ClioSettings {
        lock.withLock { $0 }
    }

    public func update(_ transform: @Sendable (inout ClioSettings) -> Void) {
        let updated = lock.withLock { s -> ClioSettings in
            transform(&s)
            return s
        }
        if let data = try? JSONEncoder().encode(updated) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
        onChange?(updated)
    }

    public func resetIgnoredBundleIDs() {
        update { $0.ignoredBundleIDs = ClioSettings.defaultIgnoredBundleIDs }
    }
}
