import Foundation

public struct RetentionPolicy: Codable, Sendable, Equatable {
    /// Maximum number of non-pinned history items to retain. `nil` means unlimited.
    public var maxItemCount: Int?
    /// Maximum age in days for non-pinned history items. `nil` means keep forever.
    public var maxAgeDays: Int?
    /// 未加入看板的历史条目内容总字节数上限，nil 表示不限。
    public var maxStorageBytes: Int64?

    public init(maxItemCount: Int? = 1000, maxAgeDays: Int? = 30, maxStorageBytes: Int64? = 500_000_000) {
        self.maxItemCount = maxItemCount
        self.maxAgeDays = maxAgeDays
        self.maxStorageBytes = maxStorageBytes
    }

    public static let `default` = RetentionPolicy()

    private enum CodingKeys: CodingKey {
        case maxItemCount, maxAgeDays, maxStorageBytes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        maxItemCount = try c.decodeIfPresent(Int.self, forKey: .maxItemCount)
        maxAgeDays = try c.decodeIfPresent(Int.self, forKey: .maxAgeDays)
        // 旧配置缺少容量字段时采用默认值，显式保存的 null 则表示用户选择了无上限。
        maxStorageBytes = c.contains(.maxStorageBytes)
            ? try c.decodeIfPresent(Int64.self, forKey: .maxStorageBytes)
            : Self.default.maxStorageBytes
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(maxItemCount, forKey: .maxItemCount)
        try c.encodeIfPresent(maxAgeDays, forKey: .maxAgeDays)
        try c.encode(maxStorageBytes, forKey: .maxStorageBytes)
    }
}

public enum PauseDuration: Sendable, Equatable {
    case fifteenMinutes
    case oneHour
    case untilResumed

    public var timeInterval: TimeInterval? {
        switch self {
        case .fifteenMinutes: return 15 * 60
        case .oneHour: return 60 * 60
        case .untilResumed: return nil
        }
    }
}

public struct HotKeyCombo: Codable, Sendable, Equatable {
    public var keyCode: UInt32
    /// Carbon modifier mask (cmdKey=0x0100, shiftKey=0x0200, optionKey=0x0800, controlKey=0x1000)
    public var carbonModifiers: UInt32

    public static let cmdMask: UInt32 = 0x0100
    public static let shiftMask: UInt32 = 0x0200
    public static let optionMask: UInt32 = 0x0800
    public static let controlMask: UInt32 = 0x1000

    /// Default: Shift + Command + V (kVK_ANSI_V = 9)
    public static let defaultToggleShelf = HotKeyCombo(
        keyCode: 9,
        carbonModifiers: cmdMask | shiftMask
    )

    public init(keyCode: UInt32, carbonModifiers: UInt32) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
    }

    public var keyCapTokens: [String] {
        var tokens: [String] = []
        if carbonModifiers & Self.controlMask != 0 { tokens.append("⌃") }
        if carbonModifiers & Self.optionMask != 0 { tokens.append("⌥") }
        if carbonModifiers & Self.shiftMask != 0 { tokens.append("⇧") }
        if carbonModifiers & Self.cmdMask != 0 { tokens.append("⌘") }
        tokens.append(Self.keyLabel(for: keyCode))
        return tokens
    }

    public var displayString: String {
        keyCapTokens.joined()
    }

    public static func keyLabel(for keyCode: UInt32) -> String {
        switch keyCode {
        case 0: return "A"
        case 1: return "S"
        case 2: return "D"
        case 3: return "F"
        case 4: return "H"
        case 5: return "G"
        case 6: return "Z"
        case 7: return "X"
        case 8: return "C"
        case 9: return "V"
        case 11: return "B"
        case 12: return "Q"
        case 13: return "W"
        case 14: return "E"
        case 15: return "R"
        case 16: return "Y"
        case 17: return "T"
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 21: return "4"
        case 22: return "6"
        case 23: return "5"
        case 24: return "="
        case 25: return "9"
        case 26: return "7"
        case 27: return "-"
        case 28: return "8"
        case 29: return "0"
        case 30: return "]"
        case 31: return "O"
        case 32: return "U"
        case 33: return "["
        case 34: return "I"
        case 35: return "P"
        case 36: return "↩"
        case 37: return "L"
        case 38: return "J"
        case 39: return "'"
        case 40: return "K"
        case 41: return ";"
        case 42: return "\\"
        case 43: return ","
        case 44: return "/"
        case 45: return "N"
        case 46: return "M"
        case 47: return "."
        case 48: return "⇥"
        case 49: return "Space"
        case 50: return "`"
        case 51: return "⌫"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 99: return "F3"
        case 100: return "F8"
        case 101: return "F9"
        case 103: return "F11"
        case 109: return "F10"
        case 111: return "F12"
        case 118: return "F4"
        case 120: return "F2"
        case 122: return "F1"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        default: return "#\(keyCode)"
        }
    }
}

public enum DefaultPasteAction: String, Codable, Sendable {
    case originalFormat, plainText, copyOnly

    public func mode(for item: ClipItem) -> PasteMode {
        // 图片和文件没有可替代原件的文本；不能把标题或路径当作默认粘贴内容。
        guard self == .plainText, item.contentType != .image, item.contentType != .file,
              item.plainText != nil else { return .originalFormat }
        return .plainText
    }
}

public struct ClioSettings: Codable, Sendable, Equatable {
    public var ignoredBundleIDs: Set<String>
    public var retentionPolicy: RetentionPolicy
    public var deduplicationPolicy: DeduplicationPolicy
    public var enableOCR: Bool
    public var captureImages: Bool
    public var captureFiles: Bool
    public var preserveRichText: Bool
    public var blockLocalLinkPreviews: Bool
    public var defaultPasteAction: DefaultPasteAction
    public var selectFirstOnOpen: Bool
    public var wrapTextPreviews: Bool
    public var fetchLinkFavicons: Bool
    public var fetchLinkThumbnails: Bool
    public var moveToTopOnPaste: Bool
    public var showPasteFlipAnimation: Bool
    public var pasteDelayMilliseconds: Int
    public var hideFromScreenCapture: Bool
    public var showMenuBarIcon: Bool
    public var toggleShelfHotKey: HotKeyCombo

    public static let defaultIgnoredBundleIDs: Set<String> = [
        "com.apple.keychainaccess",
        "com.apple.Passwords",
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.agilebits.onepassword-osx",
        "com.bitwarden.desktop",
        "com.lastpass.LastPass",
        "com.dashlane.Dashlane",
        "org.keepassxc.keepassxc"
    ]

    public init(
        ignoredBundleIDs: Set<String> = ClioSettings.defaultIgnoredBundleIDs,
        retentionPolicy: RetentionPolicy = .default,
        deduplicationPolicy: DeduplicationPolicy = .default,
        enableOCR: Bool = true,
        captureImages: Bool = true,
        captureFiles: Bool = true,
        preserveRichText: Bool = true,
        blockLocalLinkPreviews: Bool = true,
        defaultPasteAction: DefaultPasteAction = .originalFormat,
        selectFirstOnOpen: Bool = false,
        wrapTextPreviews: Bool = true,
        fetchLinkFavicons: Bool = false,
        fetchLinkThumbnails: Bool = false,
        moveToTopOnPaste: Bool = true,
        showPasteFlipAnimation: Bool = true,
        pasteDelayMilliseconds: Int = 70,
        hideFromScreenCapture: Bool = true,
        showMenuBarIcon: Bool = true,
        toggleShelfHotKey: HotKeyCombo = .defaultToggleShelf
    ) {
        self.ignoredBundleIDs = ignoredBundleIDs
        self.retentionPolicy = retentionPolicy
        self.deduplicationPolicy = deduplicationPolicy
        self.enableOCR = enableOCR
        self.captureImages = captureImages
        self.captureFiles = captureFiles
        self.preserveRichText = preserveRichText
        self.blockLocalLinkPreviews = blockLocalLinkPreviews
        self.defaultPasteAction = defaultPasteAction
        self.selectFirstOnOpen = selectFirstOnOpen
        self.wrapTextPreviews = wrapTextPreviews
        self.fetchLinkFavicons = fetchLinkFavicons
        self.fetchLinkThumbnails = fetchLinkThumbnails
        self.moveToTopOnPaste = moveToTopOnPaste
        self.showPasteFlipAnimation = showPasteFlipAnimation
        self.pasteDelayMilliseconds = pasteDelayMilliseconds
        self.hideFromScreenCapture = hideFromScreenCapture
        self.showMenuBarIcon = showMenuBarIcon
        self.toggleShelfHotKey = toggleShelfHotKey
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ignoredBundleIDs = try c.decodeIfPresent(Set<String>.self, forKey: .ignoredBundleIDs) ?? Self.defaultIgnoredBundleIDs
        self.retentionPolicy = try c.decodeIfPresent(RetentionPolicy.self, forKey: .retentionPolicy) ?? .default
        self.deduplicationPolicy = try c.decodeIfPresent(DeduplicationPolicy.self, forKey: .deduplicationPolicy) ?? .default
        self.enableOCR = try c.decodeIfPresent(Bool.self, forKey: .enableOCR) ?? true
        self.captureImages = try c.decodeIfPresent(Bool.self, forKey: .captureImages) ?? true
        self.captureFiles = try c.decodeIfPresent(Bool.self, forKey: .captureFiles) ?? true
        self.preserveRichText = try c.decodeIfPresent(Bool.self, forKey: .preserveRichText) ?? true
        self.blockLocalLinkPreviews = try c.decodeIfPresent(Bool.self, forKey: .blockLocalLinkPreviews) ?? true
        self.defaultPasteAction = try c.decodeIfPresent(DefaultPasteAction.self, forKey: .defaultPasteAction) ?? .originalFormat
        self.selectFirstOnOpen = try c.decodeIfPresent(Bool.self, forKey: .selectFirstOnOpen) ?? false
        self.wrapTextPreviews = try c.decodeIfPresent(Bool.self, forKey: .wrapTextPreviews) ?? true
        // 仅沿用已保存的选项，旧配置缺少字段时也不主动访问剪贴板里的网址。
        self.fetchLinkFavicons = try c.decodeIfPresent(Bool.self, forKey: .fetchLinkFavicons) ?? false
        self.fetchLinkThumbnails = try c.decodeIfPresent(Bool.self, forKey: .fetchLinkThumbnails) ?? false
        self.moveToTopOnPaste = try c.decodeIfPresent(Bool.self, forKey: .moveToTopOnPaste) ?? true
        self.showPasteFlipAnimation = try c.decodeIfPresent(Bool.self, forKey: .showPasteFlipAnimation) ?? true
        self.pasteDelayMilliseconds = try c.decodeIfPresent(Int.self, forKey: .pasteDelayMilliseconds) ?? 70
        self.hideFromScreenCapture = try c.decodeIfPresent(Bool.self, forKey: .hideFromScreenCapture) ?? true
        self.showMenuBarIcon = try c.decodeIfPresent(Bool.self, forKey: .showMenuBarIcon) ?? true
        self.toggleShelfHotKey = try c.decodeIfPresent(HotKeyCombo.self, forKey: .toggleShelfHotKey) ?? .defaultToggleShelf
    }
}

public enum ClioConstants {
    public static let internalSourceUTI = "com.reclip.internal.source"
    public static let appName = "Reclip"
    public static let bundleIdentifier = "com.reclip.app"
    public static let inlineDataThresholdBytes = 64 * 1024 // 64 KB
    public static let maxSingleRepresentationBytes = 50 * 1024 * 1024 // 50 MB
    public static let thumbnailMaxPixelSize = 480
    public static let pollIntervalMilliseconds = 250
}
