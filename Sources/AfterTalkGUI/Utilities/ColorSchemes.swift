// ColorSchemes.swift
// AfterTalkGUI
//
// Mac OS 9 Platinum color schemes — all 21 from the Appearance Manager

import AfterTalkClient
import CImGui

/// User-selectable light/dark appearance mode for AfterTalkGUI.
enum AppearanceMode: Int32, CaseIterable {
    case system = 0
    case light = 1
    case dark = 2

    var label: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var caption: String {
        switch self {
        case .system: return "Matches your desktop Light or Dark appearance automatically."
        case .light: return "Classic Mac OS 9 Platinum light chrome and white document surfaces."
        case .dark: return "Dark Platinum chrome with matching accent highlights and dark document surfaces."
        }
    }
}

struct PlatinumScheme {
    let name: String
    let c0: (UInt8, UInt8, UInt8)
    let c1: (UInt8, UInt8, UInt8)
    let c2: (UInt8, UInt8, UInt8)
    let c3: (UInt8, UInt8, UInt8)
    let c4: (UInt8, UInt8, UInt8)

    init(
        name: String,
        c0: (UInt8, UInt8, UInt8),
        c1: (UInt8, UInt8, UInt8),
        c2: (UInt8, UInt8, UInt8),
        c3: (UInt8, UInt8, UInt8),
        c4: (UInt8, UInt8, UInt8)
    ) {
        self.name = name
        self.c0 = c0
        self.c1 = c1
        self.c2 = c2
        self.c3 = c3
        self.c4 = c4
    }

    init(name: String, ramp: PlatinumAccentRamp) {
        self.name = name
        self.c0 = (ramp.c0.red, ramp.c0.green, ramp.c0.blue)
        self.c1 = (ramp.c1.red, ramp.c1.green, ramp.c1.blue)
        self.c2 = (ramp.c2.red, ramp.c2.green, ramp.c2.blue)
        self.c3 = (ramp.c3.red, ramp.c3.green, ramp.c3.blue)
        self.c4 = (ramp.c4.red, ramp.c4.green, ramp.c4.blue)
    }

    func apply() {
        PlatinumSetColorScheme(
            c0.0, c0.1, c0.2,
            c1.0, c1.1, c1.2,
            c2.0, c2.1, c2.2,
            c3.0, c3.1, c3.2,
            c4.0, c4.1, c4.2
        )
    }

    /// Generates an authentic 5-stop Mac OS 9 Platinum color ramp (`c0..c4`) from an OS accent RGB color.
    /// Achromatic accents (e.g. macOS Graphite) map to a clean Graphite/Silver ramp; chromatic accents
    /// preserve the exact system hue across highlight (`c1`), base (`c0`), shadow (`c2`), dark (`c3`), and
    /// selection (`c4`) stops with guaranteed text contrast in both Light and Dark Platinum modes.
    static func fromSystemAccent(rgb: (UInt8, UInt8, UInt8), name: String = "System") -> PlatinumScheme {
        let r = Double(rgb.0) / 255.0
        let g = Double(rgb.1) / 255.0
        let b = Double(rgb.2) / 255.0

        let maxC = max(r, max(g, b))
        let minC = min(r, min(g, b))
        let delta = maxC - minC
        let l = (maxC + minC) * 0.5
        let s: Double = {
            guard delta > 0.0001 else { return 0 }
            return delta / (1.0 - abs(2.0 * l - 1.0))
        }()

        // Achromatic / Graphite accent (e.g. macOS Graphite)
        if s < 0.08 {
            return PlatinumScheme(
                name: name,
                c0: (0xBB, 0xBB, 0xBB),
                c1: (0xDD, 0xDD, 0xDD),
                c2: (0x88, 0x88, 0x88),
                c3: (0x66, 0x66, 0x66),
                c4: (0x44, 0x44, 0x44)
            )
        }

        // Hue in [0, 360)
        var h: Double = 0
        if delta > 0.0001 {
            if maxC == r {
                h = 60.0 * (((g - b) / delta).truncatingRemainder(dividingBy: 6.0))
            } else if maxC == g {
                h = 60.0 * (((b - r) / delta) + 2.0)
            } else {
                h = 60.0 * (((r - g) / delta) + 4.0)
            }
            if h < 0 { h += 360.0 }
        }

        func hslToRGB(hue: Double, sat: Double, light: Double) -> (UInt8, UInt8, UInt8) {
            let c = (1.0 - abs(2.0 * light - 1.0)) * sat
            let x = c * (1.0 - abs((hue / 60.0).truncatingRemainder(dividingBy: 2.0) - 1.0))
            let m = light - c * 0.5
            let (r1, g1, b1): (Double, Double, Double)
            switch hue {
            case 0..<60:    (r1, g1, b1) = (c, x, 0)
            case 60..<120:  (r1, g1, b1) = (x, c, 0)
            case 120..<180: (r1, g1, b1) = (0, c, x)
            case 180..<240: (r1, g1, b1) = (0, x, c)
            case 240..<300: (r1, g1, b1) = (x, 0, c)
            default:        (r1, g1, b1) = (c, 0, x)
            }
            let rByte = UInt8(max(0, min(255, Int(((r1 + m) * 255.0).rounded()))))
            let gByte = UInt8(max(0, min(255, Int(((g1 + m) * 255.0).rounded()))))
            let bByte = UInt8(max(0, min(255, Int(((b1 + m) * 255.0).rounded()))))
            return (rByte, gByte, bByte)
        }

        let satSoft = min(max(s, 0.30), 0.78)
        let satRich = min(max(s, 0.35), 0.82)
        let satDeep = min(max(s, 0.38), 0.85)

        let c1 = hslToRGB(hue: h, sat: satSoft, light: 0.80)
        let c0 = hslToRGB(hue: h, sat: satSoft, light: 0.60)
        let c2 = hslToRGB(hue: h, sat: satRich, light: 0.45)
        let c3 = hslToRGB(hue: h, sat: satRich, light: 0.34)

        // Cap c4 perceived luminance <= 96 so white text in Light Mode always has strong contrast (even for Yellow/Green)
        var c4 = hslToRGB(hue: h, sat: satDeep, light: 0.24)
        let c4Lum = 0.299 * Double(c4.0) + 0.587 * Double(c4.1) + 0.114 * Double(c4.2)
        if c4Lum > 96.0 {
            let scale = 96.0 / c4Lum
            c4 = (
                UInt8(max(0, min(255, Int((Double(c4.0) * scale).rounded())))),
                UInt8(max(0, min(255, Int((Double(c4.1) * scale).rounded())))),
                UInt8(max(0, min(255, Int((Double(c4.2) * scale).rounded()))))
            )
        }

        return PlatinumScheme(name: name, c0: c0, c1: c1, c2: c2, c3: c3, c4: c4)
    }
}

let platinumSchemes: [PlatinumScheme] = [
    PlatinumScheme(name: "Silver",        c0: (0xCC,0xCC,0xCC), c1: (0xEE,0xEE,0xEE), c2: (0xAA,0xAA,0xAA), c3: (0x77,0x77,0x77), c4: (0x55,0x55,0x55)),
    PlatinumScheme(name: "Azul",          c0: (0x99,0xBB,0xDD), c1: (0xBB,0xDD,0xEE), c2: (0x77,0x99,0xBB), c3: (0x55,0x66,0x88), c4: (0x33,0x44,0x66)),
    PlatinumScheme(name: "Black & White", c0: (0x88,0x88,0x88), c1: (0xCC,0xCC,0xCC), c2: (0x66,0x66,0x66), c3: (0x44,0x44,0x44), c4: (0x22,0x22,0x22)),
    PlatinumScheme(name: "Bondi",         c0: (0x66,0xBB,0xCC), c1: (0x99,0xDD,0xEE), c2: (0x44,0x99,0xAA), c3: (0x33,0x77,0x88), c4: (0x22,0x55,0x66)),
    PlatinumScheme(name: "Copper",        c0: (0xCC,0x99,0x66), c1: (0xEE,0xBB,0x88), c2: (0xAA,0x77,0x44), c3: (0x88,0x55,0x33), c4: (0x66,0x33,0x22)),
    PlatinumScheme(name: "Crimson",       c0: (0xCC,0x66,0x66), c1: (0xEE,0x99,0x99), c2: (0xAA,0x44,0x44), c3: (0x88,0x33,0x33), c4: (0x66,0x22,0x22)),
    PlatinumScheme(name: "Emerald",       c0: (0x66,0xBB,0x66), c1: (0x99,0xDD,0x99), c2: (0x44,0x99,0x44), c3: (0x33,0x77,0x33), c4: (0x22,0x55,0x22)),
    PlatinumScheme(name: "French Blue",   c0: (0x66,0x66,0xCC), c1: (0x99,0x99,0xEE), c2: (0x44,0x44,0xAA), c3: (0x33,0x33,0x88), c4: (0x22,0x22,0x66)),
    PlatinumScheme(name: "Gold",          c0: (0xCC,0xBB,0x66), c1: (0xEE,0xDD,0x99), c2: (0xAA,0x99,0x44), c3: (0x88,0x77,0x33), c4: (0x66,0x55,0x22)),
    PlatinumScheme(name: "Ivy",           c0: (0x66,0x99,0x66), c1: (0x99,0xBB,0x99), c2: (0x44,0x77,0x44), c3: (0x33,0x55,0x33), c4: (0x22,0x33,0x22)),
    PlatinumScheme(name: "Lavender",      c0: (0x99,0x99,0xCC), c1: (0xBB,0xBB,0xEE), c2: (0x77,0x77,0xAA), c3: (0x55,0x55,0x88), c4: (0x33,0x33,0x66)),
    PlatinumScheme(name: "Magenta",       c0: (0xCC,0x66,0xCC), c1: (0xEE,0x99,0xEE), c2: (0xAA,0x44,0xAA), c3: (0x88,0x33,0x88), c4: (0x66,0x22,0x66)),
    PlatinumScheme(name: "Nutmeg",        c0: (0x99,0x66,0x33), c1: (0xBB,0x88,0x66), c2: (0x77,0x44,0x22), c3: (0x55,0x33,0x11), c4: (0x33,0x22,0x00)),
    PlatinumScheme(name: "Pistachio",     c0: (0x99,0xCC,0x66), c1: (0xBB,0xEE,0x99), c2: (0x77,0xAA,0x44), c3: (0x55,0x88,0x33), c4: (0x33,0x66,0x22)),
    PlatinumScheme(name: "Plum",          c0: (0x99,0x66,0xCC), c1: (0xBB,0x99,0xEE), c2: (0x77,0x44,0xAA), c3: (0x55,0x33,0x88), c4: (0x33,0x22,0x66)),
    PlatinumScheme(name: "Poppy",         c0: (0xCC,0x66,0x33), c1: (0xEE,0x88,0x66), c2: (0xAA,0x44,0x22), c3: (0x88,0x33,0x11), c4: (0x66,0x22,0x00)),
    PlatinumScheme(name: "Rose",          c0: (0xCC,0x66,0x99), c1: (0xEE,0x99,0xBB), c2: (0xAA,0x44,0x77), c3: (0x88,0x33,0x55), c4: (0x66,0x22,0x33)),
    PlatinumScheme(name: "Sapphire",      c0: (0x33,0x66,0xCC), c1: (0x66,0x99,0xEE), c2: (0x22,0x44,0xAA), c3: (0x11,0x33,0x88), c4: (0x00,0x22,0x66)),
    PlatinumScheme(name: "Sunny",         c0: (0xCC,0xCC,0x66), c1: (0xEE,0xEE,0x99), c2: (0xAA,0xAA,0x44), c3: (0x88,0x88,0x33), c4: (0x66,0x66,0x22)),
    PlatinumScheme(name: "Teal",          c0: (0x33,0x99,0x99), c1: (0x66,0xBB,0xBB), c2: (0x22,0x77,0x77), c3: (0x11,0x55,0x55), c4: (0x00,0x33,0x33)),
    PlatinumScheme(name: "Turquoise",     c0: (0x66,0xCC,0xCC), c1: (0x99,0xEE,0xEE), c2: (0x44,0xAA,0xAA), c3: (0x33,0x88,0x88), c4: (0x22,0x66,0x66)),
]

// MARK: - Classic Mac OS 9 Finder Labels (FinderFlags bits 1-3, values 0-7)

struct FinderLabelInfo {
    let index: Int          // Value stored in FinderFlags.labelColor (0...7)
    let name: String
    let rgb: (UInt8, UInt8, UInt8)

    var colorVec4: ImVec4 {
        ImVec4(Float(rgb.0) / 255.0, Float(rgb.1) / 255.0, Float(rgb.2) / 255.0, 1.0)
    }

    var colorU32: ImU32 {
        ImU32(rgb.0) | (ImU32(rgb.1) << 8) | (ImU32(rgb.2) << 16) | (ImU32(255) << 24)
    }

    /// Subtle tint for unselected icon/list label pill in Finder
    var tintU32: ImU32 {
        if PlatinumIsDarkMode() {
            // Blend 36% label color with 64% dark document surface (#1B1B1F) for crisp light text readability
            let r = UInt8((Int(rgb.0) * 36 + 0x1B * 64) / 100)
            let g = UInt8((Int(rgb.1) * 36 + 0x1B * 64) / 100)
            let b = UInt8((Int(rgb.2) * 36 + 0x1F * 64) / 100)
            return ImU32(r) | (ImU32(g) << 8) | (ImU32(b) << 16) | (ImU32(255) << 24)
        }
        // Blend 28% label color with 72% white for crisp readability on black text
        let r = UInt8((Int(rgb.0) * 28 + 255 * 72) / 100)
        let g = UInt8((Int(rgb.1) * 28 + 255 * 72) / 100)
        let b = UInt8((Int(rgb.2) * 28 + 255 * 72) / 100)
        return ImU32(r) | (ImU32(g) << 8) | (ImU32(b) << 16) | (ImU32(255) << 24)
    }
}

/// Ordered as shown in Classic Mac OS 9 Finder's Label menu (None, then 7 -> 1)
let classicFinderLabels: [FinderLabelInfo] = [
    FinderLabelInfo(index: 0, name: "None",        rgb: (0xDD, 0xDD, 0xDD)),
    FinderLabelInfo(index: 7, name: "Essential",   rgb: (0xFF, 0x64, 0x02)),
    FinderLabelInfo(index: 6, name: "Hot",         rgb: (0xDD, 0x09, 0x07)),
    FinderLabelInfo(index: 5, name: "In Progress", rgb: (0xF2, 0x08, 0x84)),
    FinderLabelInfo(index: 4, name: "Cool",        rgb: (0x02, 0xAB, 0xEA)),
    FinderLabelInfo(index: 3, name: "Personal",    rgb: (0x00, 0x00, 0xD3)),
    FinderLabelInfo(index: 2, name: "Project 1",   rgb: (0x00, 0x64, 0x12)),
    FinderLabelInfo(index: 1, name: "Project 2",   rgb: (0x56, 0x2C, 0x05)),
]

func finderLabelInfo(for colorIndex: Int) -> FinderLabelInfo? {
    guard colorIndex >= 1, colorIndex <= 7 else { return nil }
    return classicFinderLabels.first { $0.index == colorIndex }
}
