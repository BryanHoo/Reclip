import Foundation

public struct ShelfKeyModifiers: OptionSet, Sendable, Equatable {
    public let rawValue: UInt

    public init(rawValue: UInt) {
        self.rawValue = rawValue
    }

    public static let command = ShelfKeyModifiers(rawValue: 1 << 0)
    public static let shift   = ShelfKeyModifiers(rawValue: 1 << 1)
    public static let option  = ShelfKeyModifiers(rawValue: 1 << 2)
    public static let control = ShelfKeyModifiers(rawValue: 1 << 3)
}

public struct ShelfKeyContext: Sendable, Equatable {
    public let isQuickLookVisible: Bool
    public let isSearchExpanded: Bool
    public let isSearchFocused: Bool
    public let hasSearchQuery: Bool
    public let hasMarkedText: Bool

    public init(
        isQuickLookVisible: Bool = false,
        isSearchExpanded: Bool = false,
        isSearchFocused: Bool = false,
        hasSearchQuery: Bool = false,
        hasMarkedText: Bool = false
    ) {
        self.isQuickLookVisible = isQuickLookVisible
        self.isSearchExpanded = isSearchExpanded
        self.isSearchFocused = isSearchFocused
        self.hasSearchQuery = hasSearchQuery
        self.hasMarkedText = hasMarkedText
    }
}

public enum ShelfKeyAction: Sendable, Equatable {
    case closeQuickLook
    case collapseAndClearSearch
    case hidePanel
    case openSettings
    case expandAndFocusSearch(initialText: String?)
    case unfocusSearchToCards
    case toggleQuickLook
    case moveSelection(delta: Int)
    case jumpToStart
    case jumpToEnd
    case pasteSelected(mode: PasteMode, simulatePaste: Bool)
    case pasteAtIndex(index: Int, mode: PasteMode)
    case switchPinboard(delta: Int)
    case deleteSelected
    case passToResponder
}

/// Pure, platform-independent keyboard shortcut router for ShelfPanel.
public enum ShelfKeyRouter {
    // Carbon virtual key codes
    public static let kVK_A = 0x00
    public static let kVK_F = 0x03
    public static let kVK_C = 0x08
    public static let kVK_E = 0x0E
    public static let kVK_1 = 0x12
    public static let kVK_2 = 0x13
    public static let kVK_3 = 0x14
    public static let kVK_4 = 0x15
    public static let kVK_5 = 0x17
    public static let kVK_6 = 0x16
    public static let kVK_7 = 0x1A
    public static let kVK_8 = 0x1C
    public static let kVK_9 = 0x19
    public static let kVK_RightBracket = 0x1E
    public static let kVK_LeftBracket  = 0x21
    public static let kVK_Return       = 0x24
    public static let kVK_Comma        = 0x2B
    public static let kVK_Tab          = 0x30
    public static let kVK_Space        = 0x31
    public static let kVK_Delete       = 0x33
    public static let kVK_Escape       = 0x35
    public static let kVK_KeypadEnter  = 0x4C
    public static let kVK_Home         = 0x73
    public static let kVK_ForwardDel   = 0x75
    public static let kVK_End          = 0x77
    public static let kVK_LeftArrow    = 0x7B
    public static let kVK_RightArrow   = 0x7C
    public static let kVK_DownArrow    = 0x7D

    public static func route(
        keyCode: Int,
        modifiers: ShelfKeyModifiers,
        characters: String?,
        context: ShelfKeyContext
    ) -> ShelfKeyAction {
        // 1. Esc: Quick Look -> Search -> Hide Panel
        if keyCode == kVK_Escape {
            if context.isQuickLookVisible {
                return .closeQuickLook
            }
            if context.isSearchExpanded || context.hasSearchQuery || context.isSearchFocused {
                return .collapseAndClearSearch
            }
            return .hidePanel
        }

        // 2. 卡片区和搜索框共用的快捷键，需在搜索框接管输入前处理。
        if modifiers == .command && keyCode == kVK_Comma {
            return .openSettings
        }
        if modifiers == .command && keyCode == kVK_F {
            return .expandAndFocusSearch(initialText: nil)
        }

        // 3. Cmd+[ / Cmd+] / Cmd+Shift+[ / Cmd+Shift+] / Ctrl+Tab / Shift+Ctrl+Tab -> switch Pinboard tabs
        if (modifiers == .command || modifiers == [.command, .shift]) && (keyCode == kVK_LeftBracket || keyCode == kVK_RightBracket) {
            return .switchPinboard(delta: keyCode == kVK_LeftBracket ? -1 : 1)
        }
        if keyCode == kVK_Tab && modifiers.contains(.control) && !modifiers.contains(.command) && !modifiers.contains(.option) {
            return .switchPinboard(delta: modifiers.contains(.shift) ? -1 : 1)
        }

        // 4. Cmd+1..9 / Shift+Cmd+1..9 -> direct paste
        if modifiers.contains(.command),
           !modifiers.contains(.control),
           !modifiers.contains(.option),
           let idx = digitKeys.firstIndex(of: keyCode) {
            let mode: PasteMode = modifiers.contains(.shift) ? .plainText : .originalFormat
            return .pasteAtIndex(index: idx, mode: mode)
        }

        // 5. Jump to start / end:
        //    Cmd+Left / Home, Cmd+Right / End,
        //    Ctrl+A / Cmd+A (when not editing search), Ctrl+E / Cmd+E (when not editing search)
        if keyCode == kVK_Home || (modifiers == .command && keyCode == kVK_LeftArrow) {
            return .jumpToStart
        }
        if keyCode == kVK_End || (modifiers == .command && keyCode == kVK_RightArrow) {
            return .jumpToEnd
        }
        if (modifiers == .control || modifiers == .command) && keyCode == kVK_A {
            return context.isSearchFocused ? .passToResponder : .jumpToStart
        }
        if (modifiers == .control || modifiers == .command) && keyCode == kVK_E {
            return context.isSearchFocused ? .passToResponder : .jumpToEnd
        }

        // 输入法组字时把回车交给候选框。其余情况下搜索框和卡片共用相同的粘贴规则。
        if context.isSearchFocused && context.hasMarkedText { return .passToResponder }
        if keyCode == kVK_Return || keyCode == kVK_KeypadEnter {
            let mode: PasteMode = modifiers.contains(.shift) ? .plainText : .originalFormat
            return .pasteSelected(mode: mode, simulatePaste: true)
        }
        if context.isSearchFocused {
            return keyCode == kVK_DownArrow && modifiers.isEmpty ? .unfocusSearchToCards : .passToResponder
        }

        if keyCode == kVK_Space && modifiers.isEmpty { return .toggleQuickLook }

        if keyCode == kVK_LeftArrow && modifiers.isEmpty {
            return .moveSelection(delta: -1)
        }
        if keyCode == kVK_RightArrow && modifiers.isEmpty {
            return .moveSelection(delta: 1)
        }

        if modifiers == .command && keyCode == kVK_C {
            return .pasteSelected(mode: .originalFormat, simulatePaste: false)
        }

        if (keyCode == kVK_Delete || keyCode == kVK_ForwardDel) && (modifiers.isEmpty || modifiers == .command) {
            return .deleteSelected
        }

        // Direct type-to-search for printable characters without Cmd/Ctrl
        if !modifiers.contains(.command) && !modifiers.contains(.control),
           let chars = characters, !chars.isEmpty,
           chars.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && $0.value < 0xF700 }) {
            return .expandAndFocusSearch(initialText: chars)
        }

        return .passToResponder
    }

    private static let digitKeys = [kVK_1, kVK_2, kVK_3, kVK_4, kVK_5, kVK_6, kVK_7, kVK_8, kVK_9]
}
