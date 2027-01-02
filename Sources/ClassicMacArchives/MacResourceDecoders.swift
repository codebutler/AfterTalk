// MacResourceDecoders.swift
// ClassicMacArchives
//
// Pure-Swift, WASI-safe, strict-memory-safe structured ResEdit decoders for
// Classic Mac OS UI, Menu, Metadata, and String resource types:
// - UI & Menus: 'DLOG', 'DITL', 'ALRT', 'WIND', 'MENU', 'MBAR'
// - Metadata & Strings: 'vers', 'STR ', 'STR#', 'BNDL', 'FREF', 'SIZE', 'cfrg'
//
// Authoritative specifications:
// - Inside Macintosh: Macintosh Toolbox Essentials (Ch. 2 Event Manager / SIZE,
//   Ch. 3 Menu Manager / MENU & MBAR, Ch. 4 Window Manager / WIND,
//   Ch. 6 Dialog Manager / DLOG, DITL, ALRT, Ch. 7 Finder Interface / BNDL, FREF, vers)
// - Inside Macintosh: More Macintosh Toolbox (Ch. 1 Resource Manager / STR , STR#)
// - Inside Macintosh: PowerPC System Software (Ch. 3 Code Fragment Manager / cfrg)
// - Apple Universal Interfaces 3.4.2 RIncludes (Dialogs.r, MacWindows.r, Menus.r,
//   MacTypes.r, Finder.r, Processes.r, CodeFragments.r)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import ClassicMacFormats
import Utilities

// MARK: - Shared Classic Mac Geometry & Color Primitives

/// Classic QuickDraw `Rect` (`top, left, bottom, right` as signed 16-bit big-endian integers).
///
/// Reference: *Inside Macintosh: Imaging With QuickDraw*, Chapter 2 "Basic QuickDraw"
/// (p. 2-36); Universal Interfaces 3.4.2 `MacTypes.h` (`struct Rect`).
public struct MacRect: Sendable, Equatable, Codable {
    /// Top coordinate in QuickDraw local/global pixels.
    public let top: Int16
    /// Left coordinate in QuickDraw local/global pixels.
    public let left: Int16
    /// Bottom coordinate in QuickDraw local/global pixels.
    public let bottom: Int16
    /// Right coordinate in QuickDraw local/global pixels.
    public let right: Int16

    /// Rectangle width (`right - left`, clamped to `>= 0` for layout math).
    public var width: Int { max(0, Int(right) - Int(left)) }

    /// Rectangle height (`bottom - top`, clamped to `>= 0` for layout math).
    public var height: Int { max(0, Int(bottom) - Int(top)) }

    /// Creates a QuickDraw rectangle.
    public init(top: Int16, left: Int16, bottom: Int16, right: Int16) {
        self.top = top
        self.left = left
        self.bottom = bottom
        self.right = right
    }

    /// Reads an 8-byte big-endian QuickDraw `Rect` from `data` at `offset`.
    public static func read(from data: Data, at offset: Int) -> MacRect? {
        guard offset >= 0, data.count - offset >= 8 else { return nil }
        return MacRect(
            top: Int16(bitPattern: data.readUInt16(at: offset)),
            left: Int16(bitPattern: data.readUInt16(at: offset + 2)),
            bottom: Int16(bitPattern: data.readUInt16(at: offset + 4)),
            right: Int16(bitPattern: data.readUInt16(at: offset + 6))
        )
    }

    /// Human-readable QuickDraw coordinate summary (`(left, top)-(right, bottom) [WxH]`).
    public var description: String {
        "(\(left), \(top))-(\(right), \(bottom)) [\(width)x\(height)]"
    }
}

/// Classic QuickDraw `Point` (`v, h` signed 16-bit big-endian integers).
///
/// Reference: *Inside Macintosh: Imaging With QuickDraw*, Chapter 2 (p. 2-35);
/// Universal Interfaces 3.4.2 `MacTypes.h` (`struct Point` — vertical precedes horizontal).
public struct MacPoint: Sendable, Equatable, Codable {
    /// Vertical coordinate (`y`).
    public let v: Int16
    /// Horizontal coordinate (`x`).
    public let h: Int16

    /// Creates a QuickDraw point (`v` first, matching Classic Mac memory order).
    public init(v: Int16, h: Int16) {
        self.v = v
        self.h = h
    }

    /// Reads a 4-byte big-endian QuickDraw `Point` (`v` then `h`) at `offset`.
    public static func read(from data: Data, at offset: Int) -> MacPoint? {
        guard offset >= 0, data.count - offset >= 4 else { return nil }
        return MacPoint(
            v: Int16(bitPattern: data.readUInt16(at: offset)),
            h: Int16(bitPattern: data.readUInt16(at: offset + 2))
        )
    }
}

/// Helpers for reading 48-bit Color QuickDraw `RGBColor` records in ResEdit decoders.
///
/// Reference: *Inside Macintosh: Imaging With QuickDraw*, Chapter 4 "Color QuickDraw"
/// (p. 4-48); Universal Interfaces 3.4.2 `Quickdraw.h` (`struct RGBColor`).
public extension MacRGBColor {
    /// Reads a 6-byte big-endian `RGBColor` at `offset`.
    static func read(from data: Data, at offset: Int) -> MacRGBColor? {
        guard offset >= 0, data.count - offset >= 6 else { return nil }
        return MacRGBColor(
            red16: data.readUInt16(at: offset),
            green16: data.readUInt16(at: offset + 2),
            blue16: data.readUInt16(at: offset + 4)
        )
    }
}

// MARK: - Window ProcID & System 7 Positioning Helpers

/// Shared lookup tables for Classic Mac Window Manager `procID` values and System 7
/// auto-positioning constants shared by `DLOG`, `ALRT`, and `WIND` resources.
///
/// References:
/// - *Inside Macintosh: Macintosh Toolbox Essentials*, Ch. 4 "Window Manager" (pp. 4-10, 4-120)
/// - Universal Interfaces 3.4.2 `RIncludes/Dialogs.r` & `RIncludes/MacWindows.r`
public enum MacWindowTemplateHelpers {
    /// Human-readable name for a Classic Mac WDEF window definition `procID`. The numbers from 1024 are those of the
    /// Appearance Manager (Universal Interfaces 3.4.2 `MacWindows.h`).
    public static func procIDName(_ procID: Int16) -> String {
        switch procID {
        case 0: return "documentProc (0)"
        case 1: return "dBoxProc (1 — Modal Dialog)"
        case 2: return "plainDBox (2 — Plain Box)"
        case 3: return "altDBoxProc (3 — Shadowed Box)"
        case 4: return "noGrowDocProc (4 — Document, No Grow)"
        case 5: return "movableDBoxProc (5 — Movable Modal)"
        case 8: return "zoomDocProc (8 — Zoomable Document)"
        case 12: return "zoomNoGrow (12 — Zoomable, No Grow)"
        case 16: return "rDocProc (16 — Rounded Corners)"
        case 1024: return "kWindowDocumentProc (1024)"
        case 1025: return "kWindowGrowDocumentProc (1025)"
        case 1026: return "kWindowVertZoomDocumentProc (1026)"
        case 1027: return "kWindowVertZoomGrowDocumentProc (1027)"
        case 1028: return "kWindowHorizZoomDocumentProc (1028)"
        case 1029: return "kWindowHorizZoomGrowDocumentProc (1029)"
        case 1030: return "kWindowFullZoomDocumentProc (1030)"
        case 1031: return "kWindowFullZoomGrowDocumentProc (1031)"
        case 1040: return "kWindowPlainDialogProc (1040 — Plain Box)"
        case 1041: return "kWindowShadowDialogProc (1041 — Shadowed Box)"
        case 1042: return "kWindowModalDialogProc (1042 — Modal Dialog)"
        case 1043: return "kWindowMovableModalDialogProc (1043)"
        case 1044: return "kWindowAlertProc (1044 — Alert)"
        case 1045: return "kWindowMovableAlertProc (1045)"
        case 1046: return "kWindowMovableModalGrowProc (1046)"
        case 1057: return "kWindowFloatProc (1057 — Floating Utility)"
        case 1059: return "kWindowFloatGrowProc (1059 — Floating Utility)"
        case 1061: return "kWindowFloatVertZoomProc (1061 — Floating Utility)"
        case 1063: return "kWindowFloatVertZoomGrowProc (1063 — Floating Utility)"
        case 1065: return "kWindowFloatHorizZoomProc (1065 — Floating Utility)"
        case 1067: return "kWindowFloatHorizZoomGrowProc (1067 — Floating Utility)"
        case 1069: return "kWindowFloatFullZoomProc (1069 — Floating Utility)"
        case 1071: return "kWindowFloatFullZoomGrowProc (1071 — Floating Utility)"
        case 1073: return "kWindowFloatSideProc (1073 — Floating, Side Title)"
        case 1075: return "kWindowFloatSideGrowProc (1075 — Floating, Side Title)"
        case 1077: return "kWindowFloatSideVertZoomProc (1077 — Floating, Side Title)"
        case 1079: return "kWindowFloatSideVertZoomGrowProc (1079 — Floating, Side Title)"
        case 1081: return "kWindowFloatSideHorizZoomProc (1081 — Floating, Side Title)"
        case 1083: return "kWindowFloatSideHorizZoomGrowProc (1083 — Floating, Side Title)"
        case 1085: return "kWindowFloatSideFullZoomProc (1085 — Floating, Side Title)"
        case 1087: return "kWindowFloatSideFullZoomGrowProc (1087 — Floating, Side Title)"
        default: return "WDEF \(procID >> 4) var \(procID & 0x0F) (\(procID))"
        }
    }

    /// Returns `true` when the `procID` represents a window with a title bar.
    public static func hasTitleBar(_ procID: Int16) -> Bool {
        switch procID {
        case 1, 2, 3, 1040, 1041, 1042, 1044: return false
        default: return true
        }
    }

    /// Returns `true` when the `procID` uses the Classic Mac double-line modal dialog frame.
    public static func isModalDoubleBorder(_ procID: Int16) -> Bool {
        procID == 1 || procID == 1042 || procID == 1044
    }

    /// Human-readable label for a System 7+ dialog/window auto-positioning word.
    public static func positioningName(_ code: UInt16?) -> String? {
        guard let code else { return nil }
        switch code {
        case 0x0000: return "noAutoCenter (0x0000)"
        case 0x280A: return "centerMainScreen (0x280A)"
        case 0x300A: return "alertPositionMainScreen (0x300A)"
        case 0x380A: return "staggerMainScreen (0x380A)"
        case 0xA80A: return "centerParentWindow (0xA80A)"
        case 0xB00A: return "alertPositionParentWindow (0xB00A)"
        case 0xB80A: return "staggerParentWindow (0xB80A)"
        case 0x680A: return "centerParentWindowScreen (0x680A)"
        case 0x700A: return "alertPositionParentWindowScreen (0x700A)"
        case 0x780A: return "staggerParentWindowScreen (0x780A)"
        default: return "0x\(code.hex(4))"
        }
    }
}

// MARK: - Internal Pure-Swift String & Pascal Helpers

/// Internal WASI-safe helpers for decoding MacRoman Pascal strings and normalizing newlines
/// without relying on `NSString`-bridged Foundation APIs.
internal enum MacResStringHelper {
    /// Decodes a length-prefixed MacRoman Pascal string at `offset`, returning the string
    /// and the next byte offset immediately following the string bytes.
    static func readPascalString(from data: Data, at offset: Int) -> (text: String, nextOffset: Int)? {
        guard offset >= 0, let lenByte = data.byte(at: offset) else { return nil }
        let len = Int(lenByte)
        let start = offset + 1
        guard start <= data.count, len <= data.count - start,
              let slice = data.safeSubdata(offset: start, length: len) else {
            return nil
        }
        let text = MacRomanCodec.decode(slice) ?? String(decoding: slice, as: UTF8.self)
        return (text, start + len)
    }

    /// Normalizes Classic Mac CR (`\r`) and CRLF (`\r\n`) line endings to LF (`\n`) in pure Swift.
    static func normalizeLineEndings(_ input: String) -> String {
        var out = String()
        out.reserveCapacity(input.count)
        let scalars = input.unicodeScalars
        var i = scalars.startIndex
        while i < scalars.endIndex {
            let s = scalars[i]
            if s == "\r" {
                let next = scalars.index(after: i)
                if next < scalars.endIndex && scalars[next] == "\n" {
                    i = next
                }
                out.append("\n")
            } else {
                out.append(Character(s))
            }
            i = scalars.index(after: i)
        }
        return out
    }
}

// MARK: - 'DLOG' Dialog Template

/// Decoded Classic Mac `'DLOG'` (Dialog Template) resource.
///
/// Wire layout (*Inside Macintosh: Macintosh Toolbox Essentials*, Ch. 6 pp. 6-140–6-143;
/// Universal Interfaces 3.4.2 `RIncludes/Dialogs.r` lines 245–276):
/// - `0..7`: `boundsRect` (`Rect`)
/// - `8..9`: `procID` (`Int16`)
/// - `10..11`: `visible` (`UInt8 != 0`, 1 filler byte)
/// - `12..13`: `goAway` (`UInt8 != 0`, 1 filler byte)
/// - `14..17`: `refCon` (`UInt32`)
/// - `18..19`: `ditlID` (`Int16`, resource ID of the associated `'DITL'`)
/// - `20..`: Pascal string `title`
/// - Optional word-aligned `UInt16` System 7 positioning code.
public struct MacDLOGResource: Sendable, Equatable, Codable {
    /// Dialog bounding rectangle in global coordinates.
    public let bounds: MacRect
    /// Window definition procedure ID (`dBoxProc`, `movableDBoxProc`, etc.).
    public let procID: Int16
    /// Whether the dialog is initially visible.
    public let isVisible: Bool
    /// Whether the dialog has a close (go-away) box.
    public let hasGoAway: Bool
    /// Application-defined 32-bit reference constant.
    public let refCon: UInt32
    /// Resource ID of the companion `'DITL'` dialog item list.
    public let ditlID: Int16
    /// Dialog window title (MacRoman).
    public let title: String
    /// Optional System 7 auto-positioning code (`0x280A`, `0x300A`, etc.).
    public let positioning: UInt16?

    /// Human-readable window `procID` name.
    public var procName: String { MacWindowTemplateHelpers.procIDName(procID) }

    /// Human-readable System 7 positioning label, if present.
    public var positioningLabel: String? { MacWindowTemplateHelpers.positioningName(positioning) }

    /// Parses a Classic Mac `'DLOG'` resource payload.
    public static func decode(_ data: Data) -> MacDLOGResource? {
        guard data.count >= 21,
              let bounds = MacRect.read(from: data, at: 0),
              let titleParsed = MacResStringHelper.readPascalString(from: data, at: 20) else {
            return nil
        }
        let procID = Int16(bitPattern: data.readUInt16(at: 8))
        let isVisible = (data.byte(at: 10) ?? 0) != 0
        let hasGoAway = (data.byte(at: 12) ?? 0) != 0
        let refCon = data.readUInt32(at: 14)
        let ditlID = Int16(bitPattern: data.readUInt16(at: 18))

        // System 7 positioning word is word-aligned immediately following the title pstring.
        var posOffset = titleParsed.nextOffset
        if posOffset % 2 != 0 { posOffset += 1 }
        let positioning: UInt16? = (posOffset + 2 <= data.count) ? data.readUInt16(at: posOffset) : nil

        return MacDLOGResource(
            bounds: bounds,
            procID: procID,
            isVisible: isVisible,
            hasGoAway: hasGoAway,
            refCon: refCon,
            ditlID: ditlID,
            title: titleParsed.text,
            positioning: positioning
        )
    }
}

// MARK: - 'DITL' Dialog Item List

/// Decoded Classic Mac `'DITL'` (Dialog Item List) resource.
///
/// Wire layout (*Inside Macintosh: Macintosh Toolbox Essentials*, Ch. 6 pp. 6-143–6-152;
/// Universal Interfaces 3.4.2 `RIncludes/Dialogs.r` lines 132–231):
/// - `0..1`: `countMinusOne` (`UInt16`; `0xFFFF` = 0 items)
/// - Repeated item entries (each word-aligned):
///   - `0..3`: placeholder handle (`UInt32`)
///   - `4..11`: display rectangle (`Rect`)
///   - `12`: `itemType` (bit 7 = `itemDisable`, bits 6..0 = kind code)
///   - `13`: `dataLength` (`UInt8`) + `dataLength` bytes of payload + 0/1 pad byte to even length.
public struct MacDITLResource: Sendable, Equatable, Codable {
    /// Classification of a Classic Mac Dialog Manager item (`itemType & 0x7F`).
    public enum ItemKind: String, Sendable, Equatable, Codable {
        case userItem = "UserItem"
        case helpItem = "HelpItem"
        case button = "Button"
        case checkBox = "CheckBox"
        case radioButton = "RadioButton"
        case control = "Control"
        case staticText = "StaticText"
        case editText = "EditText"
        case icon = "Icon"
        case picture = "Picture"
        case unknown = "Unknown"
    }

    /// A single item inside a `'DITL'` resource.
    public struct Item: Sendable, Equatable, Codable {
        /// 1-based Dialog Manager item number (as passed to `GetDialogItem`).
        public let index: Int
        /// Display rectangle relative to the dialog port's local coordinates.
        public let bounds: MacRect
        /// Raw `itemType` byte (bit 7 = disabled flag, low 7 bits = type code).
        public let rawType: UInt8
        /// Decoded item kind.
        public let kind: ItemKind
        /// Whether item events are enabled (`(rawType & 0x80) == 0`, per `Dialogs.r`).
        public let isEnabled: Bool
        /// Text/title payload for buttons, checkboxes, radio buttons, static text, and edit text.
        public let text: String
        /// Referenced resource ID for `Control` (`CNTL`), `Icon` (`ICON`/`cicn`), `Picture` (`PICT`), or `HelpItem`.
        public let resourceID: Int16?
        /// Optional Help Manager scan kind (`1`=HMScanhdlg, `2`=HMScanhrct, `8`=HMScanAppendhdlg).
        public let helpKind: Int16?

        /// Short single-line summary suitable for tables and wireframe captions.
        public var summary: String {
            switch kind {
            case .button, .checkBox, .radioButton, .staticText, .editText:
                return text.isEmpty ? kind.rawValue : "\(kind.rawValue): \"\(text)\""
            case .control:
                return resourceID.map { "Control (CNTL #\($0))" } ?? "Control"
            case .icon:
                return resourceID.map { "Icon (#\($0))" } ?? "Icon"
            case .picture:
                return resourceID.map { "Picture (PICT #\($0))" } ?? "Picture"
            case .helpItem:
                return resourceID.map { "HelpItem (res #\($0))" } ?? "HelpItem"
            case .userItem:
                return "UserItem"
            case .unknown:
                return "Type \(rawType & 0x7F)"
            }
        }
    }

    /// Ordered dialog items (1-based indices).
    public let items: [Item]

    /// Bounding box enclosing all items (for standalone `DITL` wireframe previews without a `DLOG`).
    public var enclosingBounds: MacRect {
        guard let first = items.first else {
            return MacRect(top: 0, left: 0, bottom: 120, right: 240)
        }
        var minL = first.bounds.left
        var minT = first.bounds.top
        var maxR = first.bounds.right
        var maxB = first.bounds.bottom
        for item in items.dropFirst() {
            if item.bounds.left < minL { minL = item.bounds.left }
            if item.bounds.top < minT { minT = item.bounds.top }
            if item.bounds.right > maxR { maxR = item.bounds.right }
            if item.bounds.bottom > maxB { maxB = item.bounds.bottom }
        }
        return MacRect(
            top: min(0, minT),
            left: min(0, minL),
            bottom: max(Int16(40), maxB),
            right: max(Int16(80), maxR)
        )
    }

    /// Parses a Classic Mac `'DITL'` resource payload.
    public static func decode(_ data: Data) -> MacDITLResource? {
        guard data.count >= 2 else { return nil }
        let rawCount = data.readUInt16(at: 0)
        if rawCount == 0xFFFF {
            return MacDITLResource(items: [])
        }
        let count = Int(rawCount) + 1
        guard count <= 4096 else { return nil }

        var offset = 2
        var items: [Item] = []
        items.reserveCapacity(min(count, 128))

        for i in 0..<count {
            // Item header: 4-byte placeholder + 8-byte Rect + 1-byte type + 1-byte length = 14 bytes
            guard offset + 14 <= data.count,
                  let rect = MacRect.read(from: data, at: offset + 4),
                  let rawType = data.byte(at: offset + 12),
                  let dataLenByte = data.byte(at: offset + 13) else {
                break
            }
            let dataLen = Int(dataLenByte)
            let payloadStart = offset + 14
            guard payloadStart + dataLen <= data.count else { break }

            // In Dialogs.r: bit 7 (0x80) is `itemDisable` (0 = enabled, 1 = disabled).
            let isEnabled = (rawType & 0x80) == 0
            let typeCode = rawType & 0x7F

            var text = ""
            var resID: Int16? = nil
            var helpKind: Int16? = nil
            let kind: ItemKind

            switch typeCode {
            case 0:
                kind = .userItem
            case 1:
                kind = .helpItem
                if dataLen >= 4 {
                    helpKind = Int16(bitPattern: data.readUInt16(at: payloadStart))
                    resID = Int16(bitPattern: data.readUInt16(at: payloadStart + 2))
                }
            case 4:
                kind = .button
                if let slice = data.safeSubdata(offset: payloadStart, length: dataLen) {
                    text = MacRomanCodec.decode(slice) ?? ""
                }
            case 5:
                kind = .checkBox
                if let slice = data.safeSubdata(offset: payloadStart, length: dataLen) {
                    text = MacRomanCodec.decode(slice) ?? ""
                }
            case 6:
                kind = .radioButton
                if let slice = data.safeSubdata(offset: payloadStart, length: dataLen) {
                    text = MacRomanCodec.decode(slice) ?? ""
                }
            case 7:
                kind = .control
                if dataLen >= 2 {
                    resID = Int16(bitPattern: data.readUInt16(at: payloadStart))
                }
            case 8, 9:
                kind = .staticText
                if let slice = data.safeSubdata(offset: payloadStart, length: dataLen) {
                    text = MacResStringHelper.normalizeLineEndings(MacRomanCodec.decode(slice) ?? "")
                }
            case 16, 17, 18:
                kind = .editText
                if let slice = data.safeSubdata(offset: payloadStart, length: dataLen) {
                    text = MacResStringHelper.normalizeLineEndings(MacRomanCodec.decode(slice) ?? "")
                }
            case 32:
                kind = .icon
                if dataLen >= 2 {
                    resID = Int16(bitPattern: data.readUInt16(at: payloadStart))
                }
            case 64:
                kind = .picture
                if dataLen >= 2 {
                    resID = Int16(bitPattern: data.readUInt16(at: payloadStart))
                }
            default:
                kind = .unknown
                if dataLen > 0, let slice = data.safeSubdata(offset: payloadStart, length: dataLen) {
                    text = MacRomanCodec.decode(slice) ?? ""
                }
            }

            items.append(Item(
                index: i + 1,
                bounds: rect,
                rawType: rawType,
                kind: kind,
                isEnabled: isEnabled,
                text: text,
                resourceID: resID,
                helpKind: helpKind
            ))

            // Word-align after item data (14-byte header is already even, so odd dataLen adds 1 pad byte).
            offset = payloadStart + dataLen
            if dataLen % 2 != 0 { offset += 1 }
        }

        return MacDITLResource(items: items)
    }
}

// MARK: - 'ALRT' Alert Template

/// Decoded Classic Mac `'ALRT'` (Alert Template) resource.
///
/// Wire layout (*Inside Macintosh: Macintosh Toolbox Essentials*, Ch. 6 pp. 6-138–6-140;
/// Universal Interfaces 3.4.2 `RIncludes/Dialogs.r` lines 92–117):
/// - `0..7`: `boundsRect` (`Rect`)
/// - `8..9`: `ditlID` (`Int16`)
/// - `10..11`: `stages` (`UInt16` — 4 four-bit nibbles ordered Stage 4, 3, 2, 1)
/// - `12..13` (optional, System 7+): `positioning` (`UInt16`)
public struct MacALRTResource: Sendable, Equatable, Codable {
    /// Alert stage configuration (1..4).
    public struct Stage: Sendable, Equatable, Codable {
        /// 1-based stage number (1 = first occurrence, 4 = fourth+ occurrence).
        public let stageNumber: Int
        /// When `true`, item 2 (Cancel) gets the default bold outline; when `false`, item 1 (OK).
        public let boldOutlineCancel: Bool
        /// Whether the alert box is drawn at this stage.
        public let drawAlert: Bool
        /// Number of alert sound beeps (`0..3`).
        public let soundCount: Int
    }

    /// Alert box bounding rectangle.
    public let bounds: MacRect
    /// Resource ID of the companion `'DITL'`.
    public let ditlID: Int16
    /// Raw 16-bit stages word.
    public let stagesRaw: UInt16
    /// Decoded stages ordered 1 through 4.
    public let stages: [Stage]
    /// Optional System 7 auto-positioning code.
    public let positioning: UInt16?

    /// Human-readable positioning label, if present.
    public var positioningLabel: String? { MacWindowTemplateHelpers.positioningName(positioning) }

    /// Parses a Classic Mac `'ALRT'` resource payload.
    public static func decode(_ data: Data) -> MacALRTResource? {
        guard data.count >= 12,
              let bounds = MacRect.read(from: data, at: 0) else {
            return nil
        }
        let ditlID = Int16(bitPattern: data.readUInt16(at: 8))
        let stagesRaw = data.readUInt16(at: 10)
        // Dialogs.r line 96: nibbles are ordered Stage 4 (bits 15..12) down to Stage 1 (bits 3..0).
        var stages: [Stage] = []
        stages.reserveCapacity(4)
        for stageNum in 1...4 {
            let shift = (stageNum - 1) * 4
            let nibble = (stagesRaw >> shift) & 0x0F
            stages.append(Stage(
                stageNumber: stageNum,
                boldOutlineCancel: (nibble & 0x08) != 0,
                drawAlert: (nibble & 0x04) != 0,
                soundCount: Int(nibble & 0x03)
            ))
        }
        let positioning: UInt16? = data.count >= 14 ? data.readUInt16(at: 12) : nil
        return MacALRTResource(
            bounds: bounds,
            ditlID: ditlID,
            stagesRaw: stagesRaw,
            stages: stages,
            positioning: positioning
        )
    }
}

// MARK: - 'WIND' Window Template

/// Decoded Classic Mac `'WIND'` (Window Template) resource.
///
/// Wire layout (*Inside Macintosh: Macintosh Toolbox Essentials*, Ch. 4 pp. 4-119–4-121;
/// Universal Interfaces 3.4.2 `RIncludes/MacWindows.r` lines 189–224):
/// - `0..7`: `boundsRect` (`Rect`)
/// - `8..9`: `procID` (`Int16`)
/// - `10..11`: `visible` (`UInt8 != 0`, filler byte)
/// - `12..13`: `goAway` (`UInt8 != 0`, filler byte)
/// - `14..17`: `refCon` (`UInt32`)
/// - `18..`: Pascal string `title`
/// - Optional word-aligned `UInt16` System 7 positioning code.
public struct MacWINDResource: Sendable, Equatable, Codable {
    /// Initial content region bounding rectangle.
    public let bounds: MacRect
    /// Window definition procedure ID (`documentProc`, `zoomDocProc`, etc.).
    public let procID: Int16
    /// Whether the window is initially visible.
    public let isVisible: Bool
    /// Whether the window has a close (go-away) box.
    public let hasGoAway: Bool
    /// Application-defined 32-bit reference constant.
    public let refCon: UInt32
    /// Window title string (MacRoman).
    public let title: String
    /// Optional System 7 auto-positioning code.
    public let positioning: UInt16?

    /// Human-readable window `procID` name.
    public var procName: String { MacWindowTemplateHelpers.procIDName(procID) }

    /// Human-readable positioning label, if present.
    public var positioningLabel: String? { MacWindowTemplateHelpers.positioningName(positioning) }

    /// Parses a Classic Mac `'WIND'` resource payload.
    public static func decode(_ data: Data) -> MacWINDResource? {
        guard data.count >= 19,
              let bounds = MacRect.read(from: data, at: 0),
              let titleParsed = MacResStringHelper.readPascalString(from: data, at: 18) else {
            return nil
        }
        let procID = Int16(bitPattern: data.readUInt16(at: 8))
        let isVisible = (data.byte(at: 10) ?? 0) != 0
        let hasGoAway = (data.byte(at: 12) ?? 0) != 0
        let refCon = data.readUInt32(at: 14)
        var posOffset = titleParsed.nextOffset
        if posOffset % 2 != 0 { posOffset += 1 }
        let positioning: UInt16? = (posOffset + 2 <= data.count) ? data.readUInt16(at: posOffset) : nil

        return MacWINDResource(
            bounds: bounds,
            procID: procID,
            isVisible: isVisible,
            hasGoAway: hasGoAway,
            refCon: refCon,
            title: titleParsed.text,
            positioning: positioning
        )
    }
}

// MARK: - 'MENU' & 'MBAR' Resources

/// Decoded Classic Mac `'MENU'` resource.
///
/// Wire layout (*Inside Macintosh: Macintosh Toolbox Essentials*, Ch. 3 pp. 3-152–3-155;
/// Universal Interfaces 3.4.2 `RIncludes/Menus.r` lines 140–161):
/// - `0..1`: `menuID` (`Int16`)
/// - `2..5`: width/height placeholders (`0`)
/// - `6..7`: `procID` (`Int16`, `0` = `textMenuProc`)
/// - `8..9`: filler
/// - `10..13`: `enableFlags` (`UInt32`; bit 0 = menu enabled, bits 1..31 = item 1..31 enabled)
/// - `14..`: Pascal string `title` (`0x14` = Apple logo)
/// - Sequence of items terminated by a `0x00` length byte:
///   Pascal string `itemTitle` + `iconNum` (1B) + `keyEquiv` (1B) + `markChar` (1B) + `style` (1B).
public struct MacMENUResource: Sendable, Equatable, Codable {
    /// A single menu item entry inside a `'MENU'` resource.
    public struct Item: Sendable, Equatable, Codable {
        /// 1-based item index.
        public let index: Int
        /// Display title (MacRoman; leading `"-"` denotes a divider line).
        public let title: String
        /// Icon index (`0` = none; otherwise `ICON` resource ID `256 + iconNumber`).
        public let iconNumber: UInt8
        /// Command-key equivalent character (e.g. `"O"`, `"S"`), or `nil` if none/hierarchical.
        public let keyEquivalent: String?
        /// Hierarchical submenu resource ID when `keyEquiv == 0x1B` (`hMenuCmd`).
        public let submenuID: UInt8?
        /// Marking character (e.g. `"✓"` for `0x12`), or `nil` if none.
        public let markChar: String?
        /// Raw QuickDraw `Style` bitmask (`0x01`=Bold, `0x02`=Italic, `0x04`=Underline, etc.).
        public let styleFlags: UInt8
        /// Whether the item is enabled in the menu's `enableFlags` bitmask (items > 31 default enabled).
        public let isEnabled: Bool

        /// Returns `true` when this item is a horizontal menu separator (`-` or `(-`).
        public var isSeparator: Bool {
            title == "-" || title.hasPrefix("(-")
        }

        /// Human-readable QuickDraw text style label (`Plain`, `Bold`, `Italic`, ...).
        public var styleLabel: String {
            if styleFlags == 0 { return "Plain" }
            var parts: [String] = []
            if (styleFlags & 0x01) != 0 { parts.append("Bold") }
            if (styleFlags & 0x02) != 0 { parts.append("Italic") }
            if (styleFlags & 0x04) != 0 { parts.append("Underline") }
            if (styleFlags & 0x08) != 0 { parts.append("Outline") }
            if (styleFlags & 0x10) != 0 { parts.append("Shadow") }
            if (styleFlags & 0x20) != 0 { parts.append("Condense") }
            if (styleFlags & 0x40) != 0 { parts.append("Extend") }
            return parts.isEmpty ? "Plain" : parts.joined(separator: "+")
        }
    }

    /// Menu Manager ID.
    public let menuID: Int16
    /// Menu definition procedure (`MDEF`) resource ID (`0` = standard text menu).
    public let procID: Int16
    /// Raw 32-bit `enableFlags` mask.
    public let enableFlags: UInt32
    /// Whether the entire menu is enabled (`(enableFlags & 1) != 0`).
    public let isMenuEnabled: Bool
    /// Menu title (with `0x14` rendered as `"Apple"` or `""`).
    public let title: String
    /// Ordered menu items.
    public let items: [Item]

    /// Parses a Classic Mac `'MENU'` resource payload.
    public static func decode(_ data: Data) -> MacMENUResource? {
        guard data.count >= 15,
              let titleParsed = MacResStringHelper.readPascalString(from: data, at: 14) else {
            return nil
        }
        let menuID = Int16(bitPattern: data.readUInt16(at: 0))
        let procID = Int16(bitPattern: data.readUInt16(at: 6))
        let enableFlags = data.readUInt32(at: 10)
        let isMenuEnabled = (enableFlags & 0x0000_0001) != 0

        // Byte 0x14 in MacRoman is the Apple menu symbol.
        let displayTitle: String
        if titleParsed.text.count == 1, data.byte(at: 15) == 0x14 {
            displayTitle = "Apple (\u{F8FF})"
        } else {
            displayTitle = titleParsed.text
        }

        var offset = titleParsed.nextOffset
        var items: [Item] = []
        var itemIdx = 1

        while offset < data.count {
            guard let lenByte = data.byte(at: offset) else { break }
            if lenByte == 0 { break } // End-of-menu sentinel (`Menus.r` line 160)
            guard let itemTitleParsed = MacResStringHelper.readPascalString(from: data, at: offset),
                  itemTitleParsed.nextOffset + 4 <= data.count else {
                break
            }
            let metaOff = itemTitleParsed.nextOffset
            let iconNum = data.byte(at: metaOff) ?? 0
            let keyByte = data.byte(at: metaOff + 1) ?? 0
            let markByte = data.byte(at: metaOff + 2) ?? 0
            let styleByte = (data.byte(at: metaOff + 3) ?? 0) & 0x7F

            let keyEquiv: String?
            let submenuID: UInt8?
            let markChar: String?

            // Menus.r line 153: keyByte == 0x1B signals a hierarchical submenu whose ID is in markByte.
            if keyByte == 0x1B {
                keyEquiv = nil
                submenuID = markByte
                markChar = nil
            } else {
                submenuID = nil
                if keyByte >= 0x20 && keyByte < 0x7F {
                    keyEquiv = String(UnicodeScalar(keyByte))
                } else {
                    keyEquiv = nil
                }
                if markByte == 0x12 {
                    markChar = "Check (0x12)"
                } else if markByte >= 0x20 && markByte < 0x7F {
                    markChar = String(UnicodeScalar(markByte))
                } else if markByte != 0 {
                    markChar = "0x\(markByte.hex(2))"
                } else {
                    markChar = nil
                }
            }

            let isEnabled = itemIdx <= 31 ? ((enableFlags & (UInt32(1) << itemIdx)) != 0) : true

            items.append(Item(
                index: itemIdx,
                title: itemTitleParsed.text,
                iconNumber: iconNum,
                keyEquivalent: keyEquiv,
                submenuID: submenuID,
                markChar: markChar,
                styleFlags: styleByte,
                isEnabled: isEnabled
            ))

            offset = metaOff + 4
            itemIdx += 1
            if itemIdx > 512 { break }
        }

        return MacMENUResource(
            menuID: menuID,
            procID: procID,
            enableFlags: enableFlags,
            isMenuEnabled: isMenuEnabled,
            title: displayTitle,
            items: items
        )
    }
}

/// Decoded Classic Mac `'MBAR'` (Menu Bar) resource listing ordered `'MENU'` resource IDs.
///
/// Reference: *Inside Macintosh: Macintosh Toolbox Essentials*, Ch. 3 p. 3-155;
/// Universal Interfaces 3.4.2 `RIncludes/Menus.r` lines 164–169.
public struct MacMBARResource: Sendable, Equatable, Codable {
    /// Ordered `'MENU'` resource IDs appearing left-to-right in the menu bar.
    public let menuIDs: [Int16]

    /// Parses a Classic Mac `'MBAR'` resource payload.
    public static func decode(_ data: Data) -> MacMBARResource? {
        guard data.count >= 2 else { return nil }
        let count = Int(data.readUInt16(at: 0))
        guard count <= 256 else { return nil }
        var ids: [Int16] = []
        ids.reserveCapacity(count)
        for i in 0..<count {
            let off = 2 + i * 2
            guard off + 2 <= data.count else { break }
            ids.append(Int16(bitPattern: data.readUInt16(at: off)))
        }
        return MacMBARResource(menuIDs: ids)
    }
}

// MARK: - 'vers', 'STR ', 'STR#' Resources

/// Decoded Classic Mac `'vers'` (Version) resource.
///
/// Wire layout (*Inside Macintosh: Macintosh Toolbox Essentials*, Ch. 7 p. 7-69;
/// Universal Interfaces 3.4.2 `RIncludes/MacTypes.r` lines 59–70):
/// - `0`: `majorBCD` (2 BCD digits, 00..99)
/// - `1`: `minorAndBugfixBCD` (high nibble = minor 0..9, low nibble = bugfix 0..9)
/// - `2`: `stage` (`0x20`=development, `0x40`=alpha, `0x60`=beta, `0x80`=final)
/// - `3`: `nonRelRev` (non-final release revision)
/// - `4..5`: `regionCode` (`UInt16`, Script Manager `verUS`, `verFrance`, ...)
/// - `6..`: Pascal string `shortVersion`
/// - Next: Pascal string `longVersion` (Get Info version/copyright line).
public struct MacVersResource: Sendable, Equatable, Codable {
    /// Raw major BCD byte.
    public let majorBCD: UInt8
    /// Raw minor/bugfix BCD byte.
    public let minorBugfixBCD: UInt8
    /// Decoded decimal major version (`(majorBCD >> 4) * 10 + (majorBCD & 0x0F)`).
    public let major: Int
    /// Decoded minor version nibble (`0..15`).
    public let minor: Int
    /// Decoded bugfix version nibble (`0..15`).
    public let bugfix: Int
    /// Raw stage byte (`0x20`, `0x40`, `0x60`, `0x80`).
    public let stage: UInt8
    /// Human-readable release stage name.
    public let stageName: String
    /// Non-final release revision byte (`d1`, `a2`, `b3`, etc.).
    public let nonReleaseRevision: UInt8
    /// Script Manager region code (`verUS = 0`, `verFrance = 1`, etc.).
    public let regionCode: UInt16
    /// Human-readable region name.
    public let regionName: String
    /// Short version string (e.g., `"1.4"`).
    public let shortVersion: String
    /// Long version / copyright string displayed in Finder Get Info.
    public let longVersion: String

    /// Formatted numeric version string (e.g. `"9.2.2"` or `"1.4b3"`).
    public var formattedNumericVersion: String {
        var base = bugfix == 0 ? "\(major).\(minor)" : "\(major).\(minor).\(bugfix)"
        switch stage {
        case 0x20: base += "d\(nonReleaseRevision)"
        case 0x40: base += "a\(nonReleaseRevision)"
        case 0x60: base += "b\(nonReleaseRevision)"
        default: break
        }
        return base
    }

    /// Parses a Classic Mac `'vers'` resource payload.
    public static func decode(_ data: Data) -> MacVersResource? {
        guard data.count >= 7 else { return nil }
        let majorBCD = data.byte(at: 0) ?? 0
        let minorBugfixBCD = data.byte(at: 1) ?? 0
        let stage = data.byte(at: 2) ?? 0
        let nonRel = data.byte(at: 3) ?? 0
        let regionCode = data.readUInt16(at: 4)

        let majorHi = Int((majorBCD >> 4) & 0x0F)
        let majorLo = Int(majorBCD & 0x0F)
        let major = (majorHi <= 9 && majorLo <= 9) ? (majorHi * 10 + majorLo) : Int(majorBCD)
        let minor = Int((minorBugfixBCD >> 4) & 0x0F)
        let bugfix = Int(minorBugfixBCD & 0x0F)

        let stageName: String = switch stage {
        case 0x20: "development"
        case 0x40: "alpha"
        case 0x60: "beta"
        case 0x80: "final"
        default: "0x\(stage.hex(2))"
        }

        let shortParsed = MacResStringHelper.readPascalString(from: data, at: 6)
        let shortVersion = shortParsed?.text ?? ""
        let longVersion: String
        if let nextOff = shortParsed?.nextOffset, nextOff < data.count,
           let longParsed = MacResStringHelper.readPascalString(from: data, at: nextOff) {
            longVersion = longParsed.text
        } else {
            longVersion = ""
        }

        return MacVersResource(
            majorBCD: majorBCD,
            minorBugfixBCD: minorBugfixBCD,
            major: major,
            minor: minor,
            bugfix: bugfix,
            stage: stage,
            stageName: stageName,
            nonReleaseRevision: nonRel,
            regionCode: regionCode,
            regionName: Self.regionDisplayName(for: regionCode),
            shortVersion: shortVersion,
            longVersion: longVersion
        )
    }

    /// Maps Classic Mac Script Manager region codes (`Script.h`) to human-readable names.
    public static func regionDisplayName(for code: UInt16) -> String {
        switch code {
        case 0: return "United States"
        case 1: return "France"
        case 2: return "Britain"
        case 3: return "Germany"
        case 4: return "Italy"
        case 5: return "Netherlands"
        case 6: return "French Belgium"
        case 7: return "Sweden"
        case 8: return "Spain"
        case 9: return "Denmark"
        case 10: return "Portugal"
        case 11: return "French Canada"
        case 12: return "Norway"
        case 13: return "Israel"
        case 14: return "Japan"
        case 15: return "Australia"
        case 16: return "Arabic"
        case 17: return "Finland"
        case 18: return "French Swiss"
        case 19: return "German Swiss"
        case 20: return "Greece"
        case 21: return "Iceland"
        case 22: return "Malta"
        case 23: return "Cyprus"
        case 24: return "Turkey"
        case 33: return "India (Hindi)"
        case 41: return "Lithuania"
        case 42: return "Poland"
        case 43: return "Hungary"
        case 44: return "Estonia"
        case 45: return "Latvia"
        case 49: return "Russia"
        case 51: return "Korea"
        case 52: return "China (Simplified)"
        case 53: return "Taiwan (Traditional)"
        case 54: return "Thailand"
        case 56: return "Czech Republic"
        case 57: return "Slovakia"
        case 82: return "English Canada"
        default: return "Region \(code)"
        }
    }
}

/// Decoded Classic Mac `'STR '` (Pascal String) resource.
///
/// Reference: *Inside Macintosh: More Macintosh Toolbox*, Ch. 1; `RIncludes/MacTypes.r` line 44.
public struct MacSTRResource: Sendable, Equatable, Codable {
    /// Decoded MacRoman string.
    public let text: String

    /// Parses a Classic Mac `'STR '` resource payload.
    public static func decode(_ data: Data) -> MacSTRResource? {
        guard let parsed = MacResStringHelper.readPascalString(from: data, at: 0) else {
            return nil
        }
        return MacSTRResource(text: parsed.text)
    }
}

/// Decoded Classic Mac `'STR#'` (Pascal String List) resource.
///
/// Reference: *Inside Macintosh: More Macintosh Toolbox*, Ch. 1; `RIncludes/MacTypes.r` line 48.
public struct MacSTRListResource: Sendable, Equatable, Codable {
    /// Ordered MacRoman strings (1-based indexing in Classic Mac `GetIndString`).
    public let strings: [String]

    /// Parses a Classic Mac `'STR#'` resource payload.
    public static func decode(_ data: Data) -> MacSTRListResource? {
        guard data.count >= 2 else { return nil }
        let count = Int(data.readUInt16(at: 0))
        var offset = 2
        var list: [String] = []
        list.reserveCapacity(min(count, 256))
        for _ in 0..<min(count, 8192) {
            guard let parsed = MacResStringHelper.readPascalString(from: data, at: offset) else {
                break
            }
            list.append(parsed.text)
            offset = parsed.nextOffset
        }
        return MacSTRListResource(strings: list)
    }
}

// MARK: - 'BNDL', 'FREF', 'SIZE', 'cfrg' Metadata Resources

/// Decoded Classic Mac `'BNDL'` (Finder Bundle) resource.
///
/// Wire layout (*Inside Macintosh: Macintosh Toolbox Essentials*, Ch. 7 p. 7-52;
/// Universal Interfaces 3.4.2 `RIncludes/Finder.r` lines 87–99):
/// - `0..3`: `signature` (4-character application creator code)
/// - `4..5`: `ownerID` (`Int16`, usually `0`)
/// - `6..7`: `typeCountMinusOne` (`UInt16`)
/// - Repeated type tables: `resType` (4B) + `countMinusOne` (2B) + `(localID: Int16, resourceID: Int16)` pairs.
public struct MacBNDLResource: Sendable, Equatable, Codable {
    /// Single `(localID -> actualResourceID)` pair inside a `BNDL` type table.
    public struct IDMapping: Sendable, Equatable, Codable {
        /// Local ID referenced by `'FREF'` resources.
        public let localID: Int16
        /// Actual resource ID in the file's resource fork.
        public let resourceID: Int16
    }

    /// Mapping table for one resource type (typically `'ICN#'` or `'FREF'`).
    public struct TypeTable: Sendable, Equatable, Codable {
        /// 4-character resource type code.
        public let resourceType: String
        /// Ordered local-to-actual ID mappings.
        public let mappings: [IDMapping]
    }

    /// Application 4-character creator signature.
    public let signature: String
    /// Owner resource ID (usually `0`).
    public let ownerID: Int16
    /// Resource type mapping tables.
    public let tables: [TypeTable]

    /// Parses a Classic Mac `'BNDL'` resource payload.
    public static func decode(_ data: Data) -> MacBNDLResource? {
        guard data.count >= 8,
              let sigBytes = data.safeSubdata(offset: 0, length: 4),
              let sigCode = FourCharCode(parsing: sigBytes) else {
            return nil
        }
        let ownerID = Int16(bitPattern: data.readUInt16(at: 4))
        let rawTypeCount = data.readUInt16(at: 6)
        if rawTypeCount == 0xFFFF {
            return MacBNDLResource(signature: sigCode.stringValue, ownerID: ownerID, tables: [])
        }
        let typeCount = Int(rawTypeCount) + 1
        guard typeCount <= 256 else { return nil }

        var offset = 8
        var tables: [TypeTable] = []
        for _ in 0..<typeCount {
            guard offset + 6 <= data.count,
                  let typeBytes = data.safeSubdata(offset: offset, length: 4),
                  let typeCode = FourCharCode(parsing: typeBytes) else {
                break
            }
            let rawMapCount = data.readUInt16(at: offset + 4)
            offset += 6
            var entries: [IDMapping] = []
            if rawMapCount != 0xFFFF {
                let mapCount = Int(rawMapCount) + 1
                for _ in 0..<min(mapCount, 1024) {
                    guard offset + 4 <= data.count else { break }
                    let localID = Int16(bitPattern: data.readUInt16(at: offset))
                    let actualID = Int16(bitPattern: data.readUInt16(at: offset + 2))
                    entries.append(IDMapping(localID: localID, resourceID: actualID))
                    offset += 4
                }
            }
            tables.append(TypeTable(resourceType: typeCode.stringValue, mappings: entries))
        }

        return MacBNDLResource(signature: sigCode.stringValue, ownerID: ownerID, tables: tables)
    }
}

/// Decoded Classic Mac `'FREF'` (Finder File Reference) resource.
///
/// Wire layout (*Inside Macintosh: Macintosh Toolbox Essentials*, Ch. 7 p. 7-50;
/// Universal Interfaces 3.4.2 `RIncludes/Finder.r` lines 112–116):
/// - `0..3`: `fileType` (4-character HFS type code, e.g. `'APPL'`, `'TEXT'`)
/// - `4..5`: `localIconID` (`Int16`, mapped through `'BNDL'`)
/// - `6..`: Pascal string `filename` (usually empty).
public struct MacFREFResource: Sendable, Equatable, Codable {
    /// 4-character HFS file type associated with this reference.
    public let fileType: String
    /// Local icon ID mapped via the companion `'BNDL'` resource.
    public let localIconID: Int16
    /// Optional legacy filename (normally empty on System 7+).
    public let filename: String

    /// Parses a Classic Mac `'FREF'` resource payload.
    public static func decode(_ data: Data) -> MacFREFResource? {
        guard data.count >= 6,
              let ftBytes = data.safeSubdata(offset: 0, length: 4),
              let ftCode = FourCharCode(parsing: ftBytes) else {
            return nil
        }
        let localID = Int16(bitPattern: data.readUInt16(at: 4))
        let filename: String
        if data.count > 6, let parsed = MacResStringHelper.readPascalString(from: data, at: 6) {
            filename = parsed.text
        } else {
            filename = ""
        }
        return MacFREFResource(fileType: ftCode.stringValue, localIconID: localID, filename: filename)
    }
}

/// Decoded Classic Mac `'SIZE'` (Application Size & MultiFinder Capabilities) resource.
///
/// Wire layout (*Inside Macintosh: Macintosh Toolbox Essentials*, Ch. 2 pp. 2-115–2-119;
/// Universal Interfaces 3.4.2 `RIncludes/Processes.r` lines 37–83):
/// - `0..1`: `flags` (`UInt16` bitmask)
/// - `2..5`: `preferredBytes` (`UInt32`)
/// - `6..9`: `minimumBytes` (`UInt32`)
public struct MacSIZEResource: Sendable, Equatable, Codable {
    /// Raw 16-bit MultiFinder / Process Manager flags word.
    public let flagsRaw: UInt16
    /// Preferred memory partition size in bytes.
    public let preferredBytes: UInt32
    /// Minimum memory partition size in bytes.
    public let minimumBytes: UInt32

    public var acceptSuspendResumeEvents: Bool { (flagsRaw & 0x4000) != 0 }
    public var canBackground: Bool { (flagsRaw & 0x1000) != 0 }
    public var doesActivateOnFGSwitch: Bool { (flagsRaw & 0x0800) != 0 }
    public var onlyBackground: Bool { (flagsRaw & 0x0400) != 0 }
    public var getFrontClicks: Bool { (flagsRaw & 0x0200) != 0 }
    public var acceptAppDiedEvents: Bool { (flagsRaw & 0x0100) != 0 }
    public var is32BitCompatible: Bool { (flagsRaw & 0x0080) != 0 }
    public var isHighLevelEventAware: Bool { (flagsRaw & 0x0040) != 0 }
    public var localAndRemoteHLEvents: Bool { (flagsRaw & 0x0020) != 0 }
    public var isStationeryAware: Bool { (flagsRaw & 0x0010) != 0 }
    public var useTextEditServices: Bool { (flagsRaw & 0x0008) != 0 }
    public var isDisplayManagerAware: Bool { (flagsRaw & 0x0004) != 0 }

    /// Ordered `(label, isSet)` pairs for structured table display in GUI/CLI.
    public var flagRows: [(name: String, enabled: Bool)] {
        [
            ("Accept Suspend/Resume Events", acceptSuspendResumeEvents),
            ("Can Background", canBackground),
            ("Does Activate on FG Switch", doesActivateOnFGSwitch),
            ("Background-Only Application", onlyBackground),
            ("Get Front Clicks", getFrontClicks),
            ("Accept App-Died Events", acceptAppDiedEvents),
            ("32-Bit Clean / Compatible", is32BitCompatible),
            ("High-Level Event Aware (Apple Events)", isHighLevelEventAware),
            ("Local & Remote High-Level Events", localAndRemoteHLEvents),
            ("Stationery Aware", isStationeryAware),
            ("Use TextEdit Services (TSM)", useTextEditServices),
            ("Display Manager Aware", isDisplayManagerAware),
        ]
    }

    /// Parses a Classic Mac `'SIZE'` resource payload (10 bytes).
    public static func decode(_ data: Data) -> MacSIZEResource? {
        guard data.count >= 10 else { return nil }
        return MacSIZEResource(
            flagsRaw: data.readUInt16(at: 0),
            preferredBytes: data.readUInt32(at: 2),
            minimumBytes: data.readUInt32(at: 6)
        )
    }
}

/// Decoded Classic Mac `'cfrg'` (Code Fragment Manager — PowerPC PEF / CFM-68K) resource.
///
/// Wire layout (*Inside Macintosh: PowerPC System Software*, Ch. 3 pp. 3-28–3-32;
/// Universal Interfaces 3.4.2 `RIncludes/CodeFragments.r` lines 162–215):
/// - `0..31`: 32-byte header (`version` at offset 8, `memberCount` at offset 28)
/// - Repeated 4-byte-aligned `CFragResourceMember` records (42-byte fixed header + Pascal name + padding to `memberSize`).
public struct MacCFRGResource: Sendable, Equatable, Codable {
    /// A single fragment entry inside a `'cfrg'` resource.
    public struct Member: Sendable, Equatable, Codable {
        /// 4-character ISA code (`'pwpc'` = PowerPC, `'m68k'` = CFM-68K).
        public let architecture: String
        /// Update level (`0` = complete fragment, `1` = update library).
        public let updateLevel: UInt32
        /// Current fragment version (32-bit `NumVersion`).
        public let currentVersion: UInt32
        /// Oldest compatible definition version (`NumVersion`).
        public let oldDefVersion: UInt32
        /// Default application stack size (`0` = system default).
        public let appStackSize: UInt32
        /// Application library subfolder ID (`0` = none).
        public let appSubFolderID: Int16
        /// Usage code (`0`=Import Library, `1`=Application, `2`=Drop-In, `3`=Stub, `4`=Weak Stub).
        public let usage: UInt8
        /// Storage locator (`0`=Memory, `1`=Data Fork, `2`=Resource, `3`=Byte Stream, `4`=Named).
        public let whereLocated: UInt8
        /// Byte offset in data fork (or 4-char resource type if `whereLocated == 2`).
        public let offset: UInt32
        /// Fragment byte length (`0` = whole fork / EOF, or resource ID if `whereLocated == 2`).
        public let length: UInt32
        /// Fragment name (MacRoman Pascal string).
        public let name: String

        /// Human-readable architecture label.
        public var architectureLabel: String {
            switch architecture {
            case "pwpc": return "PowerPC ('pwpc')"
            case "m68k": return "CFM-68K ('m68k')"
            default: return "'\(architecture)'"
            }
        }

        /// Human-readable usage label (`CodeFragments.r` lines 185–187).
        public var usageLabel: String {
            switch usage {
            case 0: return "Import Library"
            case 1: return "Application"
            case 2: return "Drop-In Addition"
            case 3: return "Stub Library"
            case 4: return "Weak Stub Library"
            default: return "Usage \(usage)"
            }
        }

        /// Human-readable storage location label (`CodeFragments.r` lines 188–189).
        public var locationLabel: String {
            switch whereLocated {
            case 0: return "Memory"
            case 1: return "Data Fork (offset \(offset), \(length == 0 ? "to EOF" : "\(length) B"))"
            case 2:
                let rType = FourCharCode(offset).stringValue
                return "Resource '\(rType)' ID \(Int16(truncatingIfNeeded: length))"
            case 3: return "Byte Stream"
            case 4: return "Named Fragment"
            default: return "Locator \(whereLocated)"
            }
        }
    }

    /// `'cfrg'` format version (always `1`).
    public let version: UInt32
    /// Ordered code fragment descriptors.
    public let members: [Member]

    /// Parses a Classic Mac `'cfrg'` resource payload.
    public static func decode(_ data: Data) -> MacCFRGResource? {
        guard data.count >= 32 else { return nil }
        let version = data.readUInt32(at: 8)
        let memberCount = data.readLength(at: 28)
        guard version == 1 || version == 0, memberCount >= 0, memberCount <= 256 else {
            return nil
        }

        var offset = 32
        var members: [Member] = []
        members.reserveCapacity(memberCount)

        for _ in 0..<memberCount {
            // Each member begins on a 4-byte boundary and has a 42-byte header before its pstring name.
            guard offset + 43 <= data.count,
                  let archBytes = data.safeSubdata(offset: offset, length: 4),
                  let archCode = FourCharCode(parsing: archBytes) else {
                break
            }
            let updateLevel = data.readUInt32(at: offset + 4)
            let currentVersion = data.readUInt32(at: offset + 8)
            let oldDefVersion = data.readUInt32(at: offset + 12)
            let appStackSize = data.readUInt32(at: offset + 16)
            let appSubFolderID = Int16(bitPattern: data.readUInt16(at: offset + 20))
            let usage = data.byte(at: offset + 22) ?? 0
            let whereLocated = data.byte(at: offset + 23) ?? 0
            let fragOffset = data.readUInt32(at: offset + 24)
            let fragLength = data.readUInt32(at: offset + 28)
            let memberSize = Int(data.readUInt16(at: offset + 40))

            let nameParsed = MacResStringHelper.readPascalString(from: data, at: offset + 42)
            let name = nameParsed?.text ?? ""

            members.append(Member(
                architecture: archCode.stringValue,
                updateLevel: updateLevel,
                currentVersion: currentVersion,
                oldDefVersion: oldDefVersion,
                appStackSize: appStackSize,
                appSubFolderID: appSubFolderID,
                usage: usage,
                whereLocated: whereLocated,
                offset: fragOffset,
                length: fragLength,
                name: name
            ))

            // Advance by declared memberSize (4-byte aligned), falling back to name end if memberSize is tiny.
            let minEnd = ((nameParsed?.nextOffset ?? (offset + 43)) + 3) & ~3
            let nextOff = memberSize >= 44 ? (offset + memberSize) : minEnd
            guard nextOff > offset else { break }
            offset = nextOff
        }

        return MacCFRGResource(version: version, members: members)
    }
}
