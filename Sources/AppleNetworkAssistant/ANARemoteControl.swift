// ANARemoteControl.swift
// AppleNetworkAssistant
//
// Shared Classic Mac ADB virtual keycode mapper, remote screenshot capture, and
// high-level mouse/keyboard gesture helpers for Apple Network Assistant (ANA 3.6–4.0)
// and Apple Remote Desktop (ARD 1.0–1.2) `NetCommander` sessions.
//
// Reused across AfterTalkCLI (`aft ana screenshot` / `aft ana input`),
// AfterTalkMCP (`ana_screenshot` / `ana_input`), and AfterTalkGUI so no frontend
// duplicates ADB keycode tables, PNG encoding, or multi-step gesture synthesis.
//
// Authoritative references:
// - *Inside Macintosh: Toolbox Essentials* (1992), Chapter 2 (Event Manager),
//   Figure 2-10 "Virtual key codes for the Apple Extended Keyboard" (US ANSI `KCHR`).
// - *Inside Macintosh: Text* (1993), Appendix B "Mac OS Roman Character Encoding".
// - `docs/reverse-engineering/01-ana-ard.md` — `NetCommander` screen sharing
//   (`0x23` control, `0x03` tile/rect/CLUT stream, `0x05` ARQ) and unified input (`0x20`).

public import Foundation
import ClassicMacFormats
public import Utilities

// MARK: - Classic Mac ADB Virtual Keycode & Modifier Mapper

/// Result of resolving a human-readable key name or ASCII character into Classic Mac
/// Event Manager fields (*Inside Macintosh: Toolbox Essentials*, Fig. 2-10).
public struct ANAResolvedKey: Sendable, Equatable {
    /// Classic Mac ADB virtual key code (`0x00...0x7F`).
    public let virtualKeyCode: UInt8
    /// MacRoman character code placed in the low byte of the EventRecord `message` field.
    public let macRomanChar: UInt8
    /// Additional modifier flags implied by the character (for example, `.shift` for `'A'` or `'!'`).
    public let impliedModifiers: ANAModifierFlags

    public init(
        virtualKeyCode: UInt8,
        macRomanChar: UInt8,
        impliedModifiers: ANAModifierFlags = []
    ) {
        self.virtualKeyCode = virtualKeyCode
        self.macRomanChar = macRomanChar
        self.impliedModifiers = impliedModifiers
    }
}

/// Result of planning a host clipboard string into Classic Mac OS US-ANSI ADB keystrokes.
///
/// Used by ``ANASession/typeClipboardText(_:interKeyDelay:location:)`` as a universal fallback
/// when pushing text to Classic Macs over ANA (which has no native clipboard-transfer opcode)
/// or System 6 hosts without Program Linking / Timbuktu Service 4.
public struct ANAClipboardKeystrokePlan: Sendable, Equatable {
    /// Ordered sequence of US-ANSI ADB keystrokes to transmit via opcode `0x20`.
    public let keystrokes: [ANAResolvedKey]
    /// Number of input scalars that could not be mapped to a single US-ANSI keystroke and were skipped.
    public let skippedCount: Int

    /// Creates a planned clipboard keystroke sequence.
    public init(keystrokes: [ANAResolvedKey], skippedCount: Int) {
        self.keystrokes = keystrokes
        self.skippedCount = skippedCount
    }
}

/// Summary returned by ``ANASession/typeClipboardText(_:interKeyDelay:location:)``.
public struct ANAClipboardTypeResult: Sendable, Equatable {
    /// Total ADB keystroke press/release pairs transmitted to the remote Mac.
    public let keystrokesSent: Int
    /// Number of unsupported Unicode scalars skipped cleanly during typing.
    public let skippedCount: Int

    /// Creates a clipboard typing summary.
    public init(keystrokesSent: Int, skippedCount: Int) {
        self.keystrokesSent = keystrokesSent
        self.skippedCount = skippedCount
    }
}

/// Finds the key codes of a Mac keyboard for key names and for text.
///
/// They are ADB virtual key codes of the US keyboard (`KCHR` resource ID 0; *Inside Macintosh*, Fig. 2-10).
public enum ANAAdbKeyMapper {
    /// Parse an array of modifier names (`command`/`cmd`, `shift`, `option`/`opt`/`alt`,
    /// `control`/`ctrl`, `caps`/`capslock`) into ``ANAModifierFlags``.
    public static func parseModifiers(_ names: [String]) throws -> ANAModifierFlags {
        var flags: ANAModifierFlags = []
        for raw in names {
            let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !norm.isEmpty else { continue }
            switch norm {
            case "command", "cmd", "meta", "super":
                flags.insert(.command)
            case "shift":
                flags.insert(.shift)
            case "option", "opt", "alt":
                flags.insert(.option)
            case "control", "ctrl":
                flags.insert(.control)
            case "caps", "capslock", "caps_lock":
                flags.insert(.capsLock)
            default:
                throw ANAClientError.wireError(.invalidField(
                    "Unknown Classic Mac modifier '\(raw)'. Expected command, shift, option, control, or capslock."
                ))
            }
        }
        return flags
    }

    /// Resolve a named key (e.g. `"return"`, `"tab"`, `"escape"`, `"delete"`, `"up"`, `"f1"`)
    /// or single ASCII character (e.g. `"a"`, `"O"`, `"-"`) into an ``ANAResolvedKey``.
    public static func resolveKey(_ keyName: String) throws -> ANAResolvedKey {
        let trimmed = keyName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            // Preserve literal space if caller passed `" "`
            if keyName == " " {
                return ANAResolvedKey(virtualKeyCode: ANAKeyEvent.ADBKeyCode.space, macRomanChar: 0x20)
            }
            throw ANAClientError.wireError(.invalidField("Key name cannot be empty."))
        }

        // Check curated Classic Mac special key combos first (e.g. "cmd+shift+3", "cmd+opt+esc",
        // "cmd+power", "cmd+tab", "help", "clear", "del", "f1".."f15").
        if let combo = ClassicMacSpecialKeyCombo.parse(trimmed) {
            return ANAResolvedKey(
                virtualKeyCode: combo.adbKeyCode,
                macRomanChar: combo.macRomanChar,
                impliedModifiers: ANAModifierFlags(rawValue: combo.modifiers.rawValue)
            )
        }

        // Named special keys (Classic Mac ADB virtual key codes, Inside Macintosh Fig. 2-10)
        if let named = ClassicMacSpecialKeyCombo.resolveNamedKey(trimmed) {
            return ANAResolvedKey(
                virtualKeyCode: named.adbKeyCode,
                macRomanChar: named.macRomanChar
            )
        }

        // Single character lookup (use original character to preserve uppercase/shift distinction)
        if keyName.count == 1, let ch = keyName.first, let resolved = resolveCharacter(ch) {
            return resolved
        }
        if trimmed.count == 1, let ch = trimmed.first, let resolved = resolveCharacter(ch) {
            return resolved
        }

        throw ANAClientError.wireError(.invalidField("Unsupported Classic Mac key '\(keyName)'."))
    }

    /// Resolve a single ASCII character into its US-ANSI ADB virtual key code, MacRoman byte,
    /// and whether `.shift` must be asserted (*Inside Macintosh: Toolbox Essentials*, Fig. 2-10).
    public static func resolveCharacter(_ ch: Character) -> ANAResolvedKey? {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else {
            return nil
        }
        switch scalar.value {
        case 0x0A, 0x0D:
            return ANAResolvedKey(virtualKeyCode: ANAKeyEvent.ADBKeyCode.returnKey, macRomanChar: 0x0D)
        case 0x09:
            return ANAResolvedKey(virtualKeyCode: ANAKeyEvent.ADBKeyCode.tab, macRomanChar: 0x09)
        case 0x20:
            return ANAResolvedKey(virtualKeyCode: ANAKeyEvent.ADBKeyCode.space, macRomanChar: 0x20)
        default:
            break
        }

        if let entry = usAnsiTable[ch] {
            return ANAResolvedKey(
                virtualKeyCode: entry.code,
                macRomanChar: UInt8(scalar.value & 0xFF),
                impliedModifiers: entry.shifted ? .shift : []
            )
        }
        return nil
    }

    /// US-ANSI Apple Extended Keyboard ADB virtual key codes (*Inside Macintosh*, Fig. 2-10).
    private static let usAnsiTable: [Character: (code: UInt8, shifted: Bool)] = [
        // Lowercase letters
        "a": (0x00, false), "s": (0x01, false), "d": (0x02, false), "f": (0x03, false),
        "h": (0x04, false), "g": (0x05, false), "z": (0x06, false), "x": (0x07, false),
        "c": (0x08, false), "v": (0x09, false), "b": (0x0B, false), "q": (0x0C, false),
        "w": (0x0D, false), "e": (0x0E, false), "r": (0x0F, false), "y": (0x10, false),
        "t": (0x11, false), "o": (0x1F, false), "u": (0x20, false), "i": (0x22, false),
        "p": (0x23, false), "l": (0x25, false), "j": (0x26, false), "k": (0x28, false),
        "n": (0x2D, false), "m": (0x2E, false),
        // Uppercase letters
        "A": (0x00, true), "S": (0x01, true), "D": (0x02, true), "F": (0x03, true),
        "H": (0x04, true), "G": (0x05, true), "Z": (0x06, true), "X": (0x07, true),
        "C": (0x08, true), "V": (0x09, true), "B": (0x0B, true), "Q": (0x0C, true),
        "W": (0x0D, true), "E": (0x0E, true), "R": (0x0F, true), "Y": (0x10, true),
        "T": (0x11, true), "O": (0x1F, true), "U": (0x20, true), "I": (0x22, true),
        "P": (0x23, true), "L": (0x25, true), "J": (0x26, true), "K": (0x28, true),
        "N": (0x2D, true), "M": (0x2E, true),
        // Digits
        "1": (0x12, false), "2": (0x13, false), "3": (0x14, false), "4": (0x15, false),
        "6": (0x16, false), "5": (0x17, false), "9": (0x19, false), "7": (0x1A, false),
        "8": (0x1C, false), "0": (0x1D, false),
        // Shifted digits
        "!": (0x12, true), "@": (0x13, true), "#": (0x14, true), "$": (0x15, true),
        "^": (0x16, true), "%": (0x17, true), "(": (0x19, true), "&": (0x1A, true),
        "*": (0x1C, true), ")": (0x1D, true),
        // Punctuation (unshifted)
        "=": (0x18, false), "-": (0x1B, false), "]": (0x1E, false), "[": (0x21, false),
        "'": (0x27, false), ";": (0x29, false), "\\": (0x2A, false), ",": (0x2B, false),
        "/": (0x2C, false), ".": (0x2F, false), "`": (0x32, false),
        // Punctuation (shifted)
        "+": (0x18, true), "_": (0x1B, true), "}": (0x1E, true), "{": (0x21, true),
        "\"": (0x27, true), ":": (0x29, true), "|": (0x2A, true), "<": (0x2B, true),
        "?": (0x2C, true), ">": (0x2F, true), "~": (0x32, true),
    ]

    /// Direct US-ANSI Option / Option+Shift MacRoman keystrokes (`KCHR` ID 0, *Inside Macintosh: Text* App. B).
    private static let usAnsiOptionTable: [UnicodeScalar: (code: UInt8, macRoman: UInt8, shifted: Bool)] = [
        "\u{00A9}": (0x05, 0xA9, false), // © Option+G
        "\u{2122}": (0x13, 0xAA, false), // ™ Option+2
        "\u{00AE}": (0x0F, 0xA8, false), // ® Option+R
        "\u{2022}": (0x1C, 0xA5, false), // • Option+8
        "\u{20AC}": (0x13, 0xDB, true),  // € Option+Shift+2 (Mac OS 8.5+)
        "\u{00A3}": (0x14, 0xA3, false), // £ Option+3
        "\u{00A2}": (0x15, 0xA2, false), // ¢ Option+4
        "\u{00A7}": (0x16, 0xA4, false), // § Option+6
        "\u{00B6}": (0x1A, 0xA6, false), // ¶ Option+7
        "\u{00B0}": (0x1C, 0xA1, true),  // ° Option+Shift+8
        "\u{00B1}": (0x18, 0xB1, true),  // ± Option+Shift+=
        "\u{2013}": (0x1B, 0xD0, false), // – en-dash Option+-
        "\u{2014}": (0x1B, 0xD1, true),  // — em-dash Option+Shift+-
        "\u{201C}": (0x21, 0xD2, false), // “ Option+[
        "\u{201D}": (0x21, 0xD3, true),  // ” Option+Shift+[
        "\u{2018}": (0x1E, 0xD4, false), // ‘ Option+]
        "\u{2019}": (0x1E, 0xD5, true),  // ’ Option+Shift+]
        "\u{2026}": (0x29, 0xC9, false), // … Option+;
    ]

    /// Converts arbitrary host UTF-8 clipboard text into a safe Classic Mac US-ANSI keystroke plan.
    ///
    /// Normalizes `\r\n` and `\n` to Classic Mac Return (`0x24`/`0x0D`), preserves `\t` and
    /// printable ASCII, maps common typographic MacRoman symbols (`©`, `™`, `•`, `€`, smart quotes,
    /// dashes, ellipsis) to their direct US-ANSI `Option`/`Option+Shift` keys, converts non-breaking
    /// spaces (`U+00A0`) to regular space, and cleanly skips any unmappable scalars (recording the
    /// skip count rather than aborting mid-paste).
    public static func planClipboardKeystrokes(_ text: String) -> ANAClipboardKeystrokePlan {
        let normalized = MacClipboardCodec.normalizeLineEndingsToCR(text)
        var keys: [ANAResolvedKey] = []
        keys.reserveCapacity(normalized.unicodeScalars.count)
        var skipped = 0

        for scalar in normalized.unicodeScalars {
            if scalar == "\u{00A0}" {
                keys.append(ANAResolvedKey(virtualKeyCode: ANAKeyEvent.ADBKeyCode.space, macRomanChar: 0x20))
                continue
            }
            if let resolved = resolveCharacter(Character(scalar)) {
                keys.append(resolved)
                continue
            }
            if let opt = usAnsiOptionTable[scalar] {
                var mods: ANAModifierFlags = [.option]
                if opt.shifted { mods.insert(.shift) }
                keys.append(ANAResolvedKey(
                    virtualKeyCode: opt.code,
                    macRomanChar: opt.macRoman,
                    impliedModifiers: mods
                ))
                continue
            }
            skipped += 1
        }
        return ANAClipboardKeystrokePlan(keystrokes: keys, skippedCount: skipped)
    }
}

// MARK: - Screenshot Capture Result

/// Captured remote Classic Mac screenshot encoded as lossless PNG along with
/// framebuffer geometry, cursor coordinates, and stream update counts.
public struct ANAScreenshotCapture: Sendable, Equatable {
    /// Original remote display width in pixels.
    public let width: Int
    /// Original remote display height in pixels.
    public let height: Int
    /// Output PNG width in pixels (equals `width` unless downscaled via `maxWidth`/`maxHeight`).
    public let outputWidth: Int
    /// Output PNG height in pixels (equals `height` unless downscaled via `maxWidth`/`maxHeight`).
    public let outputHeight: Int
    /// Effective color depth reported by the remote framebuffer (`1`, `2`, `4`, `8`, or `16`).
    public let bitDepth: UInt16
    /// Number of `0x03` frame packets applied during this capture window.
    public let framesApplied: Int
    /// Cumulative number of 32×32 tiles or legacy rects composited during this capture window.
    public let tilesUpdated: Int
    /// Last reported remote cursor coordinates (`h == -10000` when hidden/unreported).
    public let cursorPosition: ANAQuickDrawPoint
    /// Whether the remote cursor is visible.
    public let cursorVisible: Bool
    /// Whether the remote Screen Curtain is engaged.
    public let isScreenLocked: Bool
    /// Whether the whole screen had arrived. Otherwise the areas that had not are gray.
    public let isComplete: Bool
    /// Lossless 8-bit RGBA PNG bytes (`ISO/IEC 15948` / `RFC 2083`).
    public let pngData: Data

    public init(
        width: Int,
        height: Int,
        outputWidth: Int,
        outputHeight: Int,
        bitDepth: UInt16,
        framesApplied: Int,
        tilesUpdated: Int,
        cursorPosition: ANAQuickDrawPoint,
        cursorVisible: Bool,
        isScreenLocked: Bool,
        isComplete: Bool = true,
        pngData: Data
    ) {
        self.width = width
        self.height = height
        self.outputWidth = outputWidth
        self.outputHeight = outputHeight
        self.bitDepth = bitDepth
        self.framesApplied = framesApplied
        self.tilesUpdated = tilesUpdated
        self.cursorPosition = cursorPosition
        self.cursorVisible = cursorVisible
        self.isScreenLocked = isScreenLocked
        self.isComplete = isComplete
        self.pngData = pngData
    }
}

// MARK: - High-Level Remote Screenshot & Input Helpers on ANASession

extension ANASession {
    /// Capture a PNG screenshot from this authenticated ANA/ARD workstation session.
    ///
    /// If no opcode `0x23` screen-sharing stream is active yet (or if `controlMode == .control`
    /// is requested while currently in `.observe`), negotiates a screen stream and waits for the
    /// whole first picture, and then until `settleDuration` passes after the last received frame.
    /// A slow Mac can need longer than `timeout` for it: then ``ANAScreenshotCapture/isComplete`` is
    /// `false`, or this throws if nothing has arrived at all. When `keepObserving` is `false` (default for
    /// one-shot captures), sends `0x23 sub=3` (`stopObserving`) before returning.
    ///
    /// When a screen stream is already active (persistent observe/control session), optionally
    /// sends `0x23 sub=0x0C` (`requestDirtyRect`) and waits briefly for incremental updates
    /// before encoding the latest composited ``ANAFramebuffer`` to PNG.
    public func captureScreenshot(
        controlMode: ANAScreenControlMode = .observe,
        useTileProtocol: Bool? = nil,
        timeout: Duration = .seconds(4),
        settleDuration: Duration = .milliseconds(250),
        maxWidth: Int? = nil,
        maxHeight: Int? = nil,
        keepObserving: Bool = false,
        requestRefresh: Bool = false
    ) async throws -> ANAScreenshotCapture {
        let needsUpgrade = isObserving && controlMode != .observe && screenControlMode == .observe
        if !isObserving || needsUpgrade {
            if needsUpgrade {
                try? await stopObserving()
            }
            _ = try await startObserving(
                controlMode: controlMode,
                useTileProtocol: useTileProtocol,
                scaleToThumbnail: false
            )
            // Trigger an immediate full-screen refresh for agents that wait for a dirty-rect request.
            try? await requestDirtyRect()
        } else if requestRefresh {
            try await requestDirtyRect()
        }

        let startGen = currentFramebuffer?.generation ?? 0
        let startTiles = totalScreenTilesApplied
        var lastGen = startGen
        var framesApplied = 0
        // A picture that is there already, from before or from the lines above, only has to settle: a still screen sends
        // nothing more.
        var lastUpdateTime: ContinuousClock.Instant? = screenPictureComplete && !requestRefresh ? .now : nil
        let deadline = ContinuousClock.now + timeout

        while ContinuousClock.now < deadline {
            guard !isClosed else { throw ANAClientError.sessionClosed }
            guard isObserving else { break }
            let gen = currentFramebuffer?.generation ?? 0
            if gen != lastGen {
                // Another window or tool may have started the screen again. Its new picture counts from 0.
                framesApplied += Int(gen > lastGen ? gen - lastGen : gen)
                lastGen = gen
                lastUpdateTime = ContinuousClock.now
            } else if screenPictureComplete, let lastUpdate = lastUpdateTime,
                      ContinuousClock.now - lastUpdate >= settleDuration {
                // Burst of tile/rect packets has settled after receiving >= 1 update.
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        let isComplete = screenPictureComplete
        let tilesUpdated = max(0, totalScreenTilesApplied - startTiles)
        let snapshotFB = currentFramebuffer

        if !keepObserving {
            try? await stopObserving()
        }

        // The areas that have not arrived are gray. Without any, it would be a picture of nothing.
        guard let fb = snapshotFB, isComplete || fb.generation > 0 else {
            throw ANAClientError.timeout("The workstation has not sent its screen. Try again with a longer timeout")
        }

        let pngData: Data
        let outW: Int
        let outH: Int
        // A limit that is not given does not limit.
        let widthLimit = min(maxWidth ?? fb.width, fb.width), heightLimit = min(maxHeight ?? fb.height, fb.height)
        if widthLimit < fb.width || heightLimit < fb.height {
            let thumb = fb.makeThumbnail(maxWidth: widthLimit, maxHeight: heightLimit)
            guard let encoded = MacIconParser.MacIcon(width: thumb.width, height: thumb.height, rgba: Data(thumb.rgba)).toPNG() else {
                throw ANAClientError.wireError(.invalidField("Failed to encode remote thumbnail PNG"))
            }
            pngData = encoded
            outW = thumb.width
            outH = thumb.height
        } else {
            guard let encoded = fb.toPNG() else {
                throw ANAClientError.wireError(.invalidField("Failed to encode remote framebuffer PNG"))
            }
            pngData = encoded
            outW = fb.width
            outH = fb.height
        }

        return ANAScreenshotCapture(
            width: fb.width,
            height: fb.height,
            outputWidth: outW,
            outputHeight: outH,
            bitDepth: fb.bitDepth,
            framesApplied: framesApplied,
            tilesUpdated: tilesUpdated,
            cursorPosition: fb.cursorPosition,
            cursorVisible: fb.cursorVisible,
            isScreenLocked: fb.isScreenLocked,
            isComplete: isComplete,
            pngData: pngData
        )
    }

    /// Move the remote cursor to QuickDraw pixel coordinates `(x, y)` via opcode `0x20`.
    public func sendMove(
        x: UInt16,
        y: UInt16,
        modifiers: ANAModifierFlags = []
    ) async throws {
        try await sendMouseEvent(ANAMouseEvent(x: x, y: y, action: .move, buttonMask: 0, modifiers: modifiers))
    }

    /// Move the pointer and give the Mac time to follow. The Mac moves it at the next vertical
    /// retrace (1/60 s), and a button press that comes sooner lands where the pointer was before:
    /// clients 3.6.1 and 4.0.3 took a double-click on another spot as a single one.
    private func point(at x: UInt16, _ y: UInt16, modifiers: ANAModifierFlags) async throws {
        try await sendMouseEvent(ANAMouseEvent(x: x, y: y, action: .move, buttonMask: 0, modifiers: modifiers))
        try? await Task.sleep(for: .milliseconds(50))
    }

    /// Perform a single left click (move + buttonDown + buttonUp) at `(x, y)` via opcode `0x20`.
    public func sendClick(
        x: UInt16,
        y: UInt16,
        modifiers: ANAModifierFlags = [],
        holdDuration: Duration = .milliseconds(40)
    ) async throws {
        try await point(at: x, y, modifiers: modifiers)
        try await sendMouseEvent(ANAMouseEvent(x: x, y: y, action: .buttonDown, buttonMask: 1, modifiers: modifiers))
        if holdDuration > .zero {
            try? await Task.sleep(for: holdDuration)
        }
        try await sendMouseEvent(ANAMouseEvent(x: x, y: y, action: .buttonUp, buttonMask: 0, modifiers: modifiers))
    }

    /// Perform a double-click at `(x, y)` via opcode `0x20`: two full clicks, the second within the
    /// Mac's double-click time (`GetDblTime`, 32 ticks by default; *Inside Macintosh: Macintosh
    /// Toolbox Essentials*, Ch. 2).
    public func sendDoubleClick(
        x: UInt16,
        y: UInt16,
        modifiers: ANAModifierFlags = []
    ) async throws {
        try await sendClick(x: x, y: y, modifiers: modifiers)
        try await sendClick(x: x, y: y, modifiers: modifiers)
    }

    /// Perform a pointer drag from `(fromX, fromY)` to `(toX, toY)` in `steps` linear increments.
    public func sendDrag(
        fromX: UInt16,
        fromY: UInt16,
        toX: UInt16,
        toY: UInt16,
        steps: Int = 8,
        modifiers: ANAModifierFlags = []
    ) async throws {
        let clampedSteps = max(1, min(64, steps))
        try await point(at: fromX, fromY, modifiers: modifiers)
        try await sendMouseEvent(ANAMouseEvent(x: fromX, y: fromY, action: .buttonDown, buttonMask: 1, modifiers: modifiers))
        for step in 1...clampedSteps {
            let t = Double(step) / Double(clampedSteps)
            let cx = UInt16(clamping: Int((Double(fromX) + (Double(toX) - Double(fromX)) * t).rounded()))
            let cy = UInt16(clamping: Int((Double(fromY) + (Double(toY) - Double(fromY)) * t).rounded()))
            try await sendMouseEvent(ANAMouseEvent(x: cx, y: cy, action: .move, buttonMask: 1, modifiers: modifiers))
            try? await Task.sleep(for: .milliseconds(15))
        }
        try await sendMouseEvent(ANAMouseEvent(x: toX, y: toY, action: .buttonUp, buttonMask: 0, modifiers: modifiers))
    }

    /// Sends an ordered sequence of Classic Mac ADB key transitions (modifier-down →
    /// key-down → key-up → reverse modifier-up) via opcode `0x20`.
    public func sendKeySequence(
        _ steps: [ClassicMacKeyEventStep],
        stepDelay: Duration = .milliseconds(15),
        location: ANAQuickDrawPoint = ANAQuickDrawPoint(v: 0, h: 0)
    ) async throws {
        for (index, step) in steps.enumerated() {
            try await sendKeyEvent(
                ANAKeyEvent(
                    virtualKeyCode: step.adbKeyCode,
                    macRomanChar: step.macRomanChar,
                    action: step.isKeyUp ? .keyUp : .keyDown,
                    modifiers: ANAModifierFlags(rawValue: step.modifiers.rawValue)
                ),
                at: location
            )
            if stepDelay > .zero && index + 1 < steps.count {
                try? await Task.sleep(for: stepDelay)
            }
        }
    }

    /// Sends a curated Classic Mac special key combination (e.g. `Cmd+Shift+3`,
    /// `Cmd+Opt+Esc`, `Cmd+Power`, `Cmd+Tab`, `F1`–`F15`, `Help`, `Clear`, `Del`)
    /// with proper modifier down/up ordering via opcode `0x20`.
    public func sendSpecialKeyCombo(
        _ combo: ClassicMacSpecialKeyCombo,
        location: ANAQuickDrawPoint = ANAQuickDrawPoint(v: 0, h: 0)
    ) async throws {
        try await sendKeySequence(combo.eventSteps, location: location)
    }

    /// Press and release a named key, special combo (e.g. `"cmd+shift+3"`), or single
    /// ASCII character with optional Classic Mac modifiers in strict modifier down/up order.
    public func sendKeyCombo(
        key: String,
        modifiers: ANAModifierFlags = [],
        location: ANAQuickDrawPoint = ANAQuickDrawPoint(v: 0, h: 0)
    ) async throws -> ANAResolvedKey {
        let resolved = try ANAAdbKeyMapper.resolveKey(key)
        let effectiveModifiers = modifiers.union(resolved.impliedModifiers)
        let steps = ClassicMacKeySequence.build(
            adbKeyCode: resolved.virtualKeyCode,
            macRomanChar: resolved.macRomanChar,
            modifiers: ClassicMacModifiers(rawValue: effectiveModifiers.rawValue)
        )
        try await sendKeySequence(steps, location: location)
        return ANAResolvedKey(
            virtualKeyCode: resolved.virtualKeyCode,
            macRomanChar: resolved.macRomanChar,
            impliedModifiers: effectiveModifiers
        )
    }

    /// Type an ASCII text string character-by-character via opcode `0x20` keyDown/keyUp pairs.
    /// Returns the number of characters transmitted. Types nothing if a character has no key.
    @discardableResult
    public func typeText(
        _ text: String,
        interKeyDelay: Duration = .milliseconds(25),
        location: ANAQuickDrawPoint = ANAQuickDrawPoint(v: 0, h: 0)
    ) async throws -> Int {
        let keys = try text.map { ch in
            // Swift reads a Windows line ending as one character.
            guard let resolved = ANAAdbKeyMapper.resolveCharacter(ch == "\r\n" ? "\n" : ch) else {
                throw ANAClientError.wireError(.invalidField("Unsupported character '\(ch)' in Classic Mac text input."))
            }
            return resolved
        }
        var count = 0
        for resolved in keys {
            try await sendKeyEvent(
                ANAKeyEvent(
                    virtualKeyCode: resolved.virtualKeyCode,
                    macRomanChar: resolved.macRomanChar,
                    action: .keyDown,
                    modifiers: resolved.impliedModifiers
                ),
                at: location
            )
            try await sendKeyEvent(
                ANAKeyEvent(
                    virtualKeyCode: resolved.virtualKeyCode,
                    macRomanChar: resolved.macRomanChar,
                    action: .keyUp,
                    modifiers: resolved.impliedModifiers
                ),
                at: location
            )
            count += 1
            if interKeyDelay > .zero {
                try? await Task.sleep(for: interKeyDelay)
            }
        }
        return count
    }

    /// Type host clipboard text into the remote Classic Mac as US-ANSI ADB keystrokes (opcode `0x20`).
    ///
    /// Designed as the universal clipboard-push fallback for ANA/ARD sessions (which have no native
    /// clipboard opcode) and System 6 / non-Program-Linking Macs. Normalizes `\r\n`/`\n` to Return,
    /// handles tabs and MacRoman typographic symbols via ``ANAAdbKeyMapper/planClipboardKeystrokes(_:)``,
    /// and skips unmappable Unicode scalars cleanly instead of aborting mid-paste. Cancelling stops it
    /// after a whole key, so that none stays pressed on the Mac.
    @discardableResult
    public func typeClipboardText(
        _ text: String,
        interKeyDelay: Duration = .milliseconds(20),
        location: ANAQuickDrawPoint = ANAQuickDrawPoint(v: 0, h: 0)
    ) async throws -> ANAClipboardTypeResult {
        let plan = ANAAdbKeyMapper.planClipboardKeystrokes(text)
        var sent = 0
        for resolved in plan.keystrokes {
            try Task.checkCancellation()
            try await Task {
                for action in [ANAKeyEvent.Action.keyDown, .keyUp] {
                    try await sendKeyEvent(
                        ANAKeyEvent(
                            virtualKeyCode: resolved.virtualKeyCode,
                            macRomanChar: resolved.macRomanChar,
                            action: action,
                            modifiers: resolved.impliedModifiers
                        ),
                        at: location
                    )
                }
            }.value
            sent += 1
            if interKeyDelay > .zero {
                try await Task.sleep(for: interKeyDelay)
            }
        }
        return ANAClipboardTypeResult(keystrokesSent: sent, skippedCount: plan.skippedCount)
    }
}
