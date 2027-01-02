// ANAWire+Input.swift
// AppleNetworkAssistant
//
// Mouse and keyboard event wire format (`0x20`).
// Sources and binary offsets: see `ANAWire.swift` and `docs/specs/appletalk/Apple_Network_Assistant_Protocol.md`.

public import Foundation

// MARK: - Unified Mouse & Keyboard Input Events (`0x20`, 40 B / 48 B AES-128-ECB)

/// Classic Mac OS `EventRecord.what` event kinds carried at `+2..+3` of opcode `0x20`
/// (*Inside Macintosh: Macintosh Toolbox Essentials*, Ch. 2 p. 2-79; `Remote Desktop` `FUN_00062de8`).
public enum ANAEventKind: UInt16, Sendable, Equatable {
    /// Null / mouse move (`0`).
    case nullOrMouseMove = 0
    /// Mouse button pressed (`1`).
    case mouseDown = 1
    /// Mouse button released (`2`).
    case mouseUp = 2
    /// Key pressed (`3`).
    case keyDown = 3
    /// Key released (`4`).
    case keyUp = 4
    /// Auto-repeat key (`5`).
    case autoKey = 5
}

/// Classic Mac OS `EventModifiers` flags (*Inside Macintosh: Macintosh Toolbox Essentials*,
/// Ch. 2 Table 2-2 p. 2-82), converted into the authentic 128-bit `GetKeys()` `ANAKeyMap`
/// on opcode `0x20`.
public struct ANAModifierFlags: OptionSet, Sendable, Equatable, Hashable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }

    /// Command (`⌘`) key (`cmdKey = 0x0100`, ADB keycode `0x37`).
    public static let command = ANAModifierFlags(rawValue: 0x0100)
    /// Shift key (`shiftKey = 0x0200`, ADB keycode `0x38`).
    public static let shift = ANAModifierFlags(rawValue: 0x0200)
    /// Caps Lock (`alphaLock = 0x0400`, ADB keycode `0x39`).
    public static let capsLock = ANAModifierFlags(rawValue: 0x0400)
    /// Option (`⌥`) key (`optionKey = 0x0800`, ADB keycode `0x3A`).
    public static let option = ANAModifierFlags(rawValue: 0x0800)
    /// Control (`⌃`) key (`controlKey = 0x1000`, ADB keycode `0x3B`).
    public static let control = ANAModifierFlags(rawValue: 0x1000)
}

/// Classic Macintosh 128-bit `KeyMap` (`16` bytes) as returned by `GetKeys()`
/// (*Inside Macintosh: Macintosh Toolbox Essentials*, Ch. 2; carried at `+18..+33` of opcode `0x20`).
///
/// Bit `(keyCode & 7)` of byte `(keyCode >> 3)` is `1` when ADB virtual keycode `keyCode` is held.
public struct ANAKeyMap: Sendable, Equatable, Hashable {
    /// Raw 16-byte bitmap (`bytes.count == 16`).
    public var bytes: [UInt8]

    /// Empty `KeyMap` with no keys pressed.
    public init() {
        self.bytes = [UInt8](repeating: 0, count: 16)
    }

    /// Initialize from raw 16 bytes (truncated or zero-padded to 16 bytes).
    public init(bytes: [UInt8]) {
        if bytes.count == 16 {
            self.bytes = bytes
        } else if bytes.count > 16 {
            self.bytes = Array(bytes.prefix(16))
        } else {
            self.bytes = bytes + [UInt8](repeating: 0, count: 16 - bytes.count)
        }
    }

    /// Create a `KeyMap` populated with the ADB keycodes corresponding to `modifiers`
    /// and an optional held `keyCode`.
    public init(modifiers: ANAModifierFlags, pressedKeyCode: UInt8? = nil) {
        self.init()
        if modifiers.contains(.command) { setKey(0x37, down: true) }
        if modifiers.contains(.shift) { setKey(0x38, down: true) }
        if modifiers.contains(.capsLock) { setKey(0x39, down: true) }
        if modifiers.contains(.option) { setKey(0x3A, down: true) }
        if modifiers.contains(.control) { setKey(0x3B, down: true) }
        if let kc = pressedKeyCode { setKey(kc, down: true) }
    }

    /// Set or clear an ADB virtual keycode (`0x00...0x7F`) in the 128-bit bitmap.
    public mutating func setKey(_ adbKeyCode: UInt8, down: Bool) {
        let byteIdx = Int(adbKeyCode >> 3)
        guard byteIdx < 16 else { return }
        let mask = UInt8(1 << (adbKeyCode & 7))
        if down {
            bytes[byteIdx] |= mask
        } else {
            bytes[byteIdx] &= ~mask
        }
    }

    /// Check whether ADB virtual keycode `adbKeyCode` (`0x00...0x7F`) is set.
    public func isKeyDown(_ adbKeyCode: UInt8) -> Bool {
        let byteIdx = Int(adbKeyCode >> 3)
        guard byteIdx < 16 else { return false }
        return (bytes[byteIdx] & (1 << (adbKeyCode & 7))) != 0
    }

    /// Extract modifier flags from the Classic Mac modifier ADB bits (`0x37..0x3B`).
    public var modifiers: ANAModifierFlags {
        var flags: ANAModifierFlags = []
        if isKeyDown(0x37) { flags.insert(.command) }
        if isKeyDown(0x38) { flags.insert(.shift) }
        if isKeyDown(0x39) { flags.insert(.capsLock) }
        if isKeyDown(0x3A) { flags.insert(.option) }
        if isKeyDown(0x3B) { flags.insert(.control) }
        return flags
    }
}

/// A mouse or keyboard event for the Mac that is controlled (opcode `0x20`).
///
/// From `Remote Desktop` `FUN_00062de8 @ 0x00062de8` and `ARD Agent` `FUN_0001b568 @ 0x0001b568`.
///
/// Wire layout:
/// - `+0..+1`: `0x0000` reserved
/// - `+2..+3`: `what` (`ANAEventKind` `UInt16` BE)
/// - `+4..+7`: `message` (`UInt32` BE; for keys: `0x00020000 | (adbKeyCode << 8) | macRomanChar`)
/// - `+8..+9`: `where.v` (`y: Int16` BE — QuickDraw vertical first!)
/// - `+10..+11`: `where.h` (`x: Int16` BE — QuickDraw horizontal second!)
/// - `+12..+15`: `keyboardType` (`UInt32` BE, Carbon `'kbdt'`, e.g. `40` ANSI)
/// - `+16..+17`: `btnState` (`UInt16` BE: `0x0080` when mouse button UP, `0x0000` when DOWN)
/// - `+18..+33`: `keyMap` (`16` B Classic Mac `GetKeys()` bitmap)
/// - `+34..+37`: `sequence` (`UInt32` BE strictly increasing per-session counter)
/// - `+38..+39`: `controlState` (`UInt16` BE: `1` = controlling inside window, `2` = outside)
/// - `+40..+47`: zero padding **only** when encrypted as 48 B (3 × 16 B AES-128-ECB) for ARD 1.2 DHEX
public struct ANAInputEvent: Sendable, Equatable {
    public let what: ANAEventKind
    public let message: UInt32
    public let location: ANAQuickDrawPoint
    public let keyboardType: UInt32
    public let mouseButtonDown: Bool
    public let keyMap: ANAKeyMap
    public let sequence: UInt32
    public let controlState: UInt16

    public init(
        what: ANAEventKind,
        message: UInt32 = 0,
        location: ANAQuickDrawPoint,
        keyboardType: UInt32 = 40,
        mouseButtonDown: Bool = false,
        keyMap: ANAKeyMap = ANAKeyMap(),
        sequence: UInt32 = 1,
        controlState: UInt16 = 1
    ) {
        self.what = what
        self.message = message
        self.location = location
        self.keyboardType = keyboardType
        self.mouseButtonDown = mouseButtonDown
        self.keyMap = keyMap
        self.sequence = sequence
        self.controlState = controlState
    }

    /// Construct a keyboard event using authentic `(0x02 << 16) | (adbKeyCode << 8) | macRomanChar` encoding.
    public static func key(
        kind: ANAEventKind,
        adbKeyCode: UInt8,
        macRomanChar: UInt8,
        location: ANAQuickDrawPoint = ANAQuickDrawPoint(v: 0, h: 0),
        modifiers: ANAModifierFlags = [],
        sequence: UInt32 = 1
    ) -> ANAInputEvent {
        let msg = UInt32(0x0002_0000) | (UInt32(adbKeyCode) << 8) | UInt32(macRomanChar)
        let keyMap = ANAKeyMap(modifiers: modifiers, pressedKeyCode: kind == .keyUp ? nil : adbKeyCode)
        return ANAInputEvent(
            what: kind,
            message: msg,
            location: location,
            mouseButtonDown: false,
            keyMap: keyMap,
            sequence: sequence,
            controlState: 1
        )
    }

    /// Extract the ADB virtual keycode (`(message >> 8) & 0xFF`) for key events.
    public var adbKeyCode: UInt8 { UInt8((message >> 8) & 0xFF) }
    /// Extract the MacRoman character code (`message & 0xFF`) for key events.
    public var macRomanChar: UInt8 { UInt8(message & 0xFF) }
}

/// High-level mouse action convenience struct translated into authentic `0x20` `ANAInputEvent`s.
public struct ANAMouseEvent: Sendable, Equatable {
    public enum Action: UInt8, Sendable, Equatable {
        case move = 0
        case buttonDown = 1
        case buttonUp = 2
    }

    public let x: UInt16
    public let y: UInt16
    public let action: Action
    public let buttonMask: UInt8
    public let modifiers: ANAModifierFlags

    public init(
        x: UInt16,
        y: UInt16,
        action: Action,
        buttonMask: UInt8 = 0,
        modifiers: ANAModifierFlags = []
    ) {
        self.x = x
        self.y = y
        self.action = action
        self.buttonMask = buttonMask
        self.modifiers = modifiers
    }

    /// Convert to the matching `0x20` `ANAInputEvent` packet.
    public func toInputEvent(sequence: UInt32) -> ANAInputEvent {
        let what: ANAEventKind
        let isDown: Bool
        switch action {
        case .move: (what, isDown) = (.nullOrMouseMove, (buttonMask & 0x01) != 0)
        case .buttonDown: (what, isDown) = (.mouseDown, true)
        case .buttonUp: (what, isDown) = (.mouseUp, false)
        }
        return ANAInputEvent(
            what: what,
            location: ANAQuickDrawPoint(x: Int16(clamping: Int(x)), y: Int16(clamping: Int(y))),
            mouseButtonDown: isDown,
            keyMap: ANAKeyMap(modifiers: modifiers),
            sequence: sequence
        )
    }
}

/// High-level Classic Mac ADB keyboard event convenience struct translated into authentic `0x20` `ANAInputEvent`s
/// (*Inside Macintosh: Macintosh Toolbox Essentials*, Ch. 2 Fig. 2-10 pp. 2-43–2-44).
public struct ANAKeyEvent: Sendable, Equatable {
    public enum Action: UInt8, Sendable, Equatable {
        case keyDown = 1
        case keyUp = 2
        case autoKey = 3
    }

    /// Standard Classic Mac ADB virtual key codes (*Inside Macintosh*, Fig. 2-10).
    public enum ADBKeyCode {
        public static let returnKey: UInt8 = 0x24
        public static let tab: UInt8 = 0x30
        public static let space: UInt8 = 0x31
        public static let delete: UInt8 = 0x33
        public static let escape: UInt8 = 0x35
        public static let command: UInt8 = 0x37
        public static let shift: UInt8 = 0x38
        public static let capsLock: UInt8 = 0x39
        public static let option: UInt8 = 0x3A
        public static let control: UInt8 = 0x3B
        public static let leftArrow: UInt8 = 0x7B
        public static let rightArrow: UInt8 = 0x7C
        public static let downArrow: UInt8 = 0x7D
        public static let upArrow: UInt8 = 0x7E
    }

    public let virtualKeyCode: UInt8
    public let macRomanChar: UInt8
    public let action: Action
    public let modifiers: ANAModifierFlags

    public init(
        virtualKeyCode: UInt8,
        macRomanChar: UInt8,
        action: Action = .keyDown,
        modifiers: ANAModifierFlags = []
    ) {
        self.virtualKeyCode = virtualKeyCode
        self.macRomanChar = macRomanChar
        self.action = action
        self.modifiers = modifiers
    }

    /// Convert to an authentic `0x20` `ANAInputEvent`.
    public func toInputEvent(location: ANAQuickDrawPoint = ANAQuickDrawPoint(v: 0, h: 0), sequence: UInt32) -> ANAInputEvent {
        let kind: ANAEventKind = {
            switch action {
            case .keyDown: return .keyDown
            case .keyUp: return .keyUp
            case .autoKey: return .autoKey
            }
        }()
        return ANAInputEvent.key(
            kind: kind,
            adbKeyCode: virtualKeyCode,
            macRomanChar: macRomanChar,
            location: location,
            modifiers: modifiers,
            sequence: sequence
        )
    }

    /// Map a printable US-ANSI ASCII character byte to its Classic Mac ADB virtual keycode
    /// (*Inside Macintosh: Macintosh Toolbox Essentials*, Ch. 2 Fig. 2-10).
    public static func adbKeyCode(forASCII byte: UInt8) -> UInt8 {
        let lower: UInt8 = (byte >= 0x41 && byte <= 0x5A) ? (byte + 32) : byte
        switch lower {
        case UInt8(ascii: "a"): return 0x00
        case UInt8(ascii: "s"): return 0x01
        case UInt8(ascii: "d"): return 0x02
        case UInt8(ascii: "f"): return 0x03
        case UInt8(ascii: "h"): return 0x04
        case UInt8(ascii: "g"): return 0x05
        case UInt8(ascii: "z"): return 0x06
        case UInt8(ascii: "x"): return 0x07
        case UInt8(ascii: "c"): return 0x08
        case UInt8(ascii: "v"): return 0x09
        case UInt8(ascii: "b"): return 0x0B
        case UInt8(ascii: "q"): return 0x0C
        case UInt8(ascii: "w"): return 0x0D
        case UInt8(ascii: "e"): return 0x0E
        case UInt8(ascii: "r"): return 0x0F
        case UInt8(ascii: "y"): return 0x10
        case UInt8(ascii: "t"): return 0x11
        case UInt8(ascii: "1"), UInt8(ascii: "!"): return 0x12
        case UInt8(ascii: "2"), UInt8(ascii: "@"): return 0x13
        case UInt8(ascii: "3"), UInt8(ascii: "#"): return 0x14
        case UInt8(ascii: "4"), UInt8(ascii: "$"): return 0x15
        case UInt8(ascii: "6"), UInt8(ascii: "^"): return 0x16
        case UInt8(ascii: "5"), UInt8(ascii: "%"): return 0x17
        case UInt8(ascii: "="), UInt8(ascii: "+"): return 0x18
        case UInt8(ascii: "9"), UInt8(ascii: "("): return 0x19
        case UInt8(ascii: "7"), UInt8(ascii: "&"): return 0x1A
        case UInt8(ascii: "-"), UInt8(ascii: "_"): return 0x1B
        case UInt8(ascii: "8"), UInt8(ascii: "*"): return 0x1C
        case UInt8(ascii: "0"), UInt8(ascii: ")"): return 0x1D
        case UInt8(ascii: "]"), UInt8(ascii: "}"): return 0x1E
        case UInt8(ascii: "o"): return 0x1F
        case UInt8(ascii: "u"): return 0x20
        case UInt8(ascii: "["), UInt8(ascii: "{"): return 0x21
        case UInt8(ascii: "i"): return 0x22
        case UInt8(ascii: "p"): return 0x23
        case 0x0D, 0x0A: return ADBKeyCode.returnKey
        case UInt8(ascii: "l"): return 0x25
        case UInt8(ascii: "j"): return 0x26
        case UInt8(ascii: "'"), UInt8(ascii: "\""): return 0x27
        case UInt8(ascii: "k"): return 0x28
        case UInt8(ascii: ";"), UInt8(ascii: ":"): return 0x29
        case UInt8(ascii: "\\"), UInt8(ascii: "|"): return 0x2A
        case UInt8(ascii: ","), UInt8(ascii: "<"): return 0x2B
        case UInt8(ascii: "/"), UInt8(ascii: "?"): return 0x2C
        case UInt8(ascii: "n"): return 0x2D
        case UInt8(ascii: "m"): return 0x2E
        case UInt8(ascii: "."), UInt8(ascii: ">"): return 0x2F
        case 0x09: return ADBKeyCode.tab
        case 0x20: return ADBKeyCode.space
        case UInt8(ascii: "`"), UInt8(ascii: "~"): return 0x32
        case 0x08, 0x7F: return ADBKeyCode.delete
        case 0x1B: return ADBKeyCode.escape
        default: return 0x00
        }
    }
}

// MARK: - Codec

extension ANAWireCodec {

    /// Encode opcode `0x20` Input Event (`40` B cleartext when `cipher == nil`, or `48` B
    /// AES-128-ECB when `cipher != nil` for ARD 1.2 DHEX sessions; `Remote Desktop @ 0x00062de8`).
    public static func encodeInputEvent(
        _ event: ANAInputEvent,
        cipher: ANACrypto.AES128ECB? = nil
    ) throws -> Data {
        let size = (cipher != nil) ? ANAConstants.encryptedInputEventSize : ANAConstants.cleartextInputEventSize
        var out = Data(repeating: 0, count: size)
        writeBE16(&out, at: 2, event.what.rawValue)
        writeBE32(&out, at: 4, event.message)
        // QuickDraw Point: v (Y) at +8..+9, h (X) at +10..+11.
        writeBE16(&out, at: 8, UInt16(bitPattern: event.location.v))
        writeBE16(&out, at: 10, UInt16(bitPattern: event.location.h))
        writeBE32(&out, at: 12, event.keyboardType)
        // Mac EventModifiers `btnState` (0x0080) is SET when mouse button is UP, CLEAR when DOWN.
        writeBE16(&out, at: 16, event.mouseButtonDown ? 0x0000 : 0x0080)
        out.replaceSubrange(18..<34, with: event.keyMap.bytes)
        writeBE32(&out, at: 34, event.sequence)
        writeBE16(&out, at: 38, event.controlState)

        if let cipher {
            guard let encrypted = cipher.encryptECB(out) else {
                throw ANAWireError.cryptoError("AES-128-ECB encryption of 0x20 input event failed")
            }
            return encrypted
        }
        return out
    }
}
