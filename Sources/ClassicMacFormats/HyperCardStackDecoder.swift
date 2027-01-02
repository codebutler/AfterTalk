// HyperCardStackDecoder.swift
// ClassicMacFormats
//
// Pure-Swift, cross-platform (macOS / Linux / WASI), strict-memory-safe read-only parser
// and software compositor for Classic Macintosh HyperCard 1.x / 2.x ('STAK') stack files.
//
// Authoritative specifications & community reverse-engineering references:
// - Rebecca Bettencourt / Kreative Software (OpenXION): "HyperCard File Format" &
//   "WOBA (Wrath of Bill Atkinson) Bitmap Compression Specification"
// - Pierre Lorenzi (HyperCardPreview): "HyperCard Stack File Format" (`StackFormat.md`:
//   STAK, MAST, LIST, PAGE, BKGD, CARD, BMAP, FTBL, STBL, FREE, TAIL block layouts)
// - Inside Macintosh: Imaging with QuickDraw (Apple Computer, 1994):
//   - Chapter 2/3: QuickDraw Rect (top, left, bottom, right), 1-bit BitMap, CopyBits
//     srcBic (mask erase) + srcOr (image ink) compositing model

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

// MARK: - HyperCard Core Geometry & Part Models

/// QuickDraw integer coordinate rectangle (`top`, `left`, `bottom`, `right` in pixels).
///
/// Reference: *Inside Macintosh: Imaging with QuickDraw*, Chapter 2 ("QuickDraw Basics", `Rect`).
public struct HyperCardRect: Sendable, Equatable, Hashable, Codable {
    /// Top coordinate in card pixels.
    public let top: Int
    /// Left coordinate in card pixels.
    public let left: Int
    /// Bottom coordinate in card pixels.
    public let bottom: Int
    /// Right coordinate in card pixels.
    public let right: Int

    /// Creates a QuickDraw rectangle.
    public init(top: Int, left: Int, bottom: Int, right: Int) {
        self.top = top
        self.left = left
        self.bottom = bottom
        self.right = right
    }

    /// Horizontal span in pixels (`max(0, right - left)`).
    public var width: Int { max(0, right - left) }
    /// Vertical span in pixels (`max(0, bottom - top)`).
    public var height: Int { max(0, bottom - top) }
    /// `true` if either dimension is zero or inverted.
    public var isEmpty: Bool { width == 0 || height == 0 }
}

/// Kind of interactive part stored in a `CARD` or `BKGD` part list.
///
/// Reference: HyperCard `Part` record byte `+4` (`1` = button, `2` = field).
public enum HyperCardPartKind: String, Sendable, Equatable, Hashable, Codable {
    /// Interactive HyperCard button (`type == 1`).
    case button
    /// Text field (`type == 2`).
    case field
}

/// Visual presentation style of a HyperCard button or field (`Part` record byte `+15`).
public enum HyperCardPartStyle: Equatable, Hashable, Sendable {
    /// Transparent button or field (`0`).
    case transparent
    /// Opaque white fill without border (`1`).
    case opaque
    /// Solid 1px rectangular border (`2`).
    case rectangle
    /// Rounded-corner classic Macintosh push button (`3`).
    case roundRect
    /// Rectangle with classic 2px drop shadow (`4`).
    case shadow
    /// Standard Macintosh check box (`5`).
    case checkBox
    /// Standard Macintosh radio button (`6`).
    case radioButton
    /// Scrolling text field with right-hand scrollbar gutter (`7`).
    case scrolling
    /// Standard HyperCard 2.x push button (`8`).
    case standard
    /// Default push button with bold 3px outer ring (`9`).
    case defaultButton
    /// Oval button (`10`).
    case oval
    /// Pop-up menu button (`11`).
    case popup
    /// Any unrecognized raw style code.
    case unknown(UInt8)

    /// Parses the raw style byte stored at offset `+15` of a HyperCard `Part` record.
    public init(rawStyle: UInt8) {
        switch rawStyle {
        case 0: self = .transparent
        case 1: self = .opaque
        case 2: self = .rectangle
        case 3: self = .roundRect
        case 4: self = .shadow
        case 5: self = .checkBox
        case 6: self = .radioButton
        case 7: self = .scrolling
        case 8: self = .standard
        case 9: self = .defaultButton
        case 10: self = .oval
        case 11: self = .popup
        default: self = .unknown(rawStyle)
        }
    }

    /// Raw HyperCard style byte for encoding and diagnostics.
    public var rawValue: UInt8 {
        switch self {
        case .transparent: return 0
        case .opaque: return 1
        case .rectangle: return 2
        case .roundRect: return 3
        case .shadow: return 4
        case .checkBox: return 5
        case .radioButton: return 6
        case .scrolling: return 7
        case .standard: return 8
        case .defaultButton: return 9
        case .oval: return 10
        case .popup: return 11
        case .unknown(let v): return v
        }
    }

    /// Human-readable HyperTalk style name (e.g. `"roundRect"`, `"scrolling"`, `"checkBox"`).
    public var label: String {
        switch self {
        case .transparent: return "transparent"
        case .opaque: return "opaque"
        case .rectangle: return "rectangle"
        case .roundRect: return "roundRect"
        case .shadow: return "shadow"
        case .checkBox: return "checkBox"
        case .radioButton: return "radioButton"
        case .scrolling: return "scrolling"
        case .standard: return "standard"
        case .defaultButton: return "default"
        case .oval: return "oval"
        case .popup: return "popup"
        case .unknown(let v): return "style(\(v))"
        }
    }
}

/// Horizontal text alignment stored at offset `+20..+21` of a HyperCard `Part` record.
public enum HyperCardTextAlign: String, Sendable, Equatable, Hashable, Codable {
    /// Left-aligned (`0`).
    case left
    /// Centered (`1`).
    case center
    /// Right-aligned (`-1` / `0xFFFF`).
    case right

    /// Parses the signed 16-bit TextEdit alignment constant.
    public init(rawAlign: Int16) {
        switch rawAlign {
        case 1: self = .center
        case -1: self = .right
        default: self = .left
        }
    }
}

/// A parsed button or field belonging to a HyperCard background (`BKGD`) or card (`CARD`).
///
/// Binary layout (`Part` record inside `BKGD` / `CARD` part list):
/// - `+0..+1` (`UInt16`): total record byte length (`>= 30`, even-aligned)
/// - `+2..+3` (`Int16`): part ID
/// - `+4` (`UInt8`): kind (`1` = button, `2` = field)
/// - `+5` (`UInt8`): flags byte (`0x80` hidden, `0x08` sharedText/sharedHilite, `0x01` lockText/disabled)
/// - `+6..+13` (`4 × Int16`): `rect` (`top`, `left`, `bottom`, `right`)
/// - `+14` (`UInt8`): extended flags (button `showName = 0x80`, `hilite = 0x40`; field `showLines = 0x40`)
/// - `+15` (`UInt8`): visual style (`0..11`)
/// - `+18..+19` (`Int16`): button `iconID`
/// - `+20..+21` (`Int16`): `textAlign` (`0` left, `1` center, `-1` right)
/// - `+22..+23` (`Int16`): `textFontID`
/// - `+24..+25` (`UInt16`): `textSize`
/// - `+26` (`UInt8`): QuickDraw `textStyle` bitmask
/// - `+28..+29` (`UInt16`): `textHeight`
/// - `+30..`: null-terminated MacRoman `name`, optional pad byte, null-terminated MacRoman `script`.
public struct HyperCardPart: Sendable, Equatable {
    /// Unique part ID within its owning background or card.
    public let id: Int16
    /// Whether this part is a `.button` or `.field`.
    public let kind: HyperCardPartKind
    /// `true` if defined in a `BKGD` block; `false` if defined in a `CARD` block.
    public let isBackgroundPart: Bool
    /// MacRoman-decoded name of the button or field.
    public let name: String
    /// Bounding rectangle in card coordinates.
    public let rect: HyperCardRect
    /// Visual presentation style (transparent, rectangle, roundRect, shadow, scrolling, etc.).
    public let style: HyperCardPartStyle
    /// `true` when the part is visible (`(flagsLow & 0x80) == 0`).
    public let isVisible: Bool
    /// For buttons, `true` when enabled; for fields, `true` when text is unlocked.
    public let isEnabled: Bool
    /// For buttons, `true` when the button title is drawn (`(flagsExtended & 0x80) != 0`).
    public let showName: Bool
    /// For buttons, `true` when highlighted/checked (`(flagsExtended & 0x40) != 0`).
    public let hilite: Bool
    /// For background fields, `true` when text is shared across all cards using this background.
    public let sharedText: Bool
    /// For fields, `true` when horizontal baseline rules are shown (`(flagsExtended & 0x40) != 0`).
    public let showLines: Bool
    /// Classic Mac `'ICON'` resource ID associated with a button (`0` = none).
    public let iconID: Int16
    /// Horizontal text alignment.
    public let textAlign: HyperCardTextAlign
    /// QuickDraw font family ID (`0` = Chicago, `3` = Geneva, `4` = Monaco, etc.).
    public let textFontID: Int16
    /// Font point size (defaults to `12` if stored as `0`).
    public let textSize: UInt16
    /// QuickDraw `Style` bitmask (bold=1, italic=2, underline=4, etc.).
    public let textStyle: UInt8
    /// HyperTalk script source attached to this button or field (empty if none).
    public let script: String

    /// Creates a parsed HyperCard button or field descriptor.
    public init(
        id: Int16,
        kind: HyperCardPartKind,
        isBackgroundPart: Bool,
        name: String,
        rect: HyperCardRect,
        style: HyperCardPartStyle,
        isVisible: Bool = true,
        isEnabled: Bool = true,
        showName: Bool = true,
        hilite: Bool = false,
        sharedText: Bool = false,
        showLines: Bool = false,
        iconID: Int16 = 0,
        textAlign: HyperCardTextAlign = .left,
        textFontID: Int16 = 3,
        textSize: UInt16 = 12,
        textStyle: UInt8 = 0,
        script: String = ""
    ) {
        self.id = id
        self.kind = kind
        self.isBackgroundPart = isBackgroundPart
        self.name = name
        self.rect = rect
        self.style = style
        self.isVisible = isVisible
        self.isEnabled = isEnabled
        self.showName = showName
        self.hilite = hilite
        self.sharedText = sharedText
        self.showLines = showLines
        self.iconID = iconID
        self.textAlign = textAlign
        self.textFontID = textFontID
        self.textSize = textSize
        self.textStyle = textStyle
        self.script = script
    }
}

/// Decompressed HyperCard `'BMAP'` block storing an optional 1-bit opacity mask and 1-bit
/// black-and-white artwork image.
///
/// Binary layout (`BMAP` block):
/// - `+0..+15`: Common 16-byte block header (`size`, `'BMAP'`, `id`, `filler`)
/// - `+16..+19`: Reserved (`0`)
/// - `+20..+23`: Version/flags (`0x00010000`)
/// - `+24..+31`: `cardRect` (`top, left, bottom, right`)
/// - `+32..+39`: `maskRect`
/// - `+40..+47`: `imageRect`
/// - `+48..+55`: Reserved (`0`)
/// - `+56..+59` (`UInt32`): `maskSize` (compressed WOBA byte count)
/// - `+60..+63` (`UInt32`): `imageSize` (compressed WOBA byte count)
/// - `+64..`: `maskData` (`maskSize` bytes) followed by `imageData` (`imageSize` bytes).
public struct HyperCardBitmap: Sendable, Equatable {
    /// Block ID referenced by `BKGD.bitmapID` or `CARD.bitmapID`.
    public let id: Int32
    /// Full card bounding rectangle recorded in the `BMAP` header.
    public let cardRect: HyperCardRect
    /// Bounding rectangle of the opacity mask (`mask == 1` punches opaque white).
    public let maskRect: HyperCardRect
    /// Bounding rectangle of the 1-bit ink image (`image == 1` draws black).
    public let imageRect: HyperCardRect
    /// Decompressed 1-bit mask rows (32-pixel aligned left/right bounds).
    public let maskBits: [UInt8]
    /// 32-pixel aligned left coordinate of `maskBits`.
    public let maskAlignedLeft: Int
    /// Bytes per scanline in `maskBits`.
    public let maskRowBytes: Int
    /// `true` when `maskRect` is non-empty and `maskSize == 0` (HyperCard shorthand for solid opaque mask).
    public let maskIsSolidRect: Bool
    /// Decompressed 1-bit ink image rows (32-pixel aligned left/right bounds).
    public let imageBits: [UInt8]
    /// 32-pixel aligned left coordinate of `imageBits`.
    public let imageAlignedLeft: Int
    /// Bytes per scanline in `imageBits`.
    public let imageRowBytes: Int

    /// Tests whether the mask pixel at card coordinate `(x, y)` is opaque (`1`).
    public func isMaskOpaque(atX x: Int, y: Int) -> Bool {
        guard !maskRect.isEmpty,
              x >= maskRect.left, x < maskRect.right,
              y >= maskRect.top, y < maskRect.bottom else {
            return false
        }
        if maskIsSolidRect { return true }
        let localX = x - maskAlignedLeft
        let localY = y - maskRect.top
        guard localX >= 0, localY >= 0, maskRowBytes > 0 else { return false }
        let idx = localY * maskRowBytes + (localX >> 3)
        guard idx < maskBits.count else { return false }
        return (maskBits[idx] & (0x80 >> (localX & 7))) != 0
    }

    /// Tests whether the ink image pixel at card coordinate `(x, y)` is black (`1`).
    public func isImageBlack(atX x: Int, y: Int) -> Bool {
        guard !imageRect.isEmpty,
              x >= imageRect.left, x < imageRect.right,
              y >= imageRect.top, y < imageRect.bottom else {
            return false
        }
        let localX = x - imageAlignedLeft
        let localY = y - imageRect.top
        guard localX >= 0, localY >= 0, imageRowBytes > 0 else { return false }
        let idx = localY * imageRowBytes + (localX >> 3)
        guard idx < imageBits.count else { return false }
        return (imageBits[idx] & (0x80 >> (localX & 7))) != 0
    }
}

/// Parsed HyperCard `'BKGD'` (background) block shared by one or more cards.
///
/// Binary layout (`BKGD` block):
/// - `+0..+15`: Common 16-byte block header (`size`, `'BKGD'`, `id`, `filler`)
/// - `+16..+19` (`Int32`): `bitmapID` (`0` = no background picture)
/// - `+20..+21` (`UInt16`): `flags` (`0x4000` cantDelete, `0x2000` hidePicture, `0x0800` dontSearch)
/// - `+24..+27` (`UInt32`): `cardCount`
/// - `+28..+31` (`Int32`): `nextBkgndID`
/// - `+32..+35` (`Int32`): `prevBkgndID`
/// - `+36..+37` (`UInt16`): `partCount`
/// - `+40..+43` (`UInt32`): `partListSize`
/// - `+44..+45` (`UInt16`): `contentCount`
/// - `+46..+49` (`UInt32`): `contentListSize`
/// - `+50` (`0x32`): `Part[]`, `PartContent[]`, null-terminated `name`, null-terminated `script`.
public struct HyperCardBackground: Sendable, Equatable {
    /// Unique background block ID.
    public let id: Int32
    /// Background name (empty if unnamed).
    public let name: String
    /// Referenced `'BMAP'` block ID (`0` = none).
    public let bitmapID: Int32
    /// `true` when background artwork should be composited (`(flags & 0x2000) == 0`).
    public let showPicture: Bool
    /// `true` if `cantDelete` flag (`0x4000`) is set.
    public let cantDelete: Bool
    /// `true` if `dontSearch` flag (`0x0800`) is set.
    public let dontSearch: Bool
    /// Ordered list of background buttons and fields.
    public let parts: [HyperCardPart]
    /// Shared text contents keyed by background `partID` (for `sharedText` fields).
    public let sharedContents: [Int16: String]
    /// HyperTalk script attached to this background.
    public let script: String
}

/// Parsed HyperCard `'CARD'` block representing a single card in a stack.
///
/// Binary layout (`CARD` block):
/// - `+0..+15`: Common 16-byte block header (`size`, `'CARD'`, `id`, `filler`)
/// - `+16..+19` (`Int32`): `bitmapID` (`0` = no card picture)
/// - `+20..+21` (`UInt16`): `flags` (`0x4000` cantDelete, `0x2000` hidePicture, `0x1000` marked, `0x0800` dontSearch)
/// - `+32..+35` (`Int32`): `pageID`
/// - `+36..+39` (`Int32`): `backgroundID`
/// - `+40..+41` (`UInt16`): `partCount`
/// - `+44..+47` (`UInt32`): `partListSize`
/// - `+48..+49` (`UInt16`): `contentCount`
/// - `+50..+53` (`UInt32`): `contentListSize`
/// - `+54` (`0x36`): `Part[]`, `PartContent[]`, null-terminated `name`, null-terminated `script`.
public struct HyperCardCard: Sendable, Equatable {
    /// Unique card block ID.
    public let id: Int32
    /// ID of the `'BKGD'` block underlying this card.
    public let backgroundID: Int32
    /// Card name (empty if unnamed).
    public let name: String
    /// Referenced card-layer `'BMAP'` block ID (`0` = transparent / none).
    public let bitmapID: Int32
    /// `true` when card artwork should be composited (`(flags & 0x2000) == 0`).
    public let showPicture: Bool
    /// `true` if the HyperCard 2.x `marked` flag (`0x1000`) is set.
    public let isMarked: Bool
    /// `true` if `cantDelete` flag (`0x4000`) is set.
    public let cantDelete: Bool
    /// `true` if `dontSearch` flag (`0x0800`) is set.
    public let dontSearch: Bool
    /// Ordered list of card-layer buttons and fields.
    public let parts: [HyperCardPart]
    /// Per-card text contents for background fields, keyed by positive background `partID`.
    public let backgroundContents: [Int16: String]
    /// Per-card text contents for card fields, keyed by card `partID` (stored negated in binary).
    public let cardContents: [Int16: String]
    /// HyperTalk script attached to this card.
    public let script: String
}

/// A single HyperTalk script entry extracted from a stack, background, card, button, or field.
public struct HyperCardScriptEntry: Sendable, Equatable, Codable {
    /// Object category (`"Stack"`, `"Background"`, `"Card"`, `"Bkgnd Button"`, `"Bkgnd Field"`, `"Card Button"`, `"Card Field"`).
    public let ownerKind: String
    /// HyperCard object ID (`-1` for stack).
    public let ownerID: Int32
    /// Object name (may be empty if unnamed).
    public let ownerName: String
    /// Optional 0-based card index when owned by a card or card part.
    public let cardIndex: Int?
    /// Decoded HyperTalk source code (with `\n` line endings).
    public let script: String

    /// Concise Classic Mac display title (e.g. `"Stack Script"`, `"Card Button \"Next\" (#1)"`).
    public var displayTitle: String {
        if ownerKind == "Stack" {
            return "Stack Script"
        }
        let quotedName = ownerName.isEmpty ? "" : " \"\(ownerName)\""
        return "\(ownerKind)\(quotedName) (#\(ownerID))"
    }

    /// Number of lines in `script`.
    public var lineCount: Int {
        guard !script.isEmpty else { return 0 }
        return script.split(separator: "\n", omittingEmptySubsequences: false).count
    }
}

/// Complete parsed representation of a Classic Macintosh HyperCard 1.x or 2.x (`'STAK'`) stack.
public struct HyperCardStack: Sendable, Equatable {
    /// Raw stack format field from `STAK` offset `+16..+19` (`1...8` = HC 1.x, `9...10` = HC 2.x).
    public let formatVersion: UInt32
    /// Formatted HyperCard version string that created the stack (e.g. `"2.4.1"` or `"1.2.5"`).
    public let createdByVersion: String
    /// Formatted HyperCard version string that last modified the stack.
    public let modifiedByVersion: String
    /// Card width in pixels (always `512` in HyperCard 1.x; custom in HyperCard 2.x, default `512`).
    public let cardWidth: Int
    /// Card height in pixels (always `342` in HyperCard 1.x; custom in HyperCard 2.x, default `342`).
    public let cardHeight: Int
    /// HyperCard user level (`1` = Browsing, `2` = Typing, `3` = Painting, `4` = Authoring, `5` = Scripting).
    public let userLevel: UInt16
    /// Raw stack flags word from `STAK` offset `+76..+77`.
    public let flags: UInt16
    /// `true` when `passwordHash` (`STAK` offset `+68..+71`) is non-zero.
    public let isPasswordProtected: Bool
    /// `true` if the input file was wrapped in a 128-byte MacBinary header.
    public let hadMacBinaryHeader: Bool
    /// Stack-level HyperTalk script (stored starting at `STAK` offset `+1536`).
    public let script: String
    /// Parsed background blocks in file order.
    public let backgrounds: [HyperCardBackground]
    /// Parsed card blocks ordered according to `LIST` / `PAGE` blocks (or file order as fallback).
    public let cards: [HyperCardCard]
    /// Decompressed `'BMAP'` bitmap blocks indexed by block ID.
    public let bitmaps: [Int32: HyperCardBitmap]
    /// Summary count of every block FourCharCode encountered while scanning the stack.
    public let blockCounts: [String: Int]

    /// `true` for HyperCard 2.x stacks (`formatVersion >= 9`).
    public var isHyperCard2: Bool { formatVersion >= 9 }
    /// `true` if `cantModify` (`0x8000`) is set.
    public var cantModify: Bool { (flags & 0x8000) != 0 }
    /// `true` if `cantDelete` (`0x4000`) is set.
    public var cantDelete: Bool { (flags & 0x4000) != 0 }
    /// `true` if `privateAccess` (`0x2000`) is set.
    public var privateAccess: Bool { (flags & 0x2000) != 0 }
    /// `true` if `cantAbort` (`0x0800`) is set.
    public var cantAbort: Bool { (flags & 0x0800) != 0 }
    /// `true` if `cantPeek` (`0x0400`) is set.
    public var cantPeek: Bool { (flags & 0x0400) != 0 }

    /// Human-readable user level label (`"Browsing"` .. `"Scripting"`).
    public var userLevelLabel: String {
        switch userLevel {
        case 1: return "1 (Browsing)"
        case 2: return "2 (Typing)"
        case 3: return "3 (Painting)"
        case 4: return "4 (Authoring)"
        case 5: return "5 (Scripting)"
        default: return "\(userLevel)"
        }
    }

    /// Looks up the background block associated with `card`.
    public func background(for card: HyperCardCard) -> HyperCardBackground? {
        backgrounds.first { $0.id == card.backgroundID } ?? backgrounds.first
    }

    /// Resolves the displayed text of a background or card part on a given card.
    ///
    /// Background fields with `sharedText == true` pull their text from `BKGD.sharedContents`;
    /// non-shared background fields pull from `CARD.backgroundContents`; card parts pull from
    /// `CARD.cardContents`.
    public func resolvedText(
        for part: HyperCardPart,
        on card: HyperCardCard,
        background: HyperCardBackground?
    ) -> String {
        if part.isBackgroundPart {
            if part.sharedText, let shared = background?.sharedContents[part.id] {
                return shared
            }
            if let perCard = card.backgroundContents[part.id] {
                return perCard
            }
            if let shared = background?.sharedContents[part.id] {
                return shared
            }
            return ""
        } else {
            return card.cardContents[part.id] ?? ""
        }
    }

    /// Returns every non-empty HyperTalk script across the entire stack (stack, backgrounds,
    /// background parts, cards, and card parts).
    public func allScripts() -> [HyperCardScriptEntry] {
        var entries: [HyperCardScriptEntry] = []
        if !script.isEmpty {
            entries.append(HyperCardScriptEntry(
                ownerKind: "Stack",
                ownerID: -1,
                ownerName: "",
                cardIndex: nil,
                script: script
            ))
        }
        for bkgnd in backgrounds {
            if !bkgnd.script.isEmpty {
                entries.append(HyperCardScriptEntry(
                    ownerKind: "Background",
                    ownerID: bkgnd.id,
                    ownerName: bkgnd.name,
                    cardIndex: nil,
                    script: bkgnd.script
                ))
            }
            for part in bkgnd.parts where !part.script.isEmpty {
                entries.append(HyperCardScriptEntry(
                    ownerKind: part.kind == .button ? "Bkgnd Button" : "Bkgnd Field",
                    ownerID: Int32(part.id),
                    ownerName: part.name,
                    cardIndex: nil,
                    script: part.script
                ))
            }
        }
        for (cardIdx, card) in cards.enumerated() {
            if !card.script.isEmpty {
                entries.append(HyperCardScriptEntry(
                    ownerKind: "Card",
                    ownerID: card.id,
                    ownerName: card.name,
                    cardIndex: cardIdx,
                    script: card.script
                ))
            }
            for part in card.parts where !part.script.isEmpty {
                entries.append(HyperCardScriptEntry(
                    ownerKind: part.kind == .button ? "Card Button" : "Card Field",
                    ownerID: Int32(part.id),
                    ownerName: part.name,
                    cardIndex: cardIdx,
                    script: part.script
                ))
            }
        }
        return entries
    }

    /// Formats all HyperTalk scripts in the stack into a clean plain-text export document.
    public func exportAllScriptsText(stackName: String) -> String {
        let scripts = allScripts()
        var lines: [String] = []
        lines.append("-- HyperTalk Scripts Exported from \"\(stackName)\"")
        lines.append("-- Format: HyperCard \(isHyperCard2 ? "2.x" : "1.x") (v\(formatVersion)) | \(cards.count) cards | \(backgrounds.count) backgrounds | \(cardWidth)x\(cardHeight)")
        lines.append("")
        if scripts.isEmpty {
            lines.append("-- (This stack contains no HyperTalk scripts.)")
        } else {
            for entry in scripts {
                let cardNote = entry.cardIndex.map { " [Card \($0 + 1)]" } ?? ""
                lines.append("-- ====================================================================")
                lines.append("-- \(entry.displayTitle)\(cardNote)")
                lines.append("-- ====================================================================")
                lines.append(entry.script)
                lines.append("")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Composites the card at `cardIndex` into a straight-alpha RGBA8888 bitmap (`cardWidth × cardHeight`).
    ///
    /// Layer order (matching Classic HyperCard's QuickDraw painting model):
    /// 1. Opaque white card background (`#FFFFFF`).
    /// 2. Background `BMAP` (if `background.showPicture` and `background.bitmapID != 0`):
    ///    first `mask` erases to white (`srcBic`), then `image` paints black (`srcOr`).
    /// 3. Optional background part overlays (fields + buttons) when `includePartOverlays == true`.
    /// 4. Card `BMAP` (if `card.showPicture` and `card.bitmapID != 0`):
    ///    first `mask` erases background/parts underneath to white (`srcBic`), then `image` paints black (`srcOr`).
    /// 5. Optional card part overlays (fields + buttons) when `includePartOverlays == true`.
    public func renderCardRGBA(
        cardIndex: Int,
        includePartOverlays: Bool = true
    ) -> (width: Int, height: Int, rgba: [UInt8]) {
        let w = max(1, min(4096, cardWidth))
        let h = max(1, min(4096, cardHeight))
        var rgba = [UInt8](repeating: 0xFF, count: w * h * 4)

        guard cardIndex >= 0, cardIndex < cards.count else {
            return (w, h, rgba)
        }
        let card = cards[cardIndex]
        let bkgnd = background(for: card)

        // 1. Background 1-bit WOBA bitmap layer
        if let bkgnd, bkgnd.showPicture, bkgnd.bitmapID != 0,
           let bkgndBitmap = bitmaps[bkgnd.bitmapID] {
            Self.compositeBitmap(bkgndBitmap, into: &rgba, width: w, height: h)
        }

        // Software-rasterized background & card parts (for PNG export & headless preview). Real cards cover
        // themselves a few times at most. A small file can hold 65,000 parts that each fill the whole
        // card, which would take hours, so later parts are left out.
        var remainingPixels = 100 * w * h + 1_000_000
        func drawParts(_ parts: [HyperCardPart]) {
            for part in parts where part.isVisible {
                let text = resolvedText(for: part, on: card, background: bkgnd)
                let visibleWidth = max(0, min(w, part.rect.right + 2) - max(0, part.rect.left))
                let visibleHeight = max(0, min(h, part.rect.bottom + 2) - max(0, part.rect.top))
                // The outline is walked in full, also where it lies outside the card.
                let outline = 4 * (max(0, part.rect.width) + max(0, part.rect.height))
                remainingPixels -= 2 * visibleWidth * visibleHeight + outline + 35 * (text.utf8.count + part.name.utf8.count) + 100
                guard remainingPixels > 0 else { return }
                Self.rasterizePart(part, text: text, into: &rgba, width: w, height: h)
            }
        }

        // 2. Background fields and buttons, which the card's picture can hide
        if includePartOverlays, let bkgnd {
            drawParts(bkgnd.parts)
        }

        // 3. Card 1-bit WOBA bitmap layer (card mask punches through the background)
        if card.showPicture, card.bitmapID != 0,
           let cardBitmap = bitmaps[card.bitmapID] {
            Self.compositeBitmap(cardBitmap, into: &rgba, width: w, height: h)
        }

        // 4. Card fields and buttons
        if includePartOverlays {
            drawParts(card.parts)
        }

        return (w, h, rgba)
    }

    /// Renders the card at `cardIndex` directly to a standard PNG image (`ISO/IEC 15948`)
    /// using the shared pure-Swift ``MacIconParser/encodePNG(rgba:width:height:)`` helper.
    public func renderCardPNG(cardIndex: Int, includePartOverlays: Bool = true) -> Data? {
        let rendered = renderCardRGBA(cardIndex: cardIndex, includePartOverlays: includePartOverlays)
        return MacIconParser.encodePNG(
            rgba: Data(rendered.rgba),
            width: rendered.width,
            height: rendered.height
        )
    }

    // MARK: - Software Bitmap & Part Rasterizer Helpers

    /// Composites a single ``HyperCardBitmap`` onto an RGBA buffer using QuickDraw `srcBic` (mask)
    /// followed by `srcOr` (image ink).
    private static func compositeBitmap(
        _ bitmap: HyperCardBitmap,
        into rgba: inout [UInt8],
        width: Int,
        height: Int
    ) {
        // Step A: Mask punches opaque white pixels over underlying layers.
        if !bitmap.maskRect.isEmpty {
            let y0 = max(0, bitmap.maskRect.top)
            let y1 = min(height, bitmap.maskRect.bottom)
            let x0 = max(0, bitmap.maskRect.left)
            let x1 = min(width, bitmap.maskRect.right)
            if y0 < y1 && x0 < x1 {
                for y in y0..<y1 {
                    let rowBase = y * width * 4
                    for x in x0..<x1 {
                        if bitmap.isMaskOpaque(atX: x, y: y) {
                            let dst = rowBase + x * 4
                            rgba[dst] = 0xFF
                            rgba[dst + 1] = 0xFF
                            rgba[dst + 2] = 0xFF
                            rgba[dst + 3] = 0xFF
                        }
                    }
                }
            }
        }

        // Step B: Ink image draws black pixels where bit == 1.
        if !bitmap.imageRect.isEmpty {
            let y0 = max(0, bitmap.imageRect.top)
            let y1 = min(height, bitmap.imageRect.bottom)
            let x0 = max(0, bitmap.imageRect.left)
            let x1 = min(width, bitmap.imageRect.right)
            if y0 < y1 && x0 < x1 {
                for y in y0..<y1 {
                    let rowBase = y * width * 4
                    for x in x0..<x1 {
                        if bitmap.isImageBlack(atX: x, y: y) {
                            let dst = rowBase + x * 4
                            rgba[dst] = 0x00
                            rgba[dst + 1] = 0x00
                            rgba[dst + 2] = 0x00
                            rgba[dst + 3] = 0xFF
                        }
                    }
                }
            }
        }
    }

    /// Software-rasterizes a HyperCard button or field (frame, shadow/roundRect/checkbox/radio,
    /// and classic 5×7 monochrome bitmap text) into an RGBA canvas for PNG export.
    private static func rasterizePart(
        _ part: HyperCardPart,
        text: String,
        into rgba: inout [UInt8],
        width: Int,
        height: Int
    ) {
        let r = part.rect
        guard !r.isEmpty else { return }

        @inline(__always)
        func setPixel(_ x: Int, _ y: Int, black: Bool) {
            guard x >= 0, x < width, y >= 0, y < height else { return }
            let idx = (y * width + x) * 4
            let c: UInt8 = black ? 0x00 : 0xFF
            rgba[idx] = c; rgba[idx + 1] = c; rgba[idx + 2] = c; rgba[idx + 3] = 0xFF
        }

        func fillRect(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, black: Bool) {
            let cx0 = max(0, x0), cy0 = max(0, y0)
            let cx1 = min(width, x1), cy1 = min(height, y1)
            guard cx0 < cx1 && cy0 < cy1 else { return }
            let c: UInt8 = black ? 0x00 : 0xFF
            for y in cy0..<cy1 {
                let rowBase = y * width * 4
                for x in cx0..<cx1 {
                    let idx = rowBase + x * 4
                    rgba[idx] = c; rgba[idx + 1] = c; rgba[idx + 2] = c; rgba[idx + 3] = 0xFF
                }
            }
        }

        func strokeRect(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, black: Bool = true) {
            guard x1 > x0 && y1 > y0 else { return }
            for x in x0..<x1 {
                setPixel(x, y0, black: black)
                setPixel(x, y1 - 1, black: black)
            }
            for y in y0..<y1 {
                setPixel(x0, y, black: black)
                setPixel(x1 - 1, y, black: black)
            }
        }

        switch part.style {
        case .transparent:
            break
        case .opaque:
            fillRect(r.left, r.top, r.right, r.bottom, black: false)
        case .rectangle:
            fillRect(r.left, r.top, r.right, r.bottom, black: part.kind == .button && part.hilite)
            strokeRect(r.left, r.top, r.right, r.bottom)
        case .shadow:
            fillRect(r.left + 2, r.top + 2, r.right + 2, r.bottom + 2, black: true)
            fillRect(r.left, r.top, r.right, r.bottom, black: part.kind == .button && part.hilite)
            strokeRect(r.left, r.top, r.right, r.bottom)
        case .roundRect, .standard, .defaultButton, .popup:
            let inverted = part.kind == .button && part.hilite
            fillRect(r.left + 1, r.top + 1, r.right - 1, r.bottom - 1, black: inverted)
            // Classic 1px rounded corner outline
            for x in (r.left + 2)..<max(r.left + 2, r.right - 2) {
                setPixel(x, r.top, black: true)
                setPixel(x, r.bottom - 1, black: true)
            }
            for y in (r.top + 2)..<max(r.top + 2, r.bottom - 2) {
                setPixel(r.left, y, black: true)
                setPixel(r.right - 1, y, black: true)
            }
            setPixel(r.left + 1, r.top + 1, black: true)
            setPixel(r.right - 2, r.top + 1, black: true)
            setPixel(r.left + 1, r.bottom - 2, black: true)
            setPixel(r.right - 2, r.bottom - 2, black: true)
            if part.style == .defaultButton {
                strokeRect(r.left - 3, r.top - 3, r.right + 3, r.bottom + 3)
                strokeRect(r.left - 2, r.top - 2, r.right + 2, r.bottom + 2)
            }
        case .scrolling:
            fillRect(r.left, r.top, r.right, r.bottom, black: false)
            strokeRect(r.left, r.top, r.right, r.bottom)
            // Classic 15px right scrollbar track divider
            if r.width > 20 {
                let sbX = r.right - 15
                for y in r.top..<r.bottom { setPixel(sbX, y, black: true) }
            }
        case .checkBox:
            let boxSize = 11
            let by = r.top + max(0, (r.height - boxSize) / 2)
            fillRect(r.left + 2, by, r.left + 2 + boxSize, by + boxSize, black: false)
            strokeRect(r.left + 2, by, r.left + 2 + boxSize, by + boxSize)
            if part.hilite {
                for d in 2..<(boxSize - 2) {
                    setPixel(r.left + 2 + d, by + d, black: true)
                    setPixel(r.left + 2 + (boxSize - 1 - d), by + d, black: true)
                }
            }
        case .radioButton:
            let size = 11
            let by = r.top + max(0, (r.height - size) / 2)
            let cx = r.left + 2 + size / 2
            let cy = by + size / 2
            for dy in -5...5 {
                for dx in -5...5 {
                    let d2 = dx * dx + dy * dy
                    if d2 <= 25 {
                        setPixel(cx + dx, cy + dy, black: d2 >= 16 || (part.hilite && d2 <= 6))
                    }
                }
            }
        case .oval:
            strokeRect(r.left, r.top, r.right, r.bottom)
        case .unknown:
            strokeRect(r.left, r.top, r.right, r.bottom)
        }

        // Draw label/text using compact classic 5×7 monochrome bitmap font
        let displayText: String
        let textBlack: Bool
        let padLeft: Int
        let padTop: Int
        if part.kind == .button {
            guard part.showName, !part.name.isEmpty else { return }
            displayText = part.name
            textBlack = !(part.hilite && (part.style == .roundRect || part.style == .standard || part.style == .defaultButton || part.style == .rectangle || part.style == .shadow))
            if part.style == .checkBox || part.style == .radioButton {
                padLeft = 18
                padTop = max(2, (r.height - 7) / 2)
            } else {
                let textW = displayText.count * 6
                padLeft = max(4, (r.width - textW) / 2)
                padTop = max(2, (r.height - 7) / 2)
            }
        } else {
            guard !text.isEmpty else { return }
            displayText = text
            textBlack = true
            padLeft = 5
            padTop = 4
        }

        let maxRight = part.style == .scrolling ? max(r.left + 4, r.right - 17) : (r.right - 3)
        var curX = r.left + padLeft
        var curY = r.top + padTop
        for scalar in displayText.unicodeScalars {
            if scalar == "\n" || scalar == "\r" {
                curX = r.left + padLeft
                curY += 10
                if curY + 7 >= r.bottom { break }
                continue
            }
            if curX + 5 > maxRight {
                if part.kind == .button { break }
                curX = r.left + padLeft
                curY += 10
                if curY + 7 >= r.bottom { break }
            }
            let glyph = bitmapGlyph5x7(scalar.value)
            for row in 0..<7 {
                let bits = glyph[row]
                for col in 0..<5 {
                    if (bits & (0x10 >> col)) != 0 {
                        setPixel(curX + col, curY + row, black: textBlack)
                    }
                }
            }
            curX += 6
        }
    }

    /// Minimal 5×7 uppercase/lowercase/digit ASCII bitmap glyph table for standalone PNG export.
    private static func bitmapGlyph5x7(_ code: UInt32) -> [UInt8] {
        let c = (code >= 97 && code <= 122) ? (code - 32) : code
        switch c {
        case 0x20: return [0, 0, 0, 0, 0, 0, 0]
        case 0x21: return [0x04, 0x04, 0x04, 0x04, 0x04, 0x00, 0x04] // !
        case 0x22: return [0x0A, 0x0A, 0x00, 0x00, 0x00, 0x00, 0x00] // "
        case 0x23: return [0x0A, 0x1F, 0x0A, 0x0A, 0x1F, 0x0A, 0x00] // #
        case 0x27: return [0x04, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00] // '
        case 0x28: return [0x02, 0x04, 0x08, 0x08, 0x08, 0x04, 0x02] // (
        case 0x29: return [0x08, 0x04, 0x02, 0x02, 0x02, 0x04, 0x08] // )
        case 0x2C: return [0x00, 0x00, 0x00, 0x00, 0x04, 0x04, 0x08] // ,
        case 0x2D: return [0x00, 0x00, 0x00, 0x1F, 0x00, 0x00, 0x00] // -
        case 0x2E: return [0x00, 0x00, 0x00, 0x00, 0x00, 0x06, 0x06] // .
        case 0x2F: return [0x01, 0x02, 0x02, 0x04, 0x08, 0x08, 0x10] // /
        case 0x30: return [0x0E, 0x11, 0x13, 0x15, 0x19, 0x11, 0x0E] // 0
        case 0x31: return [0x04, 0x0C, 0x04, 0x04, 0x04, 0x04, 0x0E] // 1
        case 0x32: return [0x0E, 0x11, 0x01, 0x06, 0x08, 0x10, 0x1F] // 2
        case 0x33: return [0x1F, 0x02, 0x04, 0x06, 0x01, 0x11, 0x0E] // 3
        case 0x34: return [0x02, 0x06, 0x0A, 0x12, 0x1F, 0x02, 0x02] // 4
        case 0x35: return [0x1F, 0x10, 0x1E, 0x01, 0x01, 0x11, 0x0E] // 5
        case 0x36: return [0x06, 0x08, 0x10, 0x1E, 0x11, 0x11, 0x0E] // 6
        case 0x37: return [0x1F, 0x01, 0x02, 0x04, 0x08, 0x08, 0x08] // 7
        case 0x38: return [0x0E, 0x11, 0x11, 0x0E, 0x11, 0x11, 0x0E] // 8
        case 0x39: return [0x0E, 0x11, 0x11, 0x0F, 0x01, 0x02, 0x0C] // 9
        case 0x3A: return [0x00, 0x06, 0x06, 0x00, 0x06, 0x06, 0x00] // :
        case 0x3F: return [0x0E, 0x11, 0x01, 0x06, 0x04, 0x00, 0x04] // ?
        case 0x41: return [0x0E, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11] // A
        case 0x42: return [0x1E, 0x11, 0x11, 0x1E, 0x11, 0x11, 0x1E] // B
        case 0x43: return [0x0E, 0x11, 0x10, 0x10, 0x10, 0x11, 0x0E] // C
        case 0x44: return [0x1C, 0x12, 0x11, 0x11, 0x11, 0x12, 0x1C] // D
        case 0x45: return [0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x1F] // E
        case 0x46: return [0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x10] // F
        case 0x47: return [0x0E, 0x11, 0x10, 0x17, 0x11, 0x11, 0x0F] // G
        case 0x48: return [0x11, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11] // H
        case 0x49: return [0x0E, 0x04, 0x04, 0x04, 0x04, 0x04, 0x0E] // I
        case 0x4A: return [0x07, 0x02, 0x02, 0x02, 0x02, 0x12, 0x0C] // J
        case 0x4B: return [0x11, 0x12, 0x14, 0x18, 0x14, 0x12, 0x11] // K
        case 0x4C: return [0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x1F] // L
        case 0x4D: return [0x11, 0x1B, 0x15, 0x15, 0x11, 0x11, 0x11] // M
        case 0x4E: return [0x11, 0x19, 0x15, 0x13, 0x11, 0x11, 0x11] // N
        case 0x4F: return [0x0E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E] // O
        case 0x50: return [0x1E, 0x11, 0x11, 0x1E, 0x10, 0x10, 0x10] // P
        case 0x51: return [0x0E, 0x11, 0x11, 0x11, 0x15, 0x12, 0x0D] // Q
        case 0x52: return [0x1E, 0x11, 0x11, 0x1E, 0x14, 0x12, 0x11] // R
        case 0x53: return [0x0F, 0x10, 0x10, 0x0E, 0x01, 0x01, 0x1E] // S
        case 0x54: return [0x1F, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04] // T
        case 0x55: return [0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E] // U
        case 0x56: return [0x11, 0x11, 0x11, 0x11, 0x11, 0x0A, 0x04] // V
        case 0x57: return [0x11, 0x11, 0x11, 0x15, 0x15, 0x1B, 0x11] // W
        case 0x58: return [0x11, 0x11, 0x0A, 0x04, 0x0A, 0x11, 0x11] // X
        case 0x59: return [0x11, 0x11, 0x0A, 0x04, 0x04, 0x04, 0x04] // Y
        case 0x5A: return [0x1F, 0x01, 0x02, 0x04, 0x08, 0x10, 0x1F] // Z
        default: return [0x00, 0x0E, 0x0A, 0x0A, 0x0E, 0x00, 0x00]
        }
    }
}

// MARK: - HyperCard Stack Decoder & WOBA Decompressor

/// Pure-Swift, WASI-safe, strict-memory-safe parser for Classic Macintosh HyperCard 1.x / 2.x
/// (`'STAK'`) stack files and WOBA ("Wrath of Bill Atkinson") 1-bit bitmaps.
///
/// Stack file framing:
/// - Optional 128-byte MacBinary I/II/III wrapper (auto-detected if HFS type is `'STAK'`).
/// - Sequential big-endian blocks starting at offset `0`, each with a 16-byte header:
///   - `+0..+3` (`UInt32`): total block size (including the 16-byte header)
///   - `+4..+7` (`4 ASCII bytes`): block FourCharCode (`STAK`, `MAST`, `LIST`, `PAGE`, `BKGD`,
///     `CARD`, `BMAP`, `FTBL`, `STBL`, `FREE`, `TAIL`)
///   - `+8..+11` (`Int32`): block ID (`-1` for `STAK`)
///   - `+12..+15` (`UInt32`): filler
public enum HyperCardStackDecoder {
    /// Standard Compact Mac / HyperCard 1.x card width in pixels (`512`).
    public static let defaultCardWidth: Int = 512
    /// Standard Compact Mac / HyperCard 1.x card height in pixels (`342`).
    public static let defaultCardHeight: Int = 342
    /// Standard MacBinary header size in bytes (`128`).
    private static let macBinaryHeaderLength: Int = 128
    /// Maximum total size of all decompressed `BMAP` planes kept for one stack (256 MiB).
    ///
    /// A 66-byte `BMAP` block can declare an 8 MB pair of planes, so the file size does not bound
    /// memory. A full 512 x 342 card picture takes 43,776 bytes for mask and image together; the limit
    /// holds more than 6,000 of those. Pictures past the limit are left out, while card text, parts,
    /// and scripts still load.
    static let maxTotalBitmapBytes: Int = 256 * 1024 * 1024

    /// Returns `true` if `data` starts with a valid HyperCard `'STAK'` header block (either raw
    /// at offset `0` or inside a 128-byte MacBinary wrapper).
    public static func looksLikeHyperCardStack(_ data: Data) -> Bool {
        let payload = unwrapMacBinaryIfPresent(data).payload
        guard payload.count >= 64 else { return false }
        let blockSize = payload.readLength(at: 0)
        guard blockSize >= 64, blockSize <= payload.count else { return false }
        return payload.byte(at: 4) == 0x53 // 'S'
            && payload.byte(at: 5) == 0x54 // 'T'
            && payload.byte(at: 6) == 0x41 // 'A'
            && payload.byte(at: 7) == 0x4B // 'K'
    }

    /// Parses a Classic HyperCard 1.x or 2.x (`'STAK'`) stack data fork into a ``HyperCardStack``.
    ///
    /// - Parameter data: Raw stack data fork bytes or a MacBinary-wrapped `'STAK'` file.
    /// - Returns: A parsed ``HyperCardStack``, or `nil` if the data is not a valid HyperCard stack.
    public static func decode(_ data: Data) -> HyperCardStack? {
        let unwrapped = unwrapMacBinaryIfPresent(data)
        let payload = unwrapped.payload
        guard looksLikeHyperCardStack(payload) else { return nil }

        // Sequential block scan across the entire stack file.
        var offset = 0
        var blockCounts: [String: Int] = [:]

        var stakBlock: Data?
        var listBlock: Data?
        var pageBlocks: [Int32: Data] = [:]
        var backgrounds: [HyperCardBackground] = []
        var cardsByID: [Int32: HyperCardCard] = [:]
        var cardFileOrder: [Int32] = []
        var bitmaps: [Int32: HyperCardBitmap] = [:]
        var bitmapAllowance = maxTotalBitmapBytes

        // First pass: capture STAK metadata so we know formatVersion (1.x vs 2.x) when decoding
        // subsequent CARD/BKGD/LIST/PAGE/BMAP blocks.
        let stakSize = payload.readLength(at: 0)
        guard stakSize >= 64, stakSize <= payload.count,
              let firstBlock = payload.safeSubdata(offset: 0, length: stakSize) else {
            return nil
        }
        stakBlock = firstBlock
        let formatVersion = firstBlock.readUInt32(at: 16)
        let isHC2 = formatVersion >= 9

        // Walk every block from offset 0 through TAIL / EOF.
        while offset + 16 <= payload.count {
            let blockSize = payload.readLength(at: offset)
            guard blockSize >= 16, blockSize <= payload.count - offset else { break }

            let tagBytes: [UInt8] = [
                payload.byte(at: offset + 4) ?? 0,
                payload.byte(at: offset + 5) ?? 0,
                payload.byte(at: offset + 6) ?? 0,
                payload.byte(at: offset + 7) ?? 0,
            ]
            let tag = String(bytes: tagBytes, encoding: .ascii) ?? "????"
            let blockID = payload.readInt32(at: offset + 8)
            blockCounts[tag, default: 0] += 1

            if let stored = payload.safeSubdata(offset: offset, length: blockSize) {
                let block = isHC2 ? stored : inVersion2Layout(stored, tag: tag)
                switch tag {
                case "STAK":
                    if stakBlock == nil { stakBlock = block }
                case "MAST":
                    // Master block lookup table (counted in blockCounts; sequential scan already visits all live blocks).
                    break
                case "LIST":
                    listBlock = block
                case "PAGE":
                    pageBlocks[blockID] = block
                case "BKGD":
                    if let bg = parseBackgroundBlock(block, id: blockID, isHC2: isHC2) {
                        backgrounds.append(bg)
                    }
                case "CARD":
                    if let card = parseCardBlock(block, id: blockID, isHC2: isHC2) {
                        cardsByID[card.id] = card
                        cardFileOrder.append(card.id)
                    }
                case "BMAP":
                    if let bmap = parseBitmapBlock(block, id: blockID, allowance: &bitmapAllowance) {
                        bitmaps[bmap.id] = bmap
                    }
                case "TAIL":
                    offset += blockSize
                    continue
                default:
                    break
                }
            }

            offset += blockSize
        }

        guard let stak = stakBlock else { return nil }

        // Parse STAK header metadata (HyperCard StackFormat spec).
        let passwordHash = stak.readUInt32(at: 68)
        let userLevel = stak.readUInt16(at: 72)
        let flags = stak.readUInt16(at: 76)
        let createdBy = formatBCDVersion(stak.readUInt32(at: 96))
        let modifiedBy = formatBCDVersion(stak.readUInt32(at: 104))

        // Card dimensions: HyperCard 1.x is fixed 512x342. HyperCard 2.x stores the height at +440 and the width
        // at +442, and 0 in both means 512x342 (HyperCardPreview `StackFormat.md`; checked with its real stacks,
        // where +432 and +436 hold the IDs of the font and style tables).
        var cardHeight = defaultCardHeight
        var cardWidth = defaultCardWidth
        if isHC2 && stak.count >= 444 {
            let h = Int(stak.readUInt16(at: 440))
            let w = Int(stak.readUInt16(at: 442))
            if w >= 64 && w <= 2048 && h >= 64 && h <= 2048 {
                cardWidth = w
                cardHeight = h
            }
        }

        // Stack HyperTalk script begins at STAK offset +1536 (null-terminated MacRoman C string).
        let stackScript: String
        if stak.count > 1536 {
            stackScript = extractScript(from: stak, startingAt: 1536, isHC2: isHC2)
        } else {
            stackScript = ""
        }

        // Resolve canonical card order via LIST -> PAGE entries, falling back to CARD file order.
        let orderedCardIDs = resolveCardOrder(
            listBlock: listBlock,
            pageBlocks: pageBlocks,
            cardsByID: cardsByID,
            fallbackOrder: cardFileOrder
        )
        let orderedCards = orderedCardIDs.compactMap { cardsByID[$0] }

        return HyperCardStack(
            formatVersion: formatVersion,
            createdByVersion: createdBy,
            modifiedByVersion: modifiedBy,
            cardWidth: cardWidth,
            cardHeight: cardHeight,
            userLevel: userLevel,
            flags: flags,
            isPasswordProtected: passwordHash != 0,
            hadMacBinaryHeader: unwrapped.wasMacBinary,
            script: stackScript,
            backgrounds: backgrounds,
            cards: orderedCards,
            bitmaps: bitmaps,
            blockCounts: blockCounts
        )
    }

    // MARK: - Block Parsers (LIST / PAGE / BKGD / CARD / BMAP)

    /// A block of a HyperCard 1.x stack, moved to where HyperCard 2.x has its fields.
    ///
    /// The header of these blocks has no 4 empty bytes after the ID, so all that follows is 4 bytes earlier,
    /// except the page references of `LIST` (section "Stacks of HyperCard 1.xx" of StackFormat.md in
    /// Pierre Lorenzi's HyperCardPreview, and its test file TestV1.stack). `PAGE` is left as it is: its entries
    /// are in the same place, and nothing else of it is used.
    private static func inVersion2Layout(_ block: Data, tag: String) -> Data {
        switch tag {
        case "BKGD", "CARD", "BMAP":
            return block.prefix(12) + Data(count: 4) + block.dropFirst(12)
        case "LIST" where block.count >= 48:
            return block.prefix(12) + Data(count: 4) + block.dropFirst(12).prefix(32) + block.dropFirst(48)
        default:
            return block
        }
    }

    /// Extracts canonical card ordering from the `LIST` and `PAGE` blocks.
    ///
    /// `LIST` layout:
    /// - `+16..+19`: `pageCount` (`UInt32`)
    /// - `+28..+29`: `cardEntrySize` (`UInt16`): size of a card's entry in a `PAGE` block. 16 in small
    ///   stacks, 36 in the Home stack.
    /// - `+30..+31`: number of 32-bit integers in the search index of a card (`UInt16`, `2` in those stacks)
    /// - `+48..`: `pageCount` page references of 6 bytes: 4-byte `pageID` + 2-byte `cardCount`.
    ///
    /// Checked with 19 stacks that HyperCard 2.x wrote, among them its Home stack and one of 200 cards in 3
    /// pages (the test files of Pierre Lorenzi's HyperCardPreview): read this way, the pages name each card
    /// once.
    ///
    /// `PAGE` layout:
    /// - `+24..`: `cardCount` entries of `cardEntrySize` bytes, each starting with 4-byte `cardID`.
    private static func resolveCardOrder(
        listBlock: Data?,
        pageBlocks: [Int32: Data],
        cardsByID: [Int32: HyperCardCard],
        fallbackOrder: [Int32]
    ) -> [Int32] {
        var result: [Int32] = []
        var seen: Set<Int32> = []
        // A page belongs to the list once. Reading repeats would let 4,096 list entries that name one
        // large page cost billions of steps, and could never add a card that is not in `seen` already.
        var visitedPages: Set<Int32> = []

        if let list = listBlock, list.count >= 48 {
            let pageCount = list.readLength(at: 16)
            let pageEntrySize = 6
            let cardEntrySize = max(4, Int(list.readUInt16(at: 28)))

            var pos = 48
            for _ in 0..<min(pageCount, 4096) {
                guard pos + pageEntrySize <= list.count else { break }
                let pageID = list.readInt32(at: pos)
                let expectedInPage = Int(list.readUInt16(at: pos + 4))
                pos += pageEntrySize

                if let page = pageBlocks[pageID], page.count >= 24, visitedPages.insert(pageID).inserted {
                    var pPos = 24
                    let maxEntries = expectedInPage > 0
                        ? expectedInPage
                        : ((page.count - 24) / cardEntrySize)
                    for _ in 0..<maxEntries {
                        guard pPos + 4 <= page.count else { break }
                        let cardID = page.readInt32(at: pPos)
                        pPos += cardEntrySize
                        if cardsByID[cardID] != nil && seen.insert(cardID).inserted {
                            result.append(cardID)
                        }
                    }
                }
            }
        }

        // Append any cards missed by an absent or partial LIST/PAGE index.
        for cardID in fallbackOrder where seen.insert(cardID).inserted {
            result.append(cardID)
        }
        return result
    }

    /// Parses a `'BKGD'` (background) block (`headerSize = 50` / `0x32`).
    private static func parseBackgroundBlock(
        _ block: Data,
        id: Int32,
        isHC2: Bool
    ) -> HyperCardBackground? {
        guard block.count >= 50 else { return nil }
        let bitmapID = block.readInt32(at: 16)
        let flags = block.readUInt16(at: 20)
        let partCount = Int(block.readUInt16(at: 36))
        let partListSize = block.readLength(at: 40)
        let contentCount = Int(block.readUInt16(at: 44))
        let contentListSize = block.readLength(at: 46)

        let partsStart = 50
        let partsEnd = partsStart + min(partListSize, block.count - partsStart)
        let parts = parseParts(
            in: block,
            start: partsStart,
            end: partsEnd,
            expectedCount: partCount,
            isBackground: true,
            isHC2: isHC2
        )

        let contentsStart = partsEnd
        let contentsEnd = contentsStart + min(contentListSize, block.count - contentsStart)
        let parsedContents = parsePartContents(
            in: block,
            start: contentsStart,
            end: contentsEnd,
            expectedCount: contentCount,
            isHC2: isHC2
        )
        // Background block contents store shared text keyed by positive partID.
        var shared: [Int16: String] = [:]
        for (rawID, text) in parsedContents {
            shared[positivePartID(rawID)] = text
        }

        let (name, script) = parseNameAndScript(in: block, startingAt: contentsEnd, isHC2: isHC2)

        return HyperCardBackground(
            id: id,
            name: name,
            bitmapID: bitmapID,
            showPicture: (flags & 0x2000) == 0,
            cantDelete: (flags & 0x4000) != 0,
            dontSearch: (flags & 0x0800) != 0,
            parts: parts,
            sharedContents: shared,
            script: script
        )
    }

    /// Returns the positive part ID for a signed `PartContent` ID (negative marks card-layer text).
    ///
    /// `Int16.min` (`0x8000`) has no positive counterpart; it maps to `Int16.max` instead of trapping.
    private static func positivePartID(_ rawID: Int16) -> Int16 {
        rawID == Int16.min ? Int16.max : abs(rawID)
    }

    /// Parses a `'CARD'` block (`headerSize = 54` / `0x36`).
    private static func parseCardBlock(
        _ block: Data,
        id: Int32,
        isHC2: Bool
    ) -> HyperCardCard? {
        guard block.count >= 54 else { return nil }
        let bitmapID = block.readInt32(at: 16)
        let flags = block.readUInt16(at: 20)
        let backgroundID = block.readInt32(at: 36)
        let partCount = Int(block.readUInt16(at: 40))
        let partListSize = block.readLength(at: 44)
        let contentCount = Int(block.readUInt16(at: 48))
        let contentListSize = block.readLength(at: 50)

        let partsStart = 54
        let partsEnd = partsStart + min(partListSize, block.count - partsStart)
        let parts = parseParts(
            in: block,
            start: partsStart,
            end: partsEnd,
            expectedCount: partCount,
            isBackground: false,
            isHC2: isHC2
        )

        let contentsStart = partsEnd
        let contentsEnd = contentsStart + min(contentListSize, block.count - contentsStart)
        let parsedContents = parsePartContents(
            in: block,
            start: contentsStart,
            end: contentsEnd,
            expectedCount: contentCount,
            isHC2: isHC2
        )

        var bgContents: [Int16: String] = [:]
        var cardContents: [Int16: String] = [:]
        for (rawID, text) in parsedContents {
            if rawID >= 0 {
                bgContents[rawID] = text
            } else {
                // Card-layer part contents use negative part IDs (`-partID`).
                cardContents[positivePartID(rawID)] = text
            }
        }

        let (name, script) = parseNameAndScript(in: block, startingAt: contentsEnd, isHC2: isHC2)

        return HyperCardCard(
            id: id,
            backgroundID: backgroundID,
            name: name,
            bitmapID: bitmapID,
            showPicture: (flags & 0x2000) == 0,
            isMarked: (flags & 0x1000) != 0,
            cantDelete: (flags & 0x4000) != 0,
            dontSearch: (flags & 0x0800) != 0,
            parts: parts,
            backgroundContents: bgContents,
            cardContents: cardContents,
            script: script
        )
    }

    /// Parses a sequence of `Part` records (buttons and fields) inside a `BKGD` or `CARD` block.
    private static func parseParts(
        in block: Data,
        start: Int,
        end: Int,
        expectedCount: Int,
        isBackground: Bool,
        isHC2: Bool
    ) -> [HyperCardPart] {
        var parts: [HyperCardPart] = []
        parts.reserveCapacity(min(expectedCount, 256))
        var pos = start

        for _ in 0..<expectedCount {
            guard pos + 30 <= end else { break }
            let partSize = Int(block.readUInt16(at: pos))
            guard partSize >= 30, pos + partSize <= end else { break }

            let partID = Int16(bitPattern: block.readUInt16(at: pos + 2))
            let rawType = block.byte(at: pos + 4) ?? 1
            let kind: HyperCardPartKind = (rawType == 2) ? .field : .button
            let flagsLow = block.byte(at: pos + 5) ?? 0
            let rect = readRect(in: block, at: pos + 6)
            let flagsExt = block.byte(at: pos + 14) ?? 0
            let styleByte = block.byte(at: pos + 15) ?? 0
            let iconID = Int16(bitPattern: block.readUInt16(at: pos + 18))
            let rawAlign = Int16(bitPattern: block.readUInt16(at: pos + 20))
            let fontID = Int16(bitPattern: block.readUInt16(at: pos + 22))
            let rawFontSize = block.readUInt16(at: pos + 24)
            let textStyle = block.byte(at: pos + 26) ?? 0

            // Null-terminated MacRoman name at +30, optional filler byte, then null-terminated script.
            let recordEnd = pos + partSize
            let (name, afterName) = readCString(in: block, start: pos + 30, end: recordEnd)
            var scriptStart = afterName
            if scriptStart < recordEnd && (block.byte(at: scriptStart) ?? 1) == 0 {
                // Skip standard 1-byte filler between part name and part script.
                scriptStart += 1
            }
            let script = scriptStart < recordEnd
                ? extractScript(from: block, startingAt: scriptStart, end: recordEnd, isHC2: isHC2)
                : ""

            let isVisible = (flagsLow & 0x80) == 0
            let isEnabled = (flagsLow & 0x01) == 0
            let showName = kind == .button ? ((flagsExt & 0x80) != 0) : false
            let hilite = kind == .button ? ((flagsExt & 0x40) != 0) : false
            let showLines = kind == .field ? ((flagsExt & 0x40) != 0) : false
            let sharedText = kind == .field ? ((flagsLow & 0x08) != 0 || (flagsExt & 0x08) != 0) : false

            parts.append(HyperCardPart(
                id: partID,
                kind: kind,
                isBackgroundPart: isBackground,
                name: name,
                rect: rect,
                style: HyperCardPartStyle(rawStyle: styleByte),
                isVisible: isVisible,
                isEnabled: isEnabled,
                showName: showName,
                hilite: hilite,
                sharedText: sharedText,
                showLines: showLines,
                iconID: iconID,
                textAlign: HyperCardTextAlign(rawAlign: rawAlign),
                textFontID: fontID,
                textSize: rawFontSize == 0 ? 12 : rawFontSize,
                textStyle: textStyle,
                script: script
            ))

            pos += partSize
        }

        return parts
    }

    /// Parses a sequence of `PartContent` text entries inside a `BKGD` or `CARD` block.
    ///
    /// Record layout in HC 1.x: `rawPartID` (`Int16`), then MacRoman text up to a zero byte. The next record
    /// follows at once, also at an odd offset.
    ///
    /// Record layout in HC 2.x:
    /// - `+0..+1` (`Int16`): `rawPartID` (positive = background part, negative = card part)
    /// - `+2..+3` (`UInt16`): `contentLength`
    /// - `+4..+(4 + contentLength - 1)`:
    ///   - If high bit of first byte is `1`, a 2-byte length `(firstWord & 0x7FFF)`
    ///     gives the formatting run section byte length preceding the MacRoman text; otherwise
    ///     a leading `0x00` plain-text marker precedes the MacRoman text.
    /// - Padded to 2-byte alignment when `contentLength` is odd.
    private static func parsePartContents(
        in block: Data,
        start: Int,
        end: Int,
        expectedCount: Int,
        isHC2: Bool
    ) -> [(partID: Int16, text: String)] {
        var entries: [(Int16, String)] = []
        entries.reserveCapacity(min(expectedCount, 256))
        var pos = start

        for _ in 0..<expectedCount {
            if !isHC2 {
                guard pos + 2 < end else { break }
                var textEnd = pos + 2
                while textEnd < end, block.byte(at: textEnd) != 0 { textEnd += 1 }
                let text = block.safeSubdata(offset: pos + 2, length: textEnd - pos - 2) ?? Data()
                entries.append((Int16(bitPattern: block.readUInt16(at: pos)), decodeMacRomanLines(text)))
                pos = textEnd + 1
                continue
            }
            guard pos + 4 <= end else { break }
            let rawID = Int16(bitPattern: block.readUInt16(at: pos))
            let len = Int(block.readUInt16(at: pos + 2))
            pos += 4
            guard pos + len <= end else { break }

            var textStart = pos
            let textEnd = pos + len
            if len > 0 {
                let marker = block.byte(at: pos) ?? 0
                if (marker & 0x80) != 0 && len >= 2 {
                    // HyperCard 2.x styled text header: low 15 bits = total byte size of style header.
                    let styleHeaderLen = Int(block.readUInt16(at: pos) & 0x7FFF)
                    if styleHeaderLen <= len {
                        textStart = pos + styleHeaderLen
                    }
                } else if marker == 0x00 {
                    // HyperCard 2.x plain text marker byte (0x00) followed immediately by MacRoman text.
                    textStart = pos + 1
                }
            }

            let textSlice = block.safeSubdata(offset: textStart, length: max(0, textEnd - textStart)) ?? Data()
            let decoded = decodeMacRomanLines(textSlice)
            entries.append((rawID, decoded))

            pos += len
            // Even-byte alignment padding between PartContent records.
            if (len & 1) != 0 && pos < end {
                pos += 1
            }
        }

        return entries
    }

    /// Parses a `'BMAP'` block header and decompresses its WOBA mask and image bitmaps.
    ///
    /// Returns `nil` without decompressing when the planes do not fit in `allowance`, the number of
    /// decompressed bytes the stack may still use (see ``maxTotalBitmapBytes``).
    static func parseBitmapBlock(
        _ block: Data,
        id: Int32,
        allowance: inout Int
    ) -> HyperCardBitmap? {
        guard block.count >= 64 else { return nil }
        let cardRect = readRect(in: block, at: 24)
        let maskRect = readRect(in: block, at: 32)
        let imageRect = readRect(in: block, at: 40)
        let maskSize = block.readLength(at: 56)
        let imageSize = block.readLength(at: 60)

        let maskStart = 64
        guard maskSize <= block.count - maskStart else { return nil }
        let imageStart = maskStart + maskSize
        guard imageSize <= block.count - imageStart else { return nil }

        let planeBytes = (maskSize > 0 ? wobaOutputSize(for: maskRect) : 0)
            + (imageSize > 0 ? wobaOutputSize(for: imageRect) : 0)
        guard planeBytes <= allowance else { return nil }
        allowance -= planeBytes

        let maskIsSolid = !maskRect.isEmpty && maskSize == 0
        var maskBits: [UInt8] = []
        var maskAlignedLeft = maskRect.left & ~31
        var maskRowBytes = 0
        if !maskRect.isEmpty && maskSize > 0,
           let maskData = block.safeSubdata(offset: maskStart, length: maskSize) {
            let decoded = decompressWOBA(maskData, rect: maskRect)
            maskBits = decoded.bits
            maskAlignedLeft = decoded.alignedLeft
            maskRowBytes = decoded.rowBytes
        }

        var imageBits: [UInt8] = []
        var imageAlignedLeft = imageRect.left & ~31
        var imageRowBytes = 0
        if !imageRect.isEmpty && imageSize > 0,
           let imageData = block.safeSubdata(offset: imageStart, length: imageSize) {
            let decoded = decompressWOBA(imageData, rect: imageRect)
            imageBits = decoded.bits
            imageAlignedLeft = decoded.alignedLeft
            imageRowBytes = decoded.rowBytes
        }

        return HyperCardBitmap(
            id: id,
            cardRect: cardRect,
            maskRect: maskRect,
            imageRect: imageRect,
            maskBits: maskBits,
            maskAlignedLeft: maskAlignedLeft,
            maskRowBytes: maskRowBytes,
            maskIsSolidRect: maskIsSolid,
            imageBits: imageBits,
            imageAlignedLeft: imageAlignedLeft,
            imageRowBytes: imageRowBytes
        )
    }

    /// Returns the bytes ``decompressWOBA(_:rect:)`` produces for `rect`: rows widened to 32-pixel
    /// boundaries, or `0` when `rect` is empty or larger than that decoder accepts.
    private static func wobaOutputSize(for rect: HyperCardRect) -> Int {
        guard !rect.isEmpty else { return 0 }
        let rowBytes = (((rect.right + 31) & ~31) - (rect.left & ~31)) / 8
        return rowBytes <= 1024 && rect.height <= 4096 ? rowBytes * rect.height : 0
    }

    // MARK: - WOBA ("Wrath of Bill Atkinson") 1-Bit Bitmap Codec

    /// Decompresses a HyperCard WOBA ("Wrath of Bill Atkinson") compressed 1-bit bitmap stream
    /// for the given QuickDraw bounding rectangle.
    ///
    /// Reference: Rebecca Bettencourt (OpenXION) & Pierre Lorenzi (HyperCardPreview) WOBA spec:
    /// - Horizontal bounds are aligned to 32-pixel boundaries (`alignedLeft = left & ~31`,
    ///   `alignedRight = (right + 31) & ~31`, `rowBytes = (alignedRight - alignedLeft) / 8`).
    /// - Opcodes:
    ///   - `0x00...0x7F`: `zeroLen = op & 0x0F`, `dataLen = op >> 4` — emit `zeroLen` zero bytes
    ///     followed by `dataLen` literal data bytes.
    ///   - `0x80`: Uncompressed row (`rowBytes` literal bytes).
    ///   - `0x81`: All-white row (`0x00`).
    ///   - `0x82`: All-black row (`0xFF`).
    ///   - `0x83`: Read 1 byte `v`, store `pattern[y & 7] = v`, fill row with `v`.
    ///   - `0x84`: Fill row with `pattern[y & 7]`.
    ///   - `0x85`: Copy row `y - 1`.
    ///   - `0x86`: Copy row `y - 2`.
    ///   - `0x87`: Copy row `y - 3`.
    ///   - `0x88...0x8F`: Update `(dh, dv)` XOR delta transformation parameters:
    ///     `0x88=(16,0), 0x89=(0,0), 0x8A=(0,1), 0x8B=(0,2), 0x8C=(1,0), 0x8D=(1,1), 0x8E=(2,2), 0x8F=(8,0)`.
    ///   - `0xA0...0xBF`: Set `repeatCount = op & 0x1F` for the next instruction.
    ///   - `0xC0...0xDF`: Emit `(op & 0x1F) * 8` literal data bytes.
    ///   - `0xE0...0xFF`: Emit `(op & 0x1F) * 16` zero bytes.
    /// - Post-row XOR filter (applied to packed rows, skipped for `0x80...0x87` whole-row opcodes):
    ///   1. If `dh != 0`: cumulative right-shift XOR by `dh` bits across the row (`bit[i] ^= bit[i - dh]`).
    ///   2. If `dv != 0` and `y >= dv`: XOR row with row `y - dv`.
    public static func decompressWOBA(
        _ data: Data,
        rect: HyperCardRect
    ) -> (bits: [UInt8], alignedLeft: Int, rowBytes: Int, height: Int) {
        let alignedLeft = rect.left & ~31
        let alignedRight = (rect.right + 31) & ~31
        let rowBytes = max(0, (alignedRight - alignedLeft) / 8)
        let height = rect.height
        guard rowBytes > 0, height > 0, rowBytes <= 1024, height <= 4096 else {
            return ([], alignedLeft, 0, 0)
        }

        let bytes = [UInt8](data)
        var pos = 0
        var out = [UInt8](repeating: 0, count: height * rowBytes)
        var pattern: [UInt8] = [0xAA, 0x55, 0xAA, 0x55, 0xAA, 0x55, 0xAA, 0x55]
        var dh = 0
        var dv = 0
        var repeatCount = 1
        var y = 0

        // Helper to apply horizontal (dh) and vertical (dv) WOBA delta XOR filters to row `rowIndex`.
        func applyDeltaFilter(rowIndex: Int) {
            let rowBase = rowIndex * rowBytes
            if dh > 0 {
                let totalBits = rowBytes * 8
                if dh == 8 {
                    for b in 1..<rowBytes {
                        out[rowBase + b] ^= out[rowBase + b - 1]
                    }
                } else if dh == 16 {
                    for b in 2..<rowBytes {
                        out[rowBase + b] ^= out[rowBase + b - 2]
                    }
                } else {
                    for bit in dh..<totalBits {
                        let prevBit = bit - dh
                        let prevVal = (out[rowBase + (prevBit >> 3)] >> (7 - (prevBit & 7))) & 1
                        if prevVal != 0 {
                            out[rowBase + (bit >> 3)] ^= (0x80 >> (bit & 7))
                        }
                    }
                }
            }
            if dv > 0 && rowIndex >= dv {
                let prevBase = (rowIndex - dv) * rowBytes
                for b in 0..<rowBytes {
                    out[rowBase + b] ^= out[prevBase + b]
                }
            }
        }

        while y < height && pos < bytes.count {
            var x = 0
            var rowCompletedByWholeRowOpcode = false

            while x < rowBytes && pos < bytes.count {
                let op = bytes[pos]
                pos += 1

                if op < 0x80 {
                    // 0 ddd zzzz: z = (op & 0x0F) zero bytes followed by d = (op >> 4) literal bytes.
                    let zeroLen = Int(op & 0x0F)
                    let dataLen = Int(op >> 4)
                    let reps = max(1, repeatCount)
                    repeatCount = 1
                    let dataStart = pos
                    let availData = min(dataLen, bytes.count - pos)
                    pos += availData
                    for _ in 0..<reps {
                        let zWrite = min(zeroLen, rowBytes - x)
                        x += zWrite // output buffer is already zero-initialized
                        let dWrite = min(availData, rowBytes - x)
                        let rowBase = y * rowBytes
                        for i in 0..<dWrite {
                            out[rowBase + x + i] = bytes[dataStart + i]
                        }
                        x += dWrite
                        if x >= rowBytes { break }
                    }
                } else if op >= 0xC0 && op < 0xE0 {
                    // 110ddddd: literal run of (op & 0x1F) * 8 bytes.
                    let dataLen = Int(op & 0x1F) * 8
                    let reps = max(1, repeatCount)
                    repeatCount = 1
                    let dataStart = pos
                    let availData = min(dataLen, bytes.count - pos)
                    pos += availData
                    for _ in 0..<reps {
                        let dWrite = min(availData, rowBytes - x)
                        let rowBase = y * rowBytes
                        for i in 0..<dWrite {
                            out[rowBase + x + i] = bytes[dataStart + i]
                        }
                        x += dWrite
                        if x >= rowBytes { break }
                    }
                } else if op >= 0xE0 {
                    // 111zzzzz: zero run of (op & 0x1F) * 16 bytes.
                    let zeroLen = Int(op & 0x1F) * 16
                    let reps = max(1, repeatCount)
                    repeatCount = 1
                    x = min(rowBytes, x + zeroLen * reps)
                } else if op >= 0xA0 && op < 0xC0 {
                    // 101nnnnn: repeat the next instruction `op & 0x1F` times.
                    repeatCount = Int(op & 0x1F)
                } else if op >= 0x88 && op <= 0x8F {
                    // Update (dh, dv) XOR delta parameters for subsequent packed rows.
                    switch op {
                    case 0x88: dh = 16; dv = 0
                    case 0x89: dh = 0;  dv = 0
                    case 0x8A: dh = 0;  dv = 1
                    case 0x8B: dh = 0;  dv = 2
                    case 0x8C: dh = 1;  dv = 0
                    case 0x8D: dh = 1;  dv = 1
                    case 0x8E: dh = 2;  dv = 2
                    case 0x8F: dh = 8;  dv = 0
                    default: break
                    }
                } else if op >= 0x80 && op <= 0x87 {
                    // Whole-row opcodes (repeat applies across multiple rows).
                    let reps = max(1, repeatCount)
                    repeatCount = 1
                    rowCompletedByWholeRowOpcode = true

                    switch op {
                    case 0x80: // Uncompressed row(s)
                        for r in 0..<reps {
                            guard y < height else { break }
                            let rowBase = y * rowBytes
                            let avail = min(rowBytes, bytes.count - pos)
                            for i in 0..<avail {
                                out[rowBase + i] = bytes[pos + i]
                            }
                            pos += avail
                            if r + 1 < reps { y += 1 }
                        }
                    case 0x81: // White row(s) (0x00)
                        y = min(height - 1, y + reps - 1)
                    case 0x82: // Black row(s) (0xFF)
                        for r in 0..<reps {
                            guard y < height else { break }
                            let rowBase = y * rowBytes
                            for i in 0..<rowBytes { out[rowBase + i] = 0xFF }
                            if r + 1 < reps { y += 1 }
                        }
                    case 0x83: // Single repeated byte row(s), updates rolling 8-byte pattern buffer
                        let fillVal = pos < bytes.count ? bytes[pos] : 0
                        if pos < bytes.count { pos += 1 }
                        for r in 0..<reps {
                            guard y < height else { break }
                            pattern[y & 7] = fillVal
                            let rowBase = y * rowBytes
                            for i in 0..<rowBytes { out[rowBase + i] = fillVal }
                            if r + 1 < reps { y += 1 }
                        }
                    case 0x84: // Pattern buffer row(s) indexed by y % 8
                        for r in 0..<reps {
                            guard y < height else { break }
                            let fillVal = pattern[y & 7]
                            let rowBase = y * rowBytes
                            for i in 0..<rowBytes { out[rowBase + i] = fillVal }
                            if r + 1 < reps { y += 1 }
                        }
                    case 0x85, 0x86, 0x87: // Copy row y - delta (delta = 1, 2, or 3)
                        let back = Int(op - 0x84)
                        for r in 0..<reps {
                            guard y < height else { break }
                            if y >= back {
                                let srcBase = (y - back) * rowBytes
                                let dstBase = y * rowBytes
                                for i in 0..<rowBytes {
                                    out[dstBase + i] = out[srcBase + i]
                                }
                            }
                            if r + 1 < reps { y += 1 }
                        }
                    default:
                        break
                    }
                    x = rowBytes
                } else {
                    // Undefined opcode in 0x90...0x9F: ignore safely.
                    continue
                }
            }

            if !rowCompletedByWholeRowOpcode {
                applyDeltaFilter(rowIndex: y)
            }
            y += 1
        }

        return (out, alignedLeft, rowBytes, height)
    }

    /// Encodes a 1-bit bitmap (`height * rowBytes` bytes, aligned to 32-pixel boundaries)
    /// into a compact WOBA stream using whole-row opcodes (`0x81` white, `0x82` black, `0x83` fill,
    /// `0x85` copy previous, `0x80` uncompressed) and `0x00..0x7F` zero+literal runs.
    public static func encodeWOBA(bits: [UInt8], rowBytes: Int, height: Int) -> Data {
        guard rowBytes > 0, height > 0 else { return Data() }
        var out = Data()
        var y = 0
        while y < height {
            let rowBase = y * rowBytes
            let rowSlice: [UInt8] = (0..<rowBytes).map { i in
                let idx = rowBase + i
                return idx < bits.count ? bits[idx] : 0
            }

            // Check if identical to previous row (0x85)
            if y > 0 {
                let prevBase = (y - 1) * rowBytes
                var sameAsPrev = true
                for i in 0..<rowBytes {
                    let prevByte = (prevBase + i) < bits.count ? bits[prevBase + i] : 0
                    if prevByte != rowSlice[i] { sameAsPrev = false; break }
                }
                if sameAsPrev {
                    out.append(0x85)
                    y += 1
                    continue
                }
            }

            // Check uniform white (0x81), black (0x82), or constant byte (0x83)
            let first = rowSlice[0]
            if rowSlice.allSatisfy({ $0 == first }) {
                if first == 0x00 {
                    // Batch consecutive white rows using 0xA0..0xBF repeat opcode!
                    var run = 1
                    while run < 31 && y + run < height {
                        let nb = (y + run) * rowBytes
                        let allZero = (0..<rowBytes).allSatisfy { (nb + $0 < bits.count ? bits[nb + $0] : 0) == 0 }
                        if !allZero { break }
                        run += 1
                    }
                    if run > 1 {
                        out.append(UInt8(0xA0 | run))
                    }
                    out.append(0x81)
                    y += run
                    continue
                } else if first == 0xFF {
                    out.append(0x82)
                    y += 1
                    continue
                } else {
                    out.append(0x83)
                    out.append(first)
                    y += 1
                    continue
                }
            }

            // Otherwise encode row with 0x00..0x7F zero+literal runs (fallback to 0x80 if larger)
            var packedRow: [UInt8] = []
            var x = 0
            while x < rowBytes {
                var zeros = 0
                while x + zeros < rowBytes && zeros < 15 && rowSlice[x + zeros] == 0 {
                    zeros += 1
                }
                x += zeros
                var litLen = 0
                while x + litLen < rowBytes && litLen < 7 && rowSlice[x + litLen] != 0 {
                    litLen += 1
                }
                if zeros == 0 && litLen == 0 {
                    // Safety guard (cannot happen since x < rowBytes)
                    break
                }
                packedRow.append(UInt8((litLen << 4) | zeros))
                for i in 0..<litLen {
                    packedRow.append(rowSlice[x + i])
                }
                x += litLen
            }

            if packedRow.count < rowBytes + 1 {
                out.append(contentsOf: packedRow)
            } else {
                out.append(0x80)
                out.append(contentsOf: rowSlice)
            }
            y += 1
        }
        return out
    }

    // MARK: - Binary Helpers & MacRoman / Script Extraction

    private static func readRect(in data: Data, at offset: Int) -> HyperCardRect {
        let top = Int(Int16(bitPattern: data.readUInt16(at: offset)))
        let left = Int(Int16(bitPattern: data.readUInt16(at: offset + 2)))
        let bottom = Int(Int16(bitPattern: data.readUInt16(at: offset + 4)))
        let right = Int(Int16(bitPattern: data.readUInt16(at: offset + 6)))
        return HyperCardRect(top: top, left: left, bottom: bottom, right: right)
    }

    private static func readCString(in data: Data, start: Int, end: Int) -> (string: String, nextOffset: Int) {
        guard start < end else { return ("", end) }
        var cursor = start
        while cursor < end && (data.byte(at: cursor) ?? 0) != 0 {
            cursor += 1
        }
        let slice = data.safeSubdata(offset: start, length: cursor - start) ?? Data()
        let decoded = MacRomanCodec.decode(slice) ?? ""
        let next = cursor < end ? (cursor + 1) : end
        return (decoded, next)
    }

    private static func parseNameAndScript(
        in block: Data,
        startingAt offset: Int,
        isHC2: Bool
    ) -> (name: String, script: String) {
        guard offset < block.count else { return ("", "") }
        let (name, afterName) = readCString(in: block, start: offset, end: block.count)
        let script = extractScript(from: block, startingAt: afterName, end: block.count, isHC2: isHC2)
        return (name, script)
    }

    /// Extracts a null-terminated MacRoman HyperTalk script, gracefully skipping HyperCard 2.x
    /// OSA compiled-script header bytes if present.
    private static func extractScript(
        from data: Data,
        startingAt start: Int,
        end: Int? = nil,
        isHC2: Bool
    ) -> String {
        let limit = min(end ?? data.count, data.count)
        guard start < limit else { return "" }

        // If the script starts directly with a null byte in HC 2.x, check for an optional
        // OSA/AppleScript header or simply return empty if all zeros.
        if (data.byte(at: start) ?? 0) == 0 {
            if isHC2 && start + 12 <= limit {
                // Check if non-zero compiled OSA payload follows; return descriptive notice if so.
                let osaLen = Int(data.readUInt16(at: start + 2))
                if osaLen > 0 && start + 4 + osaLen <= limit {
                    return "-- (Compiled OSA / AppleScript script, \(osaLen) bytes)"
                }
            }
            return ""
        }

        var cursor = start
        while cursor < limit && (data.byte(at: cursor) ?? 0) != 0 {
            cursor += 1
        }
        guard cursor > start,
              let slice = data.safeSubdata(offset: start, length: cursor - start) else {
            return ""
        }
        return decodeMacRomanLines(slice)
    }

    private static func decodeMacRomanLines(_ data: Data) -> String {
        let raw = MacRomanCodec.decode(data) ?? ""
        return normalizeLineEndingsToLF(raw)
    }

    /// Converts Classic Mac CR (`\r`) and CRLF (`\r\n`) line endings to LF (`\n`) using pure
    /// Swift standard library APIs (no `NSString.replacingOccurrences`, WASI `FoundationEssentials`-safe).
    private static func normalizeLineEndingsToLF(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(text.unicodeScalars.count)
        var prevWasCR = false
        for scalar in text.unicodeScalars {
            if scalar == "\r" {
                scalars.append("\n")
                prevWasCR = true
            } else if scalar == "\n" {
                if !prevWasCR {
                    scalars.append("\n")
                }
                prevWasCR = false
            } else {
                scalars.append(scalar)
                prevWasCR = false
            }
        }
        return String(scalars)
    }

    /// Converts LF (`\n`) line endings to Classic Mac CR (`\r`) using pure Swift standard
    /// library APIs (WASI `FoundationEssentials`-safe).
    private static func normalizeLineEndingsToCR(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            scalars.append(scalar == "\n" ? "\r" : scalar)
        }
        return String(scalars)
    }

    /// Formats a 4-byte Macintosh BCD version word (e.g. `0x02418000` -> `"2.4.1"`).
    private static func formatBCDVersion(_ raw: UInt32) -> String {
        guard raw != 0 else { return "Unknown" }
        let majorByte = (raw >> 24) & 0xFF
        let minorByte = (raw >> 16) & 0xFF
        let stageByte = (raw >> 8) & 0xFF
        let major = Int(((majorByte >> 4) & 0x0F) * 10 + (majorByte & 0x0F))
        let minor = Int((minorByte >> 4) & 0x0F)
        let bugfix = Int(minorByte & 0x0F)
        let base = bugfix > 0 ? "\(major).\(minor).\(bugfix)" : "\(major).\(minor)"
        switch stageByte {
        case 0x20: return "\(base)d"
        case 0x40: return "\(base)a"
        case 0x60: return "\(base)b"
        default: return base
        }
    }

    /// Unwraps a 128-byte MacBinary header if it wraps a `'STAK'` file.
    private static func unwrapMacBinaryIfPresent(_ data: Data) -> (payload: Data, wasMacBinary: Bool) {
        guard data.count >= macBinaryHeaderLength + 64,
              data.byte(at: 0) == 0,
              let nameLen = data.byte(at: 1), nameLen >= 1, nameLen <= 63,
              data.byte(at: 74) == 0,
              data.byte(at: 82) == 0 else {
            return (data, false)
        }
        let dataForkLen = data.readLength(at: 83)
        guard dataForkLen >= 64, dataForkLen <= data.count - macBinaryHeaderLength else {
            return (data, false)
        }
        // Confirm inner data fork begins with a valid 'STAK' block tag at offset 128 + 4.
        let innerIsSTAK = data.byte(at: macBinaryHeaderLength + 4) == 0x53
            && data.byte(at: macBinaryHeaderLength + 5) == 0x54
            && data.byte(at: macBinaryHeaderLength + 6) == 0x41
            && data.byte(at: macBinaryHeaderLength + 7) == 0x4B
        guard innerIsSTAK,
              let inner = data.safeSubdata(offset: macBinaryHeaderLength, length: dataForkLen) else {
            return (data, false)
        }
        return (inner, true)
    }

    // MARK: - Spec-Compliant Stack Builder (Tests & Fixtures)

    /// Input specification for building a synthetic binary HyperCard stack block stream.
    public struct BuilderCardSpec: Sendable {
        public let id: Int32
        public let backgroundID: Int32
        public let name: String
        public let bitmapID: Int32
        public let parts: [HyperCardPart]
        public let backgroundContents: [Int16: String]
        public let cardContents: [Int16: String]
        public let script: String

        public init(
            id: Int32,
            backgroundID: Int32,
            name: String = "",
            bitmapID: Int32 = 0,
            parts: [HyperCardPart] = [],
            backgroundContents: [Int16: String] = [:],
            cardContents: [Int16: String] = [:],
            script: String = ""
        ) {
            self.id = id
            self.backgroundID = backgroundID
            self.name = name
            self.bitmapID = bitmapID
            self.parts = parts
            self.backgroundContents = backgroundContents
            self.cardContents = cardContents
            self.script = script
        }
    }

    /// Input specification for building a synthetic HyperCard background block.
    public struct BuilderBackgroundSpec: Sendable {
        public let id: Int32
        public let name: String
        public let bitmapID: Int32
        public let parts: [HyperCardPart]
        public let sharedContents: [Int16: String]
        public let script: String

        public init(
            id: Int32,
            name: String = "",
            bitmapID: Int32 = 0,
            parts: [HyperCardPart] = [],
            sharedContents: [Int16: String] = [:],
            script: String = ""
        ) {
            self.id = id
            self.name = name
            self.bitmapID = bitmapID
            self.parts = parts
            self.sharedContents = sharedContents
            self.script = script
        }
    }

    /// Input specification for building a synthetic WOBA-compressed `'BMAP'` block.
    public struct BuilderBitmapSpec: Sendable {
        public let id: Int32
        public let cardRect: HyperCardRect
        public let maskRect: HyperCardRect
        public let maskBits: [UInt8]?
        public let imageRect: HyperCardRect
        public let imageBits: [UInt8]

        public init(
            id: Int32,
            cardRect: HyperCardRect,
            maskRect: HyperCardRect = HyperCardRect(top: 0, left: 0, bottom: 0, right: 0),
            maskBits: [UInt8]? = nil,
            imageRect: HyperCardRect,
            imageBits: [UInt8]
        ) {
            self.id = id
            self.cardRect = cardRect
            self.maskRect = maskRect
            self.maskBits = maskBits
            self.imageRect = imageRect
            self.imageBits = imageBits
        }
    }

    /// Builds a binary-accurate HyperCard 1.x or 2.x (`'STAK'`) stack file containing real
    /// `STAK`, `MAST`, `LIST`, `PAGE`, `BKGD`, `CARD`, `BMAP` (WOBA-compressed), and `TAIL`
    /// blocks for unit testing and QA screenshot fixtures.
    public static func buildStack(
        formatVersion: UInt32 = 10,
        createdByBCD: UInt32 = 0x0241_8000,
        cardWidth: Int = defaultCardWidth,
        cardHeight: Int = defaultCardHeight,
        userLevel: UInt16 = 5,
        flags: UInt16 = 0,
        stackScript: String = "",
        backgrounds: [BuilderBackgroundSpec],
        cards: [BuilderCardSpec],
        bitmaps: [BuilderBitmapSpec] = []
    ) -> Data {
        let isHC2 = formatVersion >= 9

        func makeBlock(tag: String, id: Int32, body: Data) -> Data {
            var b = Data()
            let totalSize = UInt32(16 + body.count)
            b.appendUInt32BE(totalSize)
            b.append(contentsOf: Array(tag.utf8.prefix(4)))
            b.appendUInt32BE(UInt32(bitPattern: id))
            b.appendUInt32BE(0)
            b.append(body)
            guard !isHC2 else { return b }
            // Undoes `inVersion2Layout`.
            switch tag {
            case "BKGD", "CARD", "BMAP":
                b.removeSubrange(12..<16)
                b.replaceSubrange(0..<4, with: [UInt8]((totalSize - 4).bigEndianBytes))
            case "LIST":
                b.removeSubrange(12..<16)
                b.insert(contentsOf: [0, 0, 0, 0], at: 44)
            default:
                break
            }
            return b
        }

        func appendRect(_ d: inout Data, _ r: HyperCardRect) {
            d.appendUInt16BE(UInt16(bitPattern: Int16(r.top)))
            d.appendUInt16BE(UInt16(bitPattern: Int16(r.left)))
            d.appendUInt16BE(UInt16(bitPattern: Int16(r.bottom)))
            d.appendUInt16BE(UInt16(bitPattern: Int16(r.right)))
        }

        func encodeParts(_ parts: [HyperCardPart]) -> Data {
            var out = Data()
            for part in parts {
                var rec = Data()
                rec.appendUInt16BE(0) // placeholder for partSize
                rec.appendUInt16BE(UInt16(bitPattern: part.id))
                rec.append(part.kind == .field ? 2 : 1)
                var flagsLow: UInt8 = 0
                if !part.isVisible { flagsLow |= 0x80 }
                if part.sharedText { flagsLow |= 0x08 }
                if !part.isEnabled { flagsLow |= 0x01 }
                rec.append(flagsLow)
                appendRect(&rec, part.rect)
                var flagsExt: UInt8 = 0
                if part.kind == .button {
                    if part.showName { flagsExt |= 0x80 }
                    if part.hilite { flagsExt |= 0x40 }
                } else {
                    if part.showLines { flagsExt |= 0x40 }
                    if part.sharedText { flagsExt |= 0x08 }
                }
                rec.append(flagsExt)
                rec.append(part.style.rawValue)
                rec.appendUInt16BE(0) // titleWidth
                rec.appendUInt16BE(UInt16(bitPattern: part.iconID))
                let rawAlign: Int16 = switch part.textAlign {
                case .left: 0
                case .center: 1
                case .right: -1
                }
                rec.appendUInt16BE(UInt16(bitPattern: rawAlign))
                rec.appendUInt16BE(UInt16(bitPattern: part.textFontID))
                rec.appendUInt16BE(part.textSize)
                rec.append(part.textStyle)
                rec.append(0)
                rec.appendUInt16BE(part.textSize + 4)
                rec.append(MacRomanCodec.encodeWithReplacement(part.name))
                rec.append(0) // null terminator for name
                rec.append(0) // filler byte before script
                if !part.script.isEmpty {
                    let macScript = normalizeLineEndingsToCR(part.script)
                    rec.append(MacRomanCodec.encodeWithReplacement(macScript))
                    rec.append(0)
                }
                if (rec.count & 1) != 0 { rec.append(0) }
                let size = UInt16(rec.count)
                rec[0] = UInt8(size >> 8)
                rec[1] = UInt8(size & 0xFF)
                out.append(rec)
            }
            return out
        }

        func encodeContents(_ pairs: [(Int16, String)]) -> Data {
            var out = Data()
            for (rawID, text) in pairs {
                let macText = MacRomanCodec.encodeWithReplacement(normalizeLineEndingsToCR(text))
                guard isHC2 else {
                    out.appendUInt16BE(UInt16(bitPattern: rawID))
                    out.append(macText)
                    out.append(0)
                    continue
                }
                var payload = Data([0x00]) // plain text marker
                payload.append(macText)
                out.appendUInt16BE(UInt16(bitPattern: rawID))
                out.appendUInt16BE(UInt16(payload.count))
                out.append(payload)
                if (payload.count & 1) != 0 {
                    out.append(0)
                }
            }
            return out
        }

        // 1. Build BMAP blocks
        var builtBlocks: [Data] = []
        for bm in bitmaps {
            var body = Data()
            body.appendUInt32BE(0)
            body.appendUInt32BE(0x0001_0000)
            appendRect(&body, bm.cardRect)
            appendRect(&body, bm.maskRect)
            appendRect(&body, bm.imageRect)
            body.appendUInt32BE(0)
            body.appendUInt32BE(0)

            let maskEncoded: Data
            if !bm.maskRect.isEmpty, let mBits = bm.maskBits {
                let mAlignedW = ((bm.maskRect.right + 31) & ~31) - (bm.maskRect.left & ~31)
                maskEncoded = encodeWOBA(bits: mBits, rowBytes: mAlignedW / 8, height: bm.maskRect.height)
            } else {
                maskEncoded = Data()
            }
            let iAlignedW = ((bm.imageRect.right + 31) & ~31) - (bm.imageRect.left & ~31)
            let imageEncoded = (!bm.imageRect.isEmpty && iAlignedW > 0)
                ? encodeWOBA(bits: bm.imageBits, rowBytes: iAlignedW / 8, height: bm.imageRect.height)
                : Data()

            body.appendUInt32BE(UInt32(maskEncoded.count))
            body.appendUInt32BE(UInt32(imageEncoded.count))
            body.append(maskEncoded)
            body.append(imageEncoded)
            builtBlocks.append(makeBlock(tag: "BMAP", id: bm.id, body: body))
        }

        // 2. Build BKGD blocks
        for (idx, bg) in backgrounds.enumerated() {
            let partsData = encodeParts(bg.parts)
            let contentPairs = bg.sharedContents.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
            let contentsData = encodeContents(contentPairs)
            let cardCount = UInt32(cards.filter { $0.backgroundID == bg.id }.count)
            let nextID = backgrounds[(idx + 1) % max(1, backgrounds.count)].id
            let prevID = backgrounds[(idx + backgrounds.count - 1) % max(1, backgrounds.count)].id

            var body = Data()
            body.appendUInt32BE(UInt32(bitPattern: bg.bitmapID)) // +16
            body.appendUInt16BE(0)                               // +20 flags
            body.appendUInt16BE(0)                               // +22 filler
            body.appendUInt32BE(cardCount)                       // +24
            body.appendUInt32BE(UInt32(bitPattern: nextID))      // +28
            body.appendUInt32BE(UInt32(bitPattern: prevID))      // +32
            body.appendUInt16BE(UInt16(bg.parts.count))          // +36
            body.appendUInt16BE(UInt16(bg.parts.count + 1))      // +38
            body.appendUInt32BE(UInt32(partsData.count))         // +40
            body.appendUInt16BE(UInt16(contentPairs.count))      // +44
            body.appendUInt32BE(UInt32(contentsData.count))      // +46
            body.append(partsData)                               // +50
            body.append(contentsData)
            body.append(MacRomanCodec.encodeWithReplacement(bg.name))
            body.append(0)
            if !bg.script.isEmpty {
                body.append(MacRomanCodec.encodeWithReplacement(normalizeLineEndingsToCR(bg.script)))
                body.append(0)
            }
            builtBlocks.append(makeBlock(tag: "BKGD", id: bg.id, body: body))
        }

        // 3. Build CARD blocks
        let pageID: Int32 = 100
        let listID: Int32 = 101
        for card in cards {
            let partsData = encodeParts(card.parts)
            var contentPairs: [(Int16, String)] = []
            for (pid, txt) in card.backgroundContents.sorted(by: { $0.key < $1.key }) {
                contentPairs.append((pid, txt))
            }
            for (pid, txt) in card.cardContents.sorted(by: { $0.key < $1.key }) {
                contentPairs.append((-pid, txt))
            }
            let contentsData = encodeContents(contentPairs)

            var body = Data()
            body.appendUInt32BE(UInt32(bitPattern: card.bitmapID))     // +16
            body.appendUInt16BE(0)                                     // +20 flags
            body.appendUInt16BE(0)                                     // +22 filler
            body.append(Data(count: 8))                                // +24..+31 filler
            body.appendUInt32BE(UInt32(bitPattern: pageID))            // +32
            body.appendUInt32BE(UInt32(bitPattern: card.backgroundID)) // +36
            body.appendUInt16BE(UInt16(card.parts.count))              // +40
            body.appendUInt16BE(UInt16(card.parts.count + 1))          // +42
            body.appendUInt32BE(UInt32(partsData.count))               // +44
            body.appendUInt16BE(UInt16(contentPairs.count))            // +48
            body.appendUInt32BE(UInt32(contentsData.count))            // +50
            body.append(partsData)                                     // +54
            body.append(contentsData)
            body.append(MacRomanCodec.encodeWithReplacement(card.name))
            body.append(0)
            if !card.script.isEmpty {
                body.append(MacRomanCodec.encodeWithReplacement(normalizeLineEndingsToCR(card.script)))
                body.append(0)
            }
            builtBlocks.append(makeBlock(tag: "CARD", id: card.id, body: body))
        }

        // 4. Build PAGE and LIST blocks establishing card order
        var pageBody = Data()
        pageBody.appendUInt32BE(UInt32(bitPattern: listID))
        pageBody.appendUInt32BE(0)
        for card in cards {
            pageBody.appendUInt32BE(UInt32(bitPattern: card.id))
            pageBody.append(Data(count: 12))           // flags and search index
        }
        let pageBlock = makeBlock(tag: "PAGE", id: pageID, body: pageBody)

        var listBody = Data()
        listBody.appendUInt32BE(1)                     // +16 pageCount
        listBody.appendUInt32BE(UInt32(pageBlock.count)) // +20 pageSize
        listBody.appendUInt32BE(UInt32(cards.count))   // +24 cardCount
        listBody.appendUInt16BE(16)                    // +28 cardEntrySize
        listBody.appendUInt16BE(2)                     // +30 integers in a card's search index
        listBody.append(Data(count: 16))               // +32..+47 reserved
        listBody.appendUInt32BE(UInt32(bitPattern: pageID))
        listBody.appendUInt16BE(UInt16(cards.count))
        let listBlock = makeBlock(tag: "LIST", id: listID, body: listBody)

        // 5. Minimal MAST and TAIL blocks
        let mastBlock = makeBlock(tag: "MAST", id: 0, body: Data(count: 16))
        let tailBlock = makeBlock(tag: "TAIL", id: 0, body: Data())

        // 6. Build STAK header block (offset 0, 1536-byte header + stack script)
        var stakHeader = Data(count: 1536 - 16)
        func put32(_ blockOffset: Int, _ value: UInt32) {
            let idx = blockOffset - 16
            stakHeader[idx] = UInt8((value >> 24) & 0xFF)
            stakHeader[idx + 1] = UInt8((value >> 16) & 0xFF)
            stakHeader[idx + 2] = UInt8((value >> 8) & 0xFF)
            stakHeader[idx + 3] = UInt8(value & 0xFF)
        }
        func put16(_ blockOffset: Int, _ value: UInt16) {
            let idx = blockOffset - 16
            stakHeader[idx] = UInt8((value >> 8) & 0xFF)
            stakHeader[idx + 1] = UInt8(value & 0xFF)
        }
        put32(16, formatVersion)
        put32(36, UInt32(backgrounds.count))
        put32(40, UInt32(bitPattern: backgrounds.first?.id ?? 0))
        put32(44, UInt32(cards.count))
        put32(48, UInt32(bitPattern: cards.first?.id ?? 0))
        put32(52, UInt32(bitPattern: listID))
        put16(72, userLevel)
        put16(76, flags)
        put32(96, createdByBCD)
        put32(104, createdByBCD)
        if isHC2 {
            put16(440, UInt16(cardHeight))
            put16(442, UInt16(cardWidth))
        }
        if !stackScript.isEmpty {
            stakHeader.append(MacRomanCodec.encodeWithReplacement(normalizeLineEndingsToCR(stackScript)))
            stakHeader.append(0)
        }
        let stakBlock = makeBlock(tag: "STAK", id: -1, body: stakHeader)

        var file = Data()
        file.append(stakBlock)
        file.append(mastBlock)
        file.append(listBlock)
        file.append(pageBlock)
        for blk in builtBlocks {
            file.append(blk)
        }
        file.append(tailBlock)
        return file
    }
}
