// ClassicMacKeyCombo.swift
// Utilities
//
// Shared Classic Mac OS ADB virtual keycode table, EventModifiers bitmask,
// ordered modifier-down/key-down/key-up/modifier-up sequence generator, and
// special key-combination catalog shared across Timbuktu Pro, Apple Network
// Assistant (ANA / ARD), AfterTalkCLI, AfterTalkMCP, and AfterTalkGUI.
//
// Authoritative specifications:
// - *Inside Macintosh: Macintosh Toolbox Essentials* (1992), Chapter 2
//   (Event Manager), Figure 2-10 "Virtual key codes for the Apple Extended
//   Keyboard" (US-ANSI `KCHR` resource ID 0, p. 2-43) and "The Event Record"
//   (`EventModifiers`, pp. 2-80..2-81).
// - Apple Universal Interfaces 3.4.2 `CIncludes/Events.h` (`cmdKey`, `shiftKey`,
//   `alphaLock`, `optionKey`, `controlKey`, `kHelpCharCode`, `kFunctionKeyCharCode`,
//   `kClearCharCode`, `kDeleteCharCode`).
// - Apple Technical Note HW 01 / *Inside Macintosh: Devices* — Apple Desktop Bus
//   (ADB) Power / Programmer's Interrupt key (`0x7F`, `Cmd+Power` for MacsBug /
//   MicroBug).

/// Pure-Swift whitespace & newline trimmer (avoids `NSString.trimmingCharacters(in:)`
/// so `Utilities` compiles cleanly against `FoundationEssentials` on WASI).
private func trimWhitespaceAndNewlines(_ raw: String) -> String {
    var start = raw.startIndex
    var end = raw.endIndex
    while start < end && (raw[start].isWhitespace || raw[start].isNewline) {
        start = raw.index(after: start)
    }
    while end > start {
        let prev = raw.index(before: end)
        if raw[prev].isWhitespace || raw[prev].isNewline {
            end = prev
        } else {
            break
        }
    }
    return String(raw[start..<end])
}

// MARK: - Classic Mac EventModifiers

/// Classic Mac OS `EventModifiers` bitmask matching `EventRecord.modifiers`
/// (*Inside Macintosh: Macintosh Toolbox Essentials*, Ch. 2, pp. 2-80..2-81;
/// Universal Interfaces 3.4.2 `Events.h` lines 137–154).
public struct ClassicMacModifiers: OptionSet, Sendable, Hashable, Codable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    /// Command (`⌘`) key (`cmdKey = 1 << 8 = 0x0100`; ADB virtual keycode `0x37`).
    public static let command  = ClassicMacModifiers(rawValue: 0x0100)
    /// Shift (`⇧`) key (`shiftKey = 1 << 9 = 0x0200`; ADB virtual keycode `0x38`).
    public static let shift    = ClassicMacModifiers(rawValue: 0x0200)
    /// Caps Lock (`⇪`) (`alphaLock = 1 << 10 = 0x0400`; ADB virtual keycode `0x39`).
    public static let capsLock = ClassicMacModifiers(rawValue: 0x0400)
    /// Option (`⌥`) key (`optionKey = 1 << 11 = 0x0800`; ADB virtual keycode `0x3A`).
    public static let option   = ClassicMacModifiers(rawValue: 0x0800)
    /// Control (`⌃`) key (`controlKey = 1 << 12 = 0x1000`; ADB virtual keycode `0x3B`).
    public static let control  = ClassicMacModifiers(rawValue: 0x1000)

    /// Canonical press order for individual modifier keys when synthesizing
    /// multi-key chords (released in exact reverse LIFO order).
    public static let canonicalOrder: [(modifier: ClassicMacModifiers, adbKeyCode: UInt8)] = [
        // Virtual key codes from *Inside Macintosh: Toolbox Essentials*, Fig. 2-10
        (.command,  ClassicMacADBKeyCode.command),
        (.option,   ClassicMacADBKeyCode.option),
        (.control,  ClassicMacADBKeyCode.control),
        (.shift,    ClassicMacADBKeyCode.shift),
        (.capsLock, ClassicMacADBKeyCode.capsLock),
    ]

    /// Parses human-readable modifier names (`command`/`cmd`, `shift`, `option`/`opt`/`alt`,
    /// `control`/`ctrl`, `capslock`/`caps`). Returns `nil` if an unrecognized token is encountered.
    public static func parse(_ names: [String]) -> ClassicMacModifiers? {
        var result: ClassicMacModifiers = []
        for raw in names {
            let norm = trimWhitespaceAndNewlines(raw).lowercased()
            guard !norm.isEmpty else { continue }
            switch norm {
            case "command", "cmd", "meta", "super":
                result.insert(.command)
            case "shift":
                result.insert(.shift)
            case "option", "opt", "alt":
                result.insert(.option)
            case "control", "ctrl":
                result.insert(.control)
            case "caps", "capslock", "caps_lock":
                result.insert(.capsLock)
            default:
                return nil
            }
        }
        return result
    }
}

// MARK: - Classic Mac ADB Virtual Keycode Constants

/// Authoritative US-ANSI Apple Extended Keyboard ADB virtual key codes (`0x00...0x7F`)
/// and MacRoman character codes (*Inside Macintosh: Macintosh Toolbox Essentials*,
/// Chapter 2, Figure 2-10, p. 2-43; Universal Interfaces 3.4.2 `Events.h`).
public enum ClassicMacADBKeyCode {
    // Digit row used by Classic Mac FKEY shortcuts
    public static let key3: UInt8          = 0x14 // '3' (Cmd+Shift+3 full-screen screenshot FKEY)
    public static let key4: UInt8          = 0x15 // '4' (Cmd+Shift+4 selection screenshot FKEY)

    // Control & navigation keys
    public static let returnKey: UInt8     = 0x24 // Return (char 0x0D)
    public static let tab: UInt8           = 0x30 // Tab (char 0x09)
    public static let space: UInt8         = 0x31 // Space (char 0x20)
    public static let delete: UInt8        = 0x33 // Backspace / Delete (char 0x08)
    public static let escape: UInt8        = 0x35 // Escape (char 0x1B)

    // Modifier keys (*Inside Macintosh: Toolbox Essentials*, Fig. 2-10)
    public static let command: UInt8       = 0x37 // Command (⌘)
    public static let shift: UInt8         = 0x38 // Shift (⇧)
    public static let capsLock: UInt8      = 0x39 // Caps Lock (⇪)
    public static let option: UInt8        = 0x3A // Option (⌥)
    public static let control: UInt8       = 0x3B // Control (⌃)

    // Keypad / Extended editing keys
    public static let clear: UInt8         = 0x47 // Keypad Clear (char 0x1B = kClearCharCode)
    public static let kpEnter: UInt8       = 0x4C // Keypad Enter (char 0x03)
    public static let help: UInt8          = 0x72 // Help / Insert (char 0x05 = kHelpCharCode)
    public static let home: UInt8          = 0x73 // Home (char 0x01)
    public static let pageUp: UInt8        = 0x74 // Page Up (char 0x0B)
    public static let forwardDelete: UInt8 = 0x75 // Forward Delete ⌦ (char 0x7F = kDeleteCharCode)
    public static let end: UInt8           = 0x77 // End (char 0x04)
    public static let pageDown: UInt8      = 0x79 // Page Down (char 0x0C)

    // Arrow keys
    public static let leftArrow: UInt8     = 0x7B // Left Arrow (char 0x1C)
    public static let rightArrow: UInt8    = 0x7C // Right Arrow (char 0x1D)
    public static let downArrow: UInt8     = 0x7D // Down Arrow (char 0x1F)
    public static let upArrow: UInt8       = 0x7E // Up Arrow (char 0x1E)

    // ADB Power / Programmer's Interrupt key (Apple Tech Note HW 01)
    public static let power: UInt8         = 0x7F // Power key (Cmd+Power -> MacsBug / MicroBug)

    // Apple Extended Keyboard II Function Keys F1–F15 (char 0x10 = kFunctionKeyCharCode)
    public static let f1: UInt8            = 0x7A
    public static let f2: UInt8            = 0x78
    public static let f3: UInt8            = 0x63
    public static let f4: UInt8            = 0x76
    public static let f5: UInt8            = 0x60
    public static let f6: UInt8            = 0x61
    public static let f7: UInt8            = 0x62
    public static let f8: UInt8            = 0x64
    public static let f9: UInt8            = 0x65
    public static let f10: UInt8           = 0x6D
    public static let f11: UInt8           = 0x67
    public static let f12: UInt8           = 0x6F
    public static let f13: UInt8           = 0x69
    public static let f14: UInt8           = 0x6B
    public static let f15: UInt8           = 0x71

    // Standard Classic Mac Event Manager character codes (Events.h lines 166–188)
    public static let helpCharCode: UInt8        = 0x05 // kHelpCharCode
    public static let tabCharCode: UInt8         = 0x09 // kTabCharCode
    public static let functionKeyCharCode: UInt8 = 0x10 // kFunctionKeyCharCode
    public static let escapeCharCode: UInt8      = 0x1B // kEscapeCharCode
    public static let clearCharCode: UInt8       = 0x1B // kClearCharCode
    public static let forwardDeleteCharCode: UInt8 = 0x7F // kDeleteCharCode
}

// MARK: - Ordered Key Event Step & Sequence Builder

/// A single atomic Classic Mac ADB keyboard transition (`keyDown` or `keyUp`)
/// emitted in strict modifier-down → key-down → key-up → modifier-up order.
public struct ClassicMacKeyEventStep: Sendable, Equatable, Hashable {
    /// 7-bit Classic Mac ADB virtual key code (`0x00...0x7F`).
    public let adbKeyCode: UInt8
    /// MacRoman character code placed in the low byte of `EventRecord.message` (`0x00` for pure modifier transitions).
    public let macRomanChar: UInt8
    /// `false` for `keyDown` (`what = 3`), `true` for `keyUp` (`what = 4`).
    public let isKeyUp: Bool
    /// Active Classic Mac `EventModifiers` bitmask at this transition.
    public let modifiers: ClassicMacModifiers

    public init(
        adbKeyCode: UInt8,
        macRomanChar: UInt8,
        isKeyUp: Bool,
        modifiers: ClassicMacModifiers
    ) {
        self.adbKeyCode = adbKeyCode
        self.macRomanChar = macRomanChar
        self.isKeyUp = isKeyUp
        self.modifiers = modifiers
    }
}

/// Builds deterministic, properly nested Classic Mac ADB key-event sequences
/// so modifier keys are pressed in canonical order before the primary key and
/// released in strict LIFO order afterward.
///
/// Both Timbuktu Pro (`ScreenSharingHost` `0x00`/`0x06`) and Apple Network Assistant
/// (`NetCommander` `0x20`) inspect `EventRecord.modifiers` and the 128-bit ADB `KeyMap`
/// on every transition; emitting explicit modifier down/up steps guarantees that
/// Classic Mac OS FKEYs (`Cmd+Shift+3`/`4`), Force Quit (`Cmd+Opt+Esc`), Application
/// Switcher (`Cmd+Tab`), and MacsBug (`Cmd+Power`) trigger reliably.
public enum ClassicMacKeySequence {
    /// Generates the full ordered sequence of ADB key transitions for pressing and
    /// releasing `adbKeyCode` while holding `modifiers`.
    ///
    /// - Parameters:
    ///   - adbKeyCode: 7-bit Classic Mac virtual key code (`0x00...0x7F`).
    ///   - macRomanChar: MacRoman character byte for `EventRecord.message`.
    ///   - modifiers: Classic Mac `EventModifiers` to hold across the keystroke.
    /// - Returns: Ordered array of ``ClassicMacKeyEventStep`` transitions.
    public static func build(
        adbKeyCode: UInt8,
        macRomanChar: UInt8,
        modifiers: ClassicMacModifiers = []
    ) -> [ClassicMacKeyEventStep] {
        let activeModifiers = ClassicMacModifiers.canonicalOrder.filter { modifiers.contains($0.modifier) }
        var steps: [ClassicMacKeyEventStep] = []
        steps.reserveCapacity(activeModifiers.count * 2 + 2)

        // 1. Press each modifier in canonical order, accumulating EventModifiers bits.
        var held: ClassicMacModifiers = []
        for entry in activeModifiers {
            held.insert(entry.modifier)
            steps.append(ClassicMacKeyEventStep(
                adbKeyCode: entry.adbKeyCode,
                macRomanChar: 0x00,
                isKeyUp: false,
                modifiers: held
            ))
        }

        // 2. Press and release the primary key while all requested modifiers are held.
        steps.append(ClassicMacKeyEventStep(
            adbKeyCode: adbKeyCode & 0x7F,
            macRomanChar: macRomanChar,
            isKeyUp: false,
            modifiers: held
        ))
        steps.append(ClassicMacKeyEventStep(
            adbKeyCode: adbKeyCode & 0x7F,
            macRomanChar: macRomanChar,
            isKeyUp: true,
            modifiers: held
        ))

        // 3. Release modifiers in exact reverse (LIFO) order, clearing each bit as it lifts.
        for entry in activeModifiers.reversed() {
            held.remove(entry.modifier)
            steps.append(ClassicMacKeyEventStep(
                adbKeyCode: entry.adbKeyCode,
                macRomanChar: 0x00,
                isKeyUp: true,
                modifiers: held
            ))
        }

        return steps
    }
}

// MARK: - Special Key Combinations Catalog (`Keys ▾` Menu & CLI/MCP)

/// Grouping category for the Remote Control `Keys ▾` popup menu.
public enum ClassicMacSpecialKeyCategory: String, Sendable, Equatable, CaseIterable {
    /// System shortcuts intercepted by modern macOS / Linux WMs / browsers (`Cmd+Shift+3`, etc.).
    case system
    /// Apple Extended Keyboard editing & special keys (`Help`, `Clear`, `Forward Delete`).
    case editing
    /// Apple Extended Keyboard II function keys (`F1`–`F15`).
    case functionKey
}

/// Curated Classic Mac special key combinations and extended keys that modern host
/// operating systems, window managers, and web browsers intercept before they can
/// reach a remote Classic Mac over Timbuktu Pro or Apple Network Assistant.
///
/// Every virtual key code and character byte is sourced from *Inside Macintosh:
/// Macintosh Toolbox Essentials* (1992), Chapter 2, Figure 2-10, and Universal
/// Interfaces 3.4.2 `Events.h`.
public enum ClassicMacSpecialKeyCombo: String, Sendable, Equatable, Hashable, CaseIterable, Identifiable, Codable {
    // System / OS shortcuts
    case cmdShift3     = "cmd+shift+3"
    case cmdShift4     = "cmd+shift+4"
    case cmdOptEsc     = "cmd+opt+esc"
    case cmdPower      = "cmd+power"
    case cmdTab        = "cmd+tab"

    // Extended keyboard editing keys
    case help          = "help"
    case clear         = "clear"
    case forwardDelete = "forward_delete"

    // Function keys F1–F15
    case f1  = "f1"
    case f2  = "f2"
    case f3  = "f3"
    case f4  = "f4"
    case f5  = "f5"
    case f6  = "f6"
    case f7  = "f7"
    case f8  = "f8"
    case f9  = "f9"
    case f10 = "f10"
    case f11 = "f11"
    case f12 = "f12"
    case f13 = "f13"
    case f14 = "f14"
    case f15 = "f15"

    public var id: String { rawValue }

    /// Menu section this key combo belongs to.
    public var category: ClassicMacSpecialKeyCategory {
        switch self {
        case .cmdShift3, .cmdShift4, .cmdOptEsc, .cmdPower, .cmdTab:
            return .system
        case .help, .clear, .forwardDelete:
            return .editing
        case .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12, .f13, .f14, .f15:
            return .functionKey
        }
    }

    /// Classic Mac Platinum menu item label (uses Charcoal-safe glyphs).
    public var menuTitle: String {
        switch self {
        case .cmdShift3:     return "Screenshot (Full Screen)"
        case .cmdShift4:     return "Screenshot (Selection)"
        case .cmdOptEsc:     return "Force Quit"
        case .cmdPower:      return "Interrupt (MacsBug)"
        case .cmdTab:        return "Application Switcher"
        case .help:          return "Help"
        case .clear:         return "Clear"
        case .forwardDelete: return "Forward Delete (Del)"
        case .f1:  return "F1"
        case .f2:  return "F2"
        case .f3:  return "F3"
        case .f4:  return "F4"
        case .f5:  return "F5"
        case .f6:  return "F6"
        case .f7:  return "F7"
        case .f8:  return "F8"
        case .f9:  return "F9"
        case .f10: return "F10"
        case .f11: return "F11"
        case .f12: return "F12"
        case .f13: return "F13 (Print Screen)"
        case .f14: return "F14 (Scroll Lock)"
        case .f15: return "F15 (Pause)"
        }
    }

    /// Right-aligned Classic Mac shortcut legend shown in `Keys ▾` popup menu items
    /// (verified supported by bundled `Charcoal.ttf`: `⌘`, `⇧`, `⌥`, `⌦`).
    public var shortcutLegend: String? {
        switch self {
        case .cmdShift3:     return "⌘⇧3"
        case .cmdShift4:     return "⌘⇧4"
        case .cmdOptEsc:     return "⌘⌥Esc"
        case .cmdPower:      return "⌘Power"
        case .cmdTab:        return "⌘Tab"
        case .forwardDelete: return "⌦"
        default:             return nil
        }
    }

    /// Concise status/log label (e.g. `"Cmd+Shift+3"`, `"F13"`, `"Forward Delete"`).
    public var displayName: String {
        switch self {
        case .cmdShift3:     return "Cmd+Shift+3"
        case .cmdShift4:     return "Cmd+Shift+4"
        case .cmdOptEsc:     return "Cmd+Opt+Esc"
        case .cmdPower:      return "Cmd+Power"
        case .cmdTab:        return "Cmd+Tab"
        case .help:          return "Help"
        case .clear:         return "Clear"
        case .forwardDelete: return "Forward Delete"
        default:             return rawValue.uppercased()
        }
    }

    /// Classic Mac ADB virtual key code (`0x00...0x7F`; *Inside Macintosh: Toolbox Essentials*, Fig. 2-10).
    public var adbKeyCode: UInt8 {
        switch self {
        case .cmdShift3:     return ClassicMacADBKeyCode.key3
        case .cmdShift4:     return ClassicMacADBKeyCode.key4
        case .cmdOptEsc:     return ClassicMacADBKeyCode.escape
        case .cmdPower:      return ClassicMacADBKeyCode.power
        case .cmdTab:        return ClassicMacADBKeyCode.tab
        case .help:          return ClassicMacADBKeyCode.help
        case .clear:         return ClassicMacADBKeyCode.clear
        case .forwardDelete: return ClassicMacADBKeyCode.forwardDelete
        case .f1:  return ClassicMacADBKeyCode.f1
        case .f2:  return ClassicMacADBKeyCode.f2
        case .f3:  return ClassicMacADBKeyCode.f3
        case .f4:  return ClassicMacADBKeyCode.f4
        case .f5:  return ClassicMacADBKeyCode.f5
        case .f6:  return ClassicMacADBKeyCode.f6
        case .f7:  return ClassicMacADBKeyCode.f7
        case .f8:  return ClassicMacADBKeyCode.f8
        case .f9:  return ClassicMacADBKeyCode.f9
        case .f10: return ClassicMacADBKeyCode.f10
        case .f11: return ClassicMacADBKeyCode.f11
        case .f12: return ClassicMacADBKeyCode.f12
        case .f13: return ClassicMacADBKeyCode.f13
        case .f14: return ClassicMacADBKeyCode.f14
        case .f15: return ClassicMacADBKeyCode.f15
        }
    }

    /// MacRoman character byte placed in the low byte of `EventRecord.message`.
    public var macRomanChar: UInt8 {
        switch self {
        // Under US-ANSI KCHR ID 0 with cmdKey held, Shift+3/4 map to ASCII '3'/'4' (FKEY 3/4).
        case .cmdShift3:     return UInt8(ascii: "3")
        case .cmdShift4:     return UInt8(ascii: "4")
        case .cmdOptEsc:     return ClassicMacADBKeyCode.escapeCharCode
        case .cmdPower:      return 0x00
        case .cmdTab:        return ClassicMacADBKeyCode.tabCharCode
        case .help:          return ClassicMacADBKeyCode.helpCharCode
        case .clear:         return ClassicMacADBKeyCode.clearCharCode
        case .forwardDelete: return ClassicMacADBKeyCode.forwardDeleteCharCode
        case .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12, .f13, .f14, .f15:
            return ClassicMacADBKeyCode.functionKeyCharCode
        }
    }

    /// Classic Mac `EventModifiers` bitmask held while pressing ``adbKeyCode``.
    public var modifiers: ClassicMacModifiers {
        switch self {
        case .cmdShift3, .cmdShift4:
            return [.command, .shift]
        case .cmdOptEsc:
            return [.command, .option]
        case .cmdPower, .cmdTab:
            return [.command]
        case .help, .clear, .forwardDelete,
             .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12, .f13, .f14, .f15:
            return []
        }
    }

    /// Ordered modifier-down → primary-key-down → primary-key-up → reverse modifier-up
    /// event sequence for this special key combination.
    public var eventSteps: [ClassicMacKeyEventStep] {
        ClassicMacKeySequence.build(
            adbKeyCode: adbKeyCode,
            macRomanChar: macRomanChar,
            modifiers: modifiers
        )
    }

    /// System shortcut combos displayed at the top of the `Keys ▾` menu.
    public static let systemCombos: [ClassicMacSpecialKeyCombo] = [
        .cmdShift3, .cmdShift4, .cmdOptEsc, .cmdPower, .cmdTab,
    ]

    /// Editing / extended keys displayed in the middle section of the `Keys ▾` menu.
    public static let editingKeys: [ClassicMacSpecialKeyCombo] = [
        .help, .clear, .forwardDelete,
    ]

    /// Function keys `F1`–`F15` displayed in the Function Keys submenu.
    public static let functionKeys: [ClassicMacSpecialKeyCombo] = [
        .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12, .f13, .f14, .f15,
    ]

    /// Parses a human-readable special combo identifier or alias (e.g. `"cmd+shift+3"`,
    /// `"command+option+escape"`, `"force_quit"`, `"macsbug"`, `"cmd+power"`, `"cmd+tab"`,
    /// `"help"`, `"clear"`, `"del"`, `"forward_delete"`, `"f1"`..`"f15"`).
    public static func parse(_ raw: String) -> ClassicMacSpecialKeyCombo? {
        let trimmed = trimWhitespaceAndNewlines(raw).lowercased()
        let normalized = String(trimmed.compactMap { ch -> Character? in
            if ch == " " { return nil }
            if ch == "-" { return "+" }
            return ch
        })

        // Canonicalize modifier & key synonyms token-by-token so variants like
        // "command+option+escape" or "cmd-alt-esc" all normalize cleanly.
        let tokens = normalized.split(separator: "+").map { token -> String in
            switch token {
            case "command", "meta", "super": return "cmd"
            case "option", "alt":            return "opt"
            case "escape":                   return "esc"
            case "control":                  return "ctrl"
            default:                         return String(token)
            }
        }
        let canonical = tokens.joined(separator: "+")

        if let direct = ClassicMacSpecialKeyCombo(rawValue: canonical) {
            return direct
        }

        switch canonical {
        case "shift+cmd+3", "screenshot", "fkey3":
            return .cmdShift3
        case "shift+cmd+4", "screenshot_selection", "fkey4":
            return .cmdShift4
        case "opt+cmd+esc", "force_quit", "forcequit":
            return .cmdOptEsc
        case "cmd+interrupt", "macsbug", "microbug", "interrupt":
            return .cmdPower
        case "app_switcher", "appswitcher":
            return .cmdTab
        case "insert":
            return .help
        case "numlock", "kp_clear", "keypad_clear":
            return .clear
        case "del", "forwarddelete", "fwd_delete", "forward+delete":
            return .forwardDelete
        default:
            return nil
        }
    }

    /// Resolves any named special key (including `return`, `enter`, `tab`, `space`,
    /// `delete`/`backspace`, `forward_delete`/`del`, `escape`/`esc`, `help`, `clear`,
    /// `power`, arrows, `home`, `end`, `page_up`, `page_down`, `f1`–`f15`) into its
    /// Classic Mac ADB virtual key code and MacRoman character byte.
    public static func resolveNamedKey(_ raw: String) -> (adbKeyCode: UInt8, macRomanChar: UInt8)? {
        let norm = trimWhitespaceAndNewlines(raw).lowercased()
        switch norm {
        case "return", "ret":
            return (ClassicMacADBKeyCode.returnKey, 0x0D)
        case "enter", "kp_enter":
            return (ClassicMacADBKeyCode.kpEnter, 0x03)
        case "tab":
            return (ClassicMacADBKeyCode.tab, ClassicMacADBKeyCode.tabCharCode)
        case "space", "spc":
            return (ClassicMacADBKeyCode.space, 0x20)
        case "delete", "backspace", "bs":
            return (ClassicMacADBKeyCode.delete, 0x08)
        case "forwarddelete", "forward_delete", "del":
            return (ClassicMacADBKeyCode.forwardDelete, ClassicMacADBKeyCode.forwardDeleteCharCode)
        case "escape", "esc":
            return (ClassicMacADBKeyCode.escape, ClassicMacADBKeyCode.escapeCharCode)
        case "help", "insert":
            return (ClassicMacADBKeyCode.help, ClassicMacADBKeyCode.helpCharCode)
        case "clear", "kp_clear", "keypad_clear":
            return (ClassicMacADBKeyCode.clear, ClassicMacADBKeyCode.clearCharCode)
        case "power", "interrupt":
            return (ClassicMacADBKeyCode.power, 0x00)
        case "left", "leftarrow", "left_arrow":
            return (ClassicMacADBKeyCode.leftArrow, 0x1C)
        case "right", "rightarrow", "right_arrow":
            return (ClassicMacADBKeyCode.rightArrow, 0x1D)
        case "up", "uparrow", "up_arrow":
            return (ClassicMacADBKeyCode.upArrow, 0x1E)
        case "down", "downarrow", "down_arrow":
            return (ClassicMacADBKeyCode.downArrow, 0x1F)
        case "home":
            return (ClassicMacADBKeyCode.home, 0x01)
        case "end":
            return (ClassicMacADBKeyCode.end, 0x04)
        case "pageup", "page_up", "pgup":
            return (ClassicMacADBKeyCode.pageUp, 0x0B)
        case "pagedown", "page_down", "pgdn":
            return (ClassicMacADBKeyCode.pageDown, 0x0C)
        case "f1":  return (ClassicMacADBKeyCode.f1,  ClassicMacADBKeyCode.functionKeyCharCode)
        case "f2":  return (ClassicMacADBKeyCode.f2,  ClassicMacADBKeyCode.functionKeyCharCode)
        case "f3":  return (ClassicMacADBKeyCode.f3,  ClassicMacADBKeyCode.functionKeyCharCode)
        case "f4":  return (ClassicMacADBKeyCode.f4,  ClassicMacADBKeyCode.functionKeyCharCode)
        case "f5":  return (ClassicMacADBKeyCode.f5,  ClassicMacADBKeyCode.functionKeyCharCode)
        case "f6":  return (ClassicMacADBKeyCode.f6,  ClassicMacADBKeyCode.functionKeyCharCode)
        case "f7":  return (ClassicMacADBKeyCode.f7,  ClassicMacADBKeyCode.functionKeyCharCode)
        case "f8":  return (ClassicMacADBKeyCode.f8,  ClassicMacADBKeyCode.functionKeyCharCode)
        case "f9":  return (ClassicMacADBKeyCode.f9,  ClassicMacADBKeyCode.functionKeyCharCode)
        case "f10": return (ClassicMacADBKeyCode.f10, ClassicMacADBKeyCode.functionKeyCharCode)
        case "f11": return (ClassicMacADBKeyCode.f11, ClassicMacADBKeyCode.functionKeyCharCode)
        case "f12": return (ClassicMacADBKeyCode.f12, ClassicMacADBKeyCode.functionKeyCharCode)
        case "f13": return (ClassicMacADBKeyCode.f13, ClassicMacADBKeyCode.functionKeyCharCode)
        case "f14": return (ClassicMacADBKeyCode.f14, ClassicMacADBKeyCode.functionKeyCharCode)
        case "f15": return (ClassicMacADBKeyCode.f15, ClassicMacADBKeyCode.functionKeyCharCode)
        default:
            return nil
        }
    }
}
