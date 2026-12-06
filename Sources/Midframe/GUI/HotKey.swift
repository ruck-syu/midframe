import AppKit
import Carbon.HIToolbox

enum KeyShortcutRejection: Error, Equatable {
    case cancelled
    case missingModifier
    case reserved
    case unsupported

    var message: String {
        switch self {
        case .cancelled: return ""
        case .missingModifier: return "Use ⌃ or ⌘ with a key"
        case .reserved: return "Reserved by macOS"
        case .unsupported: return "Key not supported"
        }
    }
}

struct KeyShortcut: Codable, Equatable, Hashable {
    let keyCode: UInt32
    let carbonModifiers: UInt32

    static let defaultStartStop = KeyShortcut(keyCode: UInt32(kVK_ANSI_F), carbonModifiers: UInt32(controlKey | optionKey))
    static let defaultToggleHUD = KeyShortcut(keyCode: UInt32(kVK_ANSI_H), carbonModifiers: UInt32(controlKey | optionKey))

    var displayString: String {
        let modifiers = Self.modifiers
            .filter { carbonModifiers & $0.carbon != 0 }
            .map(\.glyph)
            .joined()
        return modifiers + (keyLabel?.display ?? "Key \(keyCode)")
    }

    var cocoaKeyEquivalent: String { keyLabel?.equivalent ?? "" }

    var cocoaModifierMask: NSEvent.ModifierFlags {
        Self.modifiers.reduce(into: []) { flags, modifier in
            if carbonModifiers & modifier.carbon != 0 { flags.insert(modifier.cocoa) }
        }
    }

    private static let modifiers: [(carbon: UInt32, cocoa: NSEvent.ModifierFlags, glyph: String)] = [
        (UInt32(controlKey), .control, "⌃"),
        (UInt32(optionKey), .option, "⌥"),
        (UInt32(shiftKey), .shift, "⇧"),
        (UInt32(cmdKey), .command, "⌘"),
    ]

    private var keyLabel: (display: String, equivalent: String)? {
        if let index = Self.functionKeys.firstIndex(of: Int(keyCode)) {
            return ("F\(index + 1)", String(UnicodeScalar(NSF1FunctionKey + index)!))
        }
        if let specialKey = Self.specialKeys[Int(keyCode)] { return specialKey }
        guard let key = layoutCharacter ?? Self.ansiKeys[Int(keyCode)] else { return nil }
        return (key.uppercased(), key.lowercased())
    }

    private var layoutCharacter: String? {
        guard let code = UInt16(exactly: keyCode),
              let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else { return nil }
        return withExtendedLifetime(source) {
            guard let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
                return nil
            }
            let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()
            guard let bytes = CFDataGetBytePtr(data) else { return nil }
            let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
            var deadKeyState: UInt32 = 0
            var length = 0
            var characters = [UniChar](repeating: 0, count: 8)
            let result = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                        OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeyState,
                                        characters.count, &length, &characters)
            guard result == noErr, length > 0 else { return nil }
            let key = String(decoding: characters.prefix(length), as: UTF16.self)
            return key.rangeOfCharacter(from: .controlCharacters) == nil ? key : nil
        }
    }

    private static let functionKeys = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6,
        kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12,
    ]

    private static let optionNavigationKeys = [
        kVK_Tab, kVK_ForwardDelete, kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
        kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown,
    ]

    private static let reservedCommandKeys: Set<String> = [
        "q", "w", "h", "m", "c", "v", "x", "a", "z", "s", "\t", " ", ",",
    ]

    private static let arrowKeys = [kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow]

    // Unshifted labels for when the active keyboard layout has no Unicode data.
    private static let ansiKeys = [
        kVK_ANSI_A: "a", kVK_ANSI_B: "b", kVK_ANSI_C: "c", kVK_ANSI_D: "d",
        kVK_ANSI_E: "e", kVK_ANSI_F: "f", kVK_ANSI_G: "g", kVK_ANSI_H: "h",
        kVK_ANSI_I: "i", kVK_ANSI_J: "j", kVK_ANSI_K: "k", kVK_ANSI_L: "l",
        kVK_ANSI_M: "m", kVK_ANSI_N: "n", kVK_ANSI_O: "o", kVK_ANSI_P: "p",
        kVK_ANSI_Q: "q", kVK_ANSI_R: "r", kVK_ANSI_S: "s", kVK_ANSI_T: "t",
        kVK_ANSI_U: "u", kVK_ANSI_V: "v", kVK_ANSI_W: "w", kVK_ANSI_X: "x",
        kVK_ANSI_Y: "y", kVK_ANSI_Z: "z",
        kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3",
        kVK_ANSI_4: "4", kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7",
        kVK_ANSI_8: "8", kVK_ANSI_9: "9",
        kVK_ANSI_Grave: "`", kVK_ANSI_Minus: "-", kVK_ANSI_Equal: "=",
        kVK_ANSI_LeftBracket: "[", kVK_ANSI_RightBracket: "]", kVK_ANSI_Backslash: "\\",
        kVK_ANSI_Semicolon: ";", kVK_ANSI_Quote: "'", kVK_ANSI_Comma: ",",
        kVK_ANSI_Period: ".", kVK_ANSI_Slash: "/", kVK_ISO_Section: "§",
    ]

    private static let specialKeys: [Int: (display: String, equivalent: String)] = [
        kVK_Space: ("Space", " "),
        kVK_Return: ("↩", "\r"),
        kVK_ANSI_KeypadEnter: ("⌤", "\u{3}"),
        kVK_Tab: ("⇥", "\t"),
        kVK_Delete: ("⌫", "\u{8}"),
        kVK_ForwardDelete: ("⌦", "\u{F728}"),
        kVK_LeftArrow: ("←", "\u{F702}"),
        kVK_RightArrow: ("→", "\u{F703}"),
        kVK_UpArrow: ("↑", "\u{F700}"),
        kVK_DownArrow: ("↓", "\u{F701}"),
        kVK_Home: ("↖", "\u{F729}"),
        kVK_End: ("↘", "\u{F72B}"),
        kVK_PageUp: ("⇞", "\u{F72C}"),
        kVK_PageDown: ("⇟", "\u{F72D}"),
    ]
}

extension KeyShortcut {
    init?(event: NSEvent) {
        guard case .success(let shortcut) = Self.validate(event: event) else { return nil }
        self = shortcut
    }

    static func validate(event: NSEvent) -> Result<KeyShortcut, KeyShortcutRejection> {
        guard event.type == .keyDown else { return .failure(.unsupported) }
        let code = Int(event.keyCode)
        let flags = event.modifierFlags.intersection([.control, .option, .shift, .command])
        if code == kVK_Escape {
            return .failure(flags == [.command, .option] ? .reserved : .cancelled)
        }
        let supportsOptionOnly = Self.functionKeys.contains(code) || Self.optionNavigationKeys.contains(code)
        guard !flags.intersection([.control, .command]).isEmpty
            || (flags.contains(.option) && supportsOptionOnly) else { return .failure(.missingModifier) }

        let carbonModifiers = Self.modifiers.reduce(into: UInt32(0)) { mask, modifier in
            if flags.contains(modifier.cocoa) { mask |= modifier.carbon }
        }
        let shortcut = KeyShortcut(keyCode: UInt32(event.keyCode), carbonModifiers: carbonModifiers)
        guard let key = shortcut.keyLabel?.equivalent else { return .failure(.unsupported) }
        if (flags == .command && reservedCommandKeys.contains(key))
            || (flags == [.command, .shift] && key == "z")
            || (flags == .control && arrowKeys.contains(code)) {
            return .failure(.reserved)
        }
        return .success(shortcut)
    }
}

/// System-wide hotkey via Carbon's RegisterEventHotKey (needs no Accessibility permission).
/// Registrations and the application event handler are used on the main thread.
@MainActor
final class HotKey {
    private struct WeakBox { weak var value: HotKey? }

    private let id: UInt32
    private var ref: EventHotKeyRef?
    private let action: () -> Void

    private static var instances: [UInt32: WeakBox] = [:]
    private static var handler: EventHandlerRef?
    private static var nextID: UInt32 = 1
    private static let signature: OSType = 0x4647_484B  // 'FGHK'

    convenience init?(shortcut: KeyShortcut, action: @escaping () -> Void) {
        self.init(keyCode: Int(shortcut.keyCode), modifiers: Int(shortcut.carbonModifiers), action: action)
    }

    init?(keyCode: Int, modifiers: Int, action: @escaping () -> Void) {
        self.action = action
        id = Self.nextID
        Self.nextID += 1

        guard let keyCode = UInt32(exactly: keyCode), let modifiers = UInt32(exactly: modifiers),
              Self.installHandlerIfNeeded() else { return nil }

        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        guard RegisterEventHotKey(keyCode, modifiers, hotKeyID,
                                  GetApplicationEventTarget(), 0, &ref) == noErr else { return nil }
        Self.instances[id] = WeakBox(value: self)
    }

    isolated deinit {
        if let ref { UnregisterEventHotKey(ref) }
        Self.instances.removeValue(forKey: id)
        if Self.instances.isEmpty, let handler = Self.handler {
            RemoveEventHandler(handler)
            Self.handler = nil
        }
    }

    private static func installHandlerIfNeeded() -> Bool {
        if handler != nil { return true }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hotKeyID = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID) == noErr else {
                return OSStatus(eventNotHandledErr)
            }
            let signature = hotKeyID.signature
            let id = hotKeyID.id
            return MainActor.assumeIsolated {
                guard signature == HotKey.signature, let hotKey = HotKey.instances[id]?.value else {
                    return OSStatus(eventNotHandledErr)
                }
                hotKey.action()
                return noErr
            }
        }, 1, &spec, nil, &handler)
        return status == noErr
    }
}
