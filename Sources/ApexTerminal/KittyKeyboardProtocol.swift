import Foundation

/// Kitty Keyboard Protocol enhancement flags bitmask.
/// Spec: https://sw.kovidgoyal.net/kitty/keyboard-protocol/
public struct KittyKeyboardFlags: OptionSet, Sendable, Equatable, Hashable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    /// Mask clamping any flags bitmask to the flags supported by AetherTerm.
    public init(clamping rawValue: Int) {
        self.rawValue = rawValue & Self.allSupported.rawValue
    }

    /// 1: Disambiguate escape codes (Escape -> CSI 27 u, Ctrl+I/Ctrl+M, modified Enter/Tab/Backspace).
    public static let disambiguate = KittyKeyboardFlags(rawValue: 1 << 0)
    /// 2: Report key event types (press=1, repeat=2, release=3).
    public static let reportEvents = KittyKeyboardFlags(rawValue: 1 << 1)
    /// 4: Report alternate keys (shifted key and base layout key).
    public static let reportAlternates = KittyKeyboardFlags(rawValue: 1 << 2)
    /// 8: Report all keys as escape codes.
    public static let reportAllKeys = KittyKeyboardFlags(rawValue: 1 << 3)
    /// 16: Report associated text as Unicode codepoints.
    public static let reportText = KittyKeyboardFlags(rawValue: 1 << 4)

    public static let allSupported: KittyKeyboardFlags = [
        .disambiguate,
        .reportEvents,
        .reportAlternates,
        .reportAllKeys,
        .reportText
    ]
}

/// Update mode for Kitty `CSI = flags ; mode u` sequences.
public enum KittyKeyboardSetMode: Int, Sendable, Equatable {
    /// Mode 1 (default): replace active flags with `flags`.
    case replace = 1
    /// Mode 2: set bits present in `flags` (bitwise OR).
    case setBits = 2
    /// Mode 3: clear bits present in `flags` (bitwise AND NOT).
    case clearBits = 3
}

/// xterm `modifyOtherKeys` (`CSI > 4 ; N m`) mode state.
public enum ModifyOtherKeysMode: Int, Sendable, Equatable {
    case disabled = 0
    /// Mode 1: report modified keys that have no standard legacy encoding (e.g. Shift+Enter, Ctrl+digit).
    case exceptStandard = 1
    /// Mode 2: report all modified keys including Ctrl+I, Ctrl+M, Ctrl+letter.
    case allModified = 2
}

/// Per-screen bounded Kitty Keyboard Protocol stack and active flags.
public struct KittyKeyboardState: Sendable, Equatable {
    public static let defaultMaxStackDepth = 32

    public let maxStackDepth: Int
    public private(set) var flags: KittyKeyboardFlags = []
    private var stack: [KittyKeyboardFlags] = []

    public init(maxStackDepth: Int = KittyKeyboardState.defaultMaxStackDepth) {
        self.maxStackDepth = max(1, maxStackDepth)
    }

    public var stackDepth: Int { stack.count }

    /// `CSI > flags u`: pushes current flags onto the bounded stack and sets active flags.
    public mutating func push(_ newFlags: KittyKeyboardFlags) {
        if stack.count >= maxStackDepth {
            stack.removeFirst()
        }
        stack.append(flags)
        flags = KittyKeyboardFlags(clamping: newFlags.rawValue)
    }

    /// `CSI < count u`: pops `count` entries from the stack; resets flags to 0 if stack empties.
    public mutating func pop(count: Int = 1) {
        guard count > 0 else { return }
        if count > stack.count {
            stack.removeAll(keepingCapacity: true)
            flags = []
            return
        }
        for _ in 0..<count {
            flags = stack.removeLast()
        }
    }

    /// `CSI = flags ; mode u`: updates active flags in-place without modifying the stack.
    public mutating func set(_ newFlags: KittyKeyboardFlags, mode: KittyKeyboardSetMode = .replace) {
        let clamped = KittyKeyboardFlags(clamping: newFlags.rawValue)
        switch mode {
        case .replace:
            flags = clamped
        case .setBits:
            flags.formUnion(clamped)
        case .clearBits:
            flags.subtract(clamped)
        }
    }

    /// `CSI ? u` response payload: `\e[?<flags>u`.
    public func queryResponse() -> String {
        "\u{1B}[?\(flags.rawValue)u"
    }

    /// Clears the stack and resets active flags to empty.
    public mutating func reset() {
        stack.removeAll(keepingCapacity: false)
        flags = []
    }
}

/// Parsed Kitty Keyboard Protocol or `modifyOtherKeys` CSI command.
public enum KittyProtocolCommand: Sendable, Equatable {
    case push(KittyKeyboardFlags)
    case pop(count: Int)
    case set(flags: KittyKeyboardFlags, mode: KittyKeyboardSetMode)
    case query
    case setModifyOtherKeys(ModifyOtherKeysMode)
    case queryModifyOtherKeys
}

public enum KittyCSIParser: Sendable {
    /// Parses a Kitty keyboard (`u`) or xterm `modifyOtherKeys` (`m`) CSI command.
    /// `param` is the raw CSI parameter string (including leading `>`, `<`, `=`, or `?`).
    public static func parse(finalChar: Character, param: String, hasIntermediates: Bool = false) -> KittyProtocolCommand? {
        guard !hasIntermediates else { return nil }
        if finalChar == "u" {
            if param == "?" {
                return .query
            }
            if param.hasPrefix(">") {
                let raw = param.dropFirst()
                if raw.isEmpty {
                    return .push([])
                }
                guard let value = Int(raw), value >= 0 else { return nil }
                return .push(KittyKeyboardFlags(clamping: value))
            }
            if param.hasPrefix("<") {
                let raw = param.dropFirst()
                if raw.isEmpty {
                    return .pop(count: 1)
                }
                guard let count = Int(raw), count >= 0 else { return nil }
                return .pop(count: count)
            }
            if param.hasPrefix("=") {
                let raw = param.dropFirst()
                if raw.isEmpty {
                    return .set(flags: [], mode: .replace)
                }
                let parts = raw.split(separator: ";", omittingEmptySubsequences: false)
                guard parts.count <= 2 else { return nil }
                let flagsValue: Int
                if parts[0].isEmpty {
                    flagsValue = 0
                } else if let parsed = Int(parts[0]), parsed >= 0 {
                    flagsValue = parsed
                } else {
                    return nil
                }
                let modeValue: Int
                if parts.count == 2 {
                    if parts[1].isEmpty {
                        modeValue = 1
                    } else if let parsedMode = Int(parts[1]) {
                        modeValue = parsedMode
                    } else {
                        return nil
                    }
                } else {
                    modeValue = 1
                }
                guard let mode = KittyKeyboardSetMode(rawValue: modeValue) else { return nil }
                return .set(flags: KittyKeyboardFlags(clamping: flagsValue), mode: mode)
            }
            return nil
        }

        if finalChar == "m" {
            if param == "?4" {
                return .queryModifyOtherKeys
            }
            if param.hasPrefix(">") {
                let parts = param.dropFirst().split(separator: ";", omittingEmptySubsequences: false)
                guard parts.first == "4" else { return nil }
                if parts.count == 1 || (parts.count == 2 && parts[1].isEmpty) {
                    return .setModifyOtherKeys(.disabled)
                }
                guard parts.count == 2,
                      let rawMode = Int(parts[1]),
                      let mode = ModifyOtherKeysMode(rawValue: rawMode) else {
                    return nil
                }
                return .setModifyOtherKeys(mode)
            }
        }

        return nil
    }
}

/// Wire modifier bitmask per Kitty Keyboard Protocol specification.
public struct KittyKeyModifiers: OptionSet, Sendable, Equatable, Hashable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let shift = KittyKeyModifiers(rawValue: 1 << 0)
    public static let alt = KittyKeyModifiers(rawValue: 1 << 1)
    public static let option = alt
    public static let control = KittyKeyModifiers(rawValue: 1 << 2)
    public static let `super` = KittyKeyModifiers(rawValue: 1 << 3)
    public static let command = `super`
    public static let hyper = KittyKeyModifiers(rawValue: 1 << 4)
    public static let meta = KittyKeyModifiers(rawValue: 1 << 5)
    public static let capsLock = KittyKeyModifiers(rawValue: 1 << 6)
    public static let numLock = KittyKeyModifiers(rawValue: 1 << 7)

    public static let activeMask: KittyKeyModifiers = [.shift, .alt, .control, .super, .hyper, .meta]
    public static let nonShiftActiveMask: KittyKeyModifiers = [.alt, .control, .super, .hyper, .meta]

    /// Wire parameter value (`1 + bitmask`).
    public var wireValue: Int { 1 + rawValue }
}

/// Key event lifecycle kind for `reportEvents` (`1=press`, `2=repeat`, `3=release`).
public enum KittyKeyEventType: Int, Sendable, Equatable {
    case press = 1
    case `repeat` = 2
    case release = 3
}

/// Logical terminal key identity for Kitty / modifyOtherKeys / legacy encoding.
public enum KittyKey: Sendable, Equatable {
    case unicode(UInt32)
    case enter
    case keypadEnter
    case tab
    case backspace
    case escape
    case up
    case down
    case right
    case left
    case home
    case end
    case insert
    case delete
    case pageUp
    case pageDown
    case f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12

    public static func character(_ character: Character) -> KittyKey? {
        guard let scalar = character.unicodeScalars.first else { return nil }
        return .unicode(scalar.value)
    }

    /// Maps a macOS virtual keyCode (`NSEvent.keyCode`) for non-character functional keys.
    public static func fromMacKeyCode(_ keyCode: UInt16) -> KittyKey? {
        switch keyCode {
        case 36: return .enter
        case 76: return .keypadEnter
        case 48: return .tab
        case 51: return .backspace
        case 53: return .escape
        case 126: return .up
        case 125: return .down
        case 124: return .right
        case 123: return .left
        case 115: return .home
        case 119: return .end
        case 117: return .delete
        case 116: return .pageUp
        case 121: return .pageDown
        case 122: return .f1
        case 120: return .f2
        case 99: return .f3
        case 118: return .f4
        case 96: return .f5
        case 97: return .f6
        case 98: return .f7
        case 100: return .f8
        case 101: return .f9
        case 109: return .f10
        case 103: return .f11
        case 111: return .f12
        default: return nil
        }
    }
}

/// Complete key event input for `KittyKeyboardEncoder`.
public struct KittyKeyInput: Sendable, Equatable {
    public var key: KittyKey
    public var modifiers: KittyKeyModifiers
    public var eventType: KittyKeyEventType
    public var shiftedKey: UInt32?
    public var baseLayoutKey: UInt32?
    public var associatedText: String?

    public init(
        key: KittyKey,
        modifiers: KittyKeyModifiers = [],
        eventType: KittyKeyEventType = .press,
        shiftedKey: UInt32? = nil,
        baseLayoutKey: UInt32? = nil,
        associatedText: String? = nil
    ) {
        self.key = key
        self.modifiers = modifiers
        self.eventType = eventType
        self.shiftedKey = shiftedKey
        self.baseLayoutKey = baseLayoutKey
        self.associatedText = associatedText
    }
}

/// Encodes key events according to Kitty Keyboard Protocol flags, `modifyOtherKeys`, or legacy VT/xterm fallback.
public enum KittyKeyboardEncoder: Sendable {
    public static func encode(
        _ input: KittyKeyInput,
        flags: KittyKeyboardFlags,
        modifyOtherKeys: ModifyOtherKeysMode = .disabled,
        applicationCursorKeys: Bool = false,
        optionAsMeta: Bool = true
    ) -> String? {
        let reportEvents = flags.contains(.reportEvents)
        if !reportEvents && input.eventType == .release {
            return nil
        }
        let effectiveEvent: KittyKeyEventType = reportEvents ? input.eventType : .press

        if !flags.isEmpty {
            return encodeKitty(
                input,
                flags: flags,
                effectiveEvent: effectiveEvent,
                applicationCursorKeys: applicationCursorKeys,
                optionAsMeta: optionAsMeta
            )
        }

        if effectiveEvent == .release {
            return nil
        }

        if modifyOtherKeys != .disabled,
           let mokSequence = encodeModifyOtherKeys(input, mode: modifyOtherKeys) {
            return mokSequence
        }

        return encodeLegacy(
            input,
            applicationCursorKeys: applicationCursorKeys,
            optionAsMeta: optionAsMeta
        )
    }

    // MARK: - Kitty Encoding

    private static func encodeKitty(
        _ input: KittyKeyInput,
        flags: KittyKeyboardFlags,
        effectiveEvent: KittyKeyEventType,
        applicationCursorKeys: Bool,
        optionAsMeta: Bool
    ) -> String? {
        let activeMods = input.modifiers.intersection(.activeMask)
        let nonShiftMods = input.modifiers.intersection(.nonShiftActiveMask)
        let reportAll = flags.contains(.reportAllKeys)
        let disambiguate = flags.contains(.disambiguate)
        let reportEvents = flags.contains(.reportEvents)

        switch input.key {
        case .up, .down, .right, .left, .home, .end:
            let suffix = cursorSuffix(for: input.key)
            if activeMods.isEmpty && effectiveEvent == .press {
                if applicationCursorKeys && !disambiguate && !reportAll {
                    return "\u{1B}O\(suffix)"
                }
                return "\u{1B}[\(suffix)"
            }
            return "\u{1B}[1;\(formatModifierParam(input.modifiers, eventType: effectiveEvent, reportEvents: reportEvents))\(suffix)"

        case .f1, .f2, .f3, .f4:
            if input.key == .f3 && (!activeMods.isEmpty || effectiveEvent != .press) {
                // Kitty keyboard spec: modified or event-reported F3 MUST use CSI 13;<mod>~
                // to avoid colliding with Cursor Position Report (CSI row;col R).
                return "\u{1B}[13;\(formatModifierParam(input.modifiers, eventType: effectiveEvent, reportEvents: reportEvents))~"
            }
            let suffix = f1ToF4Suffix(for: input.key)
            if activeMods.isEmpty && effectiveEvent == .press {
                return "\u{1B}O\(suffix)"
            }
            return "\u{1B}[1;\(formatModifierParam(input.modifiers, eventType: effectiveEvent, reportEvents: reportEvents))\(suffix)"

        case .insert, .delete, .pageUp, .pageDown,
             .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12:
            let code = tildeKeyNumber(for: input.key)
            if activeMods.isEmpty && effectiveEvent == .press {
                return "\u{1B}[\(code)~"
            }
            return "\u{1B}[\(code);\(formatModifierParam(input.modifiers, eventType: effectiveEvent, reportEvents: reportEvents))~"

        case .escape:
            if activeMods.isEmpty && effectiveEvent == .press && !disambiguate && !reportAll {
                return "\u{1B}"
            }
            return formatCSIu(
                codepoint: 27,
                input: input,
                flags: flags,
                effectiveEvent: effectiveEvent,
                includeText: false
            )

        case .enter, .tab, .backspace, .keypadEnter:
            let codepoint = specialCodepoint(for: input.key)
            let mustEncodeCSIu = reportAll
                || !activeMods.isEmpty
                || effectiveEvent != .press
                || (input.key == .keypadEnter && disambiguate)
            if mustEncodeCSIu {
                return formatCSIu(
                    codepoint: codepoint,
                    input: input,
                    flags: flags,
                    effectiveEvent: effectiveEvent,
                    includeText: flags.contains(.reportText) && effectiveEvent != .release
                )
            }
            return encodeLegacy(input, applicationCursorKeys: applicationCursorKeys, optionAsMeta: optionAsMeta)

        case .unicode(let scalarValue):
            let normalizedKey = normalizeUnicodeKeyCodepoint(scalarValue)
            let mustEncodeCSIu = reportAll || !nonShiftMods.isEmpty
            if !mustEncodeCSIu {
                if effectiveEvent == .release {
                    return nil
                }
                return encodeLegacy(input, applicationCursorKeys: applicationCursorKeys, optionAsMeta: optionAsMeta)
            }
            return formatCSIu(
                codepoint: normalizedKey,
                input: input,
                flags: flags,
                effectiveEvent: effectiveEvent,
                includeText: flags.contains(.reportText) && effectiveEvent != .release
            )
        }
    }

    private static func formatCSIu(
        codepoint: UInt32,
        input: KittyKeyInput,
        flags: KittyKeyboardFlags,
        effectiveEvent: KittyKeyEventType,
        includeText: Bool
    ) -> String {
        var keyField = String(codepoint)
        if flags.contains(.reportAlternates) {
            let shifted = input.modifiers.contains(.shift) ? input.shiftedKey : nil
            let validShifted = (shifted != nil && shifted != codepoint) ? shifted : nil
            let validBase = (input.baseLayoutKey != nil && input.baseLayoutKey != codepoint) ? input.baseLayoutKey : nil
            if let validShifted, let validBase {
                keyField += ":\(validShifted):\(validBase)"
            } else if let validShifted {
                keyField += ":\(validShifted)"
            } else if let validBase {
                keyField += "::\(validBase)"
            }
        }

        let needsModField = !input.modifiers.isEmpty || (flags.contains(.reportEvents) && effectiveEvent != .press)
        let textScalars: [UInt32]
        if includeText, let text = input.associatedText, !text.isEmpty {
            textScalars = text.unicodeScalars.map(\.value)
        } else {
            textScalars = []
        }

        if !needsModField && textScalars.isEmpty {
            return "\u{1B}[\(keyField)u"
        }

        let modField = formatModifierParam(input.modifiers, eventType: effectiveEvent, reportEvents: flags.contains(.reportEvents))
        if textScalars.isEmpty {
            return "\u{1B}[\(keyField);\(modField)u"
        }
        let textField = textScalars.map(String.init).joined(separator: ":")
        return "\u{1B}[\(keyField);\(modField);\(textField)u"
    }

    private static func formatModifierParam(
        _ modifiers: KittyKeyModifiers,
        eventType: KittyKeyEventType,
        reportEvents: Bool
    ) -> String {
        let modValue = modifiers.wireValue
        if reportEvents && eventType != .press {
            return "\(modValue):\(eventType.rawValue)"
        }
        return String(modValue)
    }

    // MARK: - modifyOtherKeys Encoding

    private static func encodeModifyOtherKeys(
        _ input: KittyKeyInput,
        mode: ModifyOtherKeysMode
    ) -> String? {
        let activeMods = input.modifiers.intersection(.activeMask)
        guard !activeMods.isEmpty else { return nil }
        let modParam = activeMods.wireValue

        switch input.key {
        case .enter, .keypadEnter:
            return "\u{1B}[27;\(modParam);13~"
        case .tab:
            if mode == .exceptStandard && activeMods == [.shift] {
                return nil // Shift+Tab keeps legacy CSI Z in mode 1
            }
            return "\u{1B}[27;\(modParam);9~"
        case .backspace:
            if mode == .exceptStandard && activeMods == [.alt] {
                return nil // Option+Backspace keeps legacy ESC DEL in mode 1
            }
            return "\u{1B}[27;\(modParam);127~"
        case .escape:
            if mode == .allModified {
                return "\u{1B}[27;\(modParam);27~"
            }
            return nil
        case .unicode(let scalar):
            // Plain Shift + printable text (except space in mode 2) keeps normal text entry.
            if activeMods == [.shift] {
                if mode == .allModified && scalar == 0x20 {
                    return "\u{1B}[27;2;32~"
                }
                return nil
            }
            if mode == .exceptStandard {
                // Mode 1 leaves standard Ctrl+letter (without Shift/Alt) and Alt+ASCII as legacy.
                if activeMods == [.control] && isStandardLegacyCtrlScalar(scalar) {
                    return nil
                }
                if activeMods == [.alt] && scalar < 128 {
                    return nil
                }
            }
            let codepoint: UInt32
            if input.modifiers.contains(.shift), let shifted = input.shiftedKey {
                codepoint = shifted
            } else {
                codepoint = scalar
            }
            return "\u{1B}[27;\(modParam);\(codepoint)~"
        default:
            return nil
        }
    }

    private static func isStandardLegacyCtrlScalar(_ scalar: UInt32) -> Bool {
        (scalar >= 0x61 && scalar <= 0x7A) // a-z
            || (scalar >= 0x41 && scalar <= 0x5A) // A-Z
            || scalar == 0x20 // Space
            || scalar == 0x40 // @
            || (scalar >= 0x5B && scalar <= 0x5F) // [ \ ] ^ _
            || scalar == 0x2F // /
    }

    // MARK: - Legacy Fallback Encoding

    private static func encodeLegacy(
        _ input: KittyKeyInput,
        applicationCursorKeys: Bool,
        optionAsMeta: Bool
    ) -> String? {
        let activeMods = input.modifiers.intersection(.activeMask)
        let modParam = activeMods.wireValue

        switch input.key {
        case .enter, .keypadEnter:
            if activeMods.contains(.alt) && optionAsMeta {
                return "\u{1B}\r"
            }
            return "\r"
        case .tab:
            return activeMods.contains(.shift) ? "\u{1B}[Z" : "\t"
        case .backspace:
            return (activeMods.contains(.alt) && optionAsMeta) ? "\u{1B}\u{7F}" : "\u{7F}"
        case .escape:
            return "\u{1B}"
        case .up, .down, .right, .left, .home, .end:
            let suffix = cursorSuffix(for: input.key)
            if modParam > 1 {
                return "\u{1B}[1;\(modParam)\(suffix)"
            }
            return (applicationCursorKeys ? "\u{1B}O" : "\u{1B}[") + suffix
        case .f1, .f2, .f3, .f4:
            let suffix = f1ToF4Suffix(for: input.key)
            if modParam > 1 {
                return "\u{1B}[1;\(modParam)\(suffix)"
            }
            return "\u{1B}O\(suffix)"
        case .insert, .delete, .pageUp, .pageDown,
             .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12:
            let number = tildeKeyNumber(for: input.key)
            return modParam > 1 ? "\u{1B}[\(number);\(modParam)~" : "\u{1B}[\(number)~"
        case .unicode(let scalar):
            if activeMods.contains(.control), let ctrlByte = legacyControlByte(for: scalar) {
                let ctrlChar = String(UnicodeScalar(ctrlByte))
                if activeMods.contains(.alt) && optionAsMeta {
                    return "\u{1B}" + ctrlChar
                }
                return ctrlChar
            }
            let text: String
            if let assoc = input.associatedText, !assoc.isEmpty {
                text = assoc
            } else if activeMods.contains(.shift), let shifted = input.shiftedKey, let s = UnicodeScalar(shifted) {
                text = String(s)
            } else if activeMods.contains(.shift), scalar >= 0x61 && scalar <= 0x7A, let s = UnicodeScalar(scalar - 32) {
                text = String(s)
            } else if let s = UnicodeScalar(scalar) {
                text = String(s)
            } else {
                return nil
            }
            if activeMods.contains(.alt) && optionAsMeta && text.allSatisfy(\.isASCII) {
                return "\u{1B}" + text
            }
            return text
        }
    }

    // MARK: - Helpers

    private static func legacyControlByte(for scalar: UInt32) -> UInt8? {
        if scalar >= 65 && scalar <= 90 { // A-Z
            return UInt8(scalar - 64)
        }
        if scalar >= 97 && scalar <= 122 { // a-z
            return UInt8(scalar - 96)
        }
        if scalar == 0x20 || scalar == 0x40 { // Space or @
            return 0x00
        }
        if scalar >= 0x5B && scalar <= 0x5F { // [ \ ] ^ _
            return UInt8(scalar - 64)
        }
        if scalar == 0x2F { // /
            return 0x1F
        }
        return nil
    }

    private static func normalizeUnicodeKeyCodepoint(_ scalarValue: UInt32) -> UInt32 {
        // Kitty protocol encodes the unshifted lowercase codepoint for ASCII letters.
        if scalarValue >= 0x41 && scalarValue <= 0x5A {
            return scalarValue + 32
        }
        return scalarValue
    }

    private static func specialCodepoint(for key: KittyKey) -> UInt32 {
        switch key {
        case .enter: return 13
        case .keypadEnter: return 57414
        case .tab: return 9
        case .backspace: return 127
        case .escape: return 27
        default: return 0
        }
    }

    private static func cursorSuffix(for key: KittyKey) -> String {
        switch key {
        case .up: return "A"
        case .down: return "B"
        case .right: return "C"
        case .left: return "D"
        case .home: return "H"
        case .end: return "F"
        default: return ""
        }
    }

    private static func f1ToF4Suffix(for key: KittyKey) -> String {
        switch key {
        case .f1: return "P"
        case .f2: return "Q"
        case .f3: return "R"
        case .f4: return "S"
        default: return ""
        }
    }

    private static func tildeKeyNumber(for key: KittyKey) -> Int {
        switch key {
        case .insert: return 2
        case .delete: return 3
        case .pageUp: return 5
        case .pageDown: return 6
        case .f5: return 15
        case .f6: return 17
        case .f7: return 18
        case .f8: return 19
        case .f9: return 20
        case .f10: return 21
        case .f11: return 23
        case .f12: return 24
        default: return 0
        }
    }
}
