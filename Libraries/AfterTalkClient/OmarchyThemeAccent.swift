// OmarchyThemeAccent.swift
// AfterTalkClient
//
// Pure-Swift reader and parser for Omarchy Linux theme accent colors
// (`~/.config/omarchy/current/theme/`), plus synthesis of an authentic
// Classic Mac OS 9 Appearance Manager 5-color Platinum accent ramp.
//
// All parsing uses explicit character-by-character token/line scanners
// (no regular expressions) and is compiled cross-platform so unit tests
// and macOS visual QA previews run identically everywhere.

public import Foundation

/// An opaque 24-bit sRGB color value parsed from a Linux desktop theme file.
///
/// Supports the hex and functional RGB/RGBA syntaxes used across Omarchy theme
/// files:
/// - CSS Color Module Level 4 hex literals (`#RGB`, `#RRGGBB`, `#RRGGBBAA`)
/// - Alacritty / TOML `0xRRGGBB` integer-style hex strings
/// - Hyprland `rgb(RRGGBB)` and `rgba(RRGGBBAA)` hex color functions
/// - CSS `rgb(r, g, b)` and `rgba(r, g, b, a)` decimal channel functions
public struct RGBColor: Sendable, Equatable, Hashable {
    /// Red channel (`0...255`).
    public let red: UInt8
    /// Green channel (`0...255`).
    public let green: UInt8
    /// Blue channel (`0...255`).
    public let blue: UInt8

    /// Creates an `RGBColor` from 8-bit red, green, and blue channels.
    public init(red: UInt8, green: UInt8, blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    /// Uppercase `#RRGGBB` hexadecimal string representation.
    public var hexString: String {
        let r = Self.hexByte(red)
        let g = Self.hexByte(green)
        let b = Self.hexByte(blue)
        return "#\(r)\(g)\(b)"
    }

    /// Parses a single color literal in `#RGB`, `#RRGGBB`, `#RRGGBBAA`,
    /// `0xRRGGBB`, Hyprland `rgb(RRGGBB)` / `rgba(RRGGBBAA)`, or CSS
    /// `rgb(r, g, b)` / `rgba(r, g, b, a)` syntax.
    ///
    /// - Parameter raw: The raw color token, optionally surrounded by ASCII
    ///   whitespace or matching single/double quotes.
    /// - Returns: The parsed `RGBColor`, or `nil` if the token is malformed or
    ///   contains trailing garbage.
    public static func parse(_ raw: String) -> RGBColor? {
        let token = stripQuotesAndWhitespace(raw)
        guard !token.isEmpty else { return nil }

        // 1. CSS hex literals: #RGB, #RRGGBB, #RRGGBBAA (CSS Color 4 §5.2)
        if token.hasPrefix("#") {
            return parseHexDigits(token.dropFirst())
        }

        // 2. Alacritty / C-style hex literals: 0xRRGGBB / 0XRRGGBB
        if token.hasPrefix("0x") || token.hasPrefix("0X") {
            let digits = token.dropFirst(2)
            // Only accept exact 6-digit RRGGBB or 8-digit RRGGBBAA hex strings
            guard digits.count == 6 || digits.count == 8 else { return nil }
            return parseHexDigits(digits)
        }

        // 3. Functional notations: rgb(...) / rgba(...)
        let lower = token.lowercased()
        if lower.hasPrefix("rgba("), token.hasSuffix(")") {
            let inner = token.dropFirst(5).dropLast()
            return parseRGBFunctionArgs(inner, expectsAlpha: true)
        }
        if lower.hasPrefix("rgb("), token.hasSuffix(")") {
            let inner = token.dropFirst(4).dropLast()
            return parseRGBFunctionArgs(inner, expectsAlpha: false)
        }

        return nil
    }

    /// Parses the argument body inside `rgb(...)` or `rgba(...)`.
    ///
    /// Handles both Hyprland's single packed-hex syntax (`rgb(7aa2f7)` /
    /// `rgba(7aa2f7ee)`, per Hyprland Wiki "Configuring → Variables → Color")
    /// and CSS comma-separated decimal channels (`rgb(122, 162, 247)` /
    /// `rgba(122, 162, 247, 0.9)` per CSS Color 4 §5.1).
    private static func parseRGBFunctionArgs(_ inner: Substring, expectsAlpha: Bool) -> RGBColor? {
        let trimmed = trimASCIIWhitespace(inner)
        guard !trimmed.isEmpty else { return nil }

        // Comma-separated decimal channels: rgb(r, g, b) or rgba(r, g, b, a)
        if trimmed.contains(",") {
            let parts = trimmed.split(separator: ",", omittingEmptySubsequences: false)
                .map { trimASCIIWhitespace($0) }
            let expectedCount = expectsAlpha ? 4 : 3
            guard parts.count == expectedCount else { return nil }
            guard let r = parseDecimalByte(parts[0]),
                  let g = parseDecimalByte(parts[1]),
                  let b = parseDecimalByte(parts[2]) else {
                return nil
            }
            if expectsAlpha {
                // Validate the alpha component is a finite numeric value (0.0...1.0 or 0%...100%)
                let alphaStr = parts[3]
                if alphaStr.hasSuffix("%") {
                    guard let pct = Double(alphaStr.dropLast()), pct.isFinite, pct >= 0, pct <= 100 else {
                        return nil
                    }
                } else {
                    guard let alpha = Double(alphaStr), alpha.isFinite, alpha >= 0, alpha <= 1 else {
                        return nil
                    }
                }
            }
            return RGBColor(red: r, green: g, blue: b)
        }

        // Packed Hyprland hex form: rgb(RRGGBB) or rgba(RRGGBBAA)
        let requiredDigits = expectsAlpha ? 8 : 6
        guard trimmed.count == requiredDigits else { return nil }
        return parseHexDigits(trimmed)
    }

    /// Parses 3 (`RGB`), 6 (`RRGGBB`), or 8 (`RRGGBBAA`) ASCII hex digits into an `RGBColor`.
    private static func parseHexDigits(_ digits: Substring) -> RGBColor? {
        let scalars = Array(digits.unicodeScalars)
        switch scalars.count {
        case 3:
            // CSS Color 4 §5.2: expand each 4-bit nibble N to NN (N * 17)
            guard let r = hexNibble(scalars[0]),
                  let g = hexNibble(scalars[1]),
                  let b = hexNibble(scalars[2]) else {
                return nil
            }
            return RGBColor(red: r * 17, green: g * 17, blue: b * 17)
        case 6, 8:
            guard let rHi = hexNibble(scalars[0]), let rLo = hexNibble(scalars[1]),
                  let gHi = hexNibble(scalars[2]), let gLo = hexNibble(scalars[3]),
                  let bHi = hexNibble(scalars[4]), let bLo = hexNibble(scalars[5]) else {
                return nil
            }
            if scalars.count == 8 {
                // Validate the alpha byte consists of valid hex digits even though Platinum accents are opaque.
                guard hexNibble(scalars[6]) != nil, hexNibble(scalars[7]) != nil else {
                    return nil
                }
            }
            return RGBColor(
                red: (rHi << 4) | rLo,
                green: (gHi << 4) | gLo,
                blue: (bHi << 4) | bLo
            )
        default:
            return nil
        }
    }

    /// Converts a single ASCII hexadecimal scalar to its 0...15 value.
    private static func hexNibble(_ scalar: UnicodeScalar) -> UInt8? {
        switch scalar.value {
        case 0x30...0x39: return UInt8(scalar.value - 0x30)       // '0'...'9'
        case 0x41...0x46: return UInt8(scalar.value - 0x41 + 10)  // 'A'...'F'
        case 0x61...0x66: return UInt8(scalar.value - 0x61 + 10)  // 'a'...'f'
        default: return nil
        }
    }

    /// Parses an unsigned ASCII decimal integer strictly in `0...255`.
    private static func parseDecimalByte(_ slice: Substring) -> UInt8? {
        guard !slice.isEmpty else { return nil }
        var value = 0
        for scalar in slice.unicodeScalars {
            guard scalar.value >= 0x30 && scalar.value <= 0x39 else { return nil }
            value = value * 10 + Int(scalar.value - 0x30)
            if value > 255 { return nil }
        }
        return UInt8(value)
    }

    /// Formats a byte as two uppercase ASCII hex digits.
    private static func hexByte(_ value: UInt8) -> String {
        let digits: [Character] = ["0", "1", "2", "3", "4", "5", "6", "7",
                                   "8", "9", "A", "B", "C", "D", "E", "F"]
        return String([digits[Int(value >> 4)], digits[Int(value & 0x0F)]])
    }

    /// Trims ASCII spaces/tabs/newlines and one matched pair of quotes (`"..."` or `'...'`).
    private static func stripQuotesAndWhitespace(_ raw: String) -> Substring {
        var slice = trimASCIIWhitespace(raw[...])
        if slice.count >= 2 {
            let first = slice.first
            let last = slice.last
            if (first == "\"" && last == "\"") || (first == "'" && last == "'") {
                slice = trimASCIIWhitespace(slice.dropFirst().dropLast())
            }
        }
        return slice
    }

    /// Trims leading and trailing ASCII whitespace (`' '`, `'\t'`, `'\r'`, `'\n'`).
    fileprivate static func trimASCIIWhitespace(_ slice: Substring) -> Substring {
        var start = slice.startIndex
        var end = slice.endIndex
        while start < end && isASCIIWhitespace(slice[start]) {
            start = slice.index(after: start)
        }
        while end > start {
            let prev = slice.index(before: end)
            if isASCIIWhitespace(slice[prev]) {
                end = prev
            } else {
                break
            }
        }
        return slice[start..<end]
    }

    /// Returns `true` for ASCII horizontal/vertical whitespace characters.
    fileprivate static func isASCIIWhitespace(_ ch: Character) -> Bool {
        ch == " " || ch == "\t" || ch == "\r" || ch == "\n"
    }
}

/// Identifies which file inside `~/.config/omarchy/current/theme/` supplied the
/// resolved accent color.
public enum OmarchyThemeSource: String, Sendable, Equatable, CaseIterable {
    /// Unified Omarchy palette (`colors.toml`).
    case colorsToml = "colors.toml"
    /// Hyprland window manager theme rules (`hyprland.conf`).
    case hyprlandConf = "hyprland.conf"
    /// Waybar GTK CSS stylesheet (`waybar.css`).
    case waybarCSS = "waybar.css"
    /// Alacritty terminal palette (`alacritty.toml`).
    case alacrittyToml = "alacritty.toml"

    /// Deterministic lookup order when inspecting a theme directory.
    public static let lookupOrder: [OmarchyThemeSource] = [
        .colorsToml,
        .hyprlandConf,
        .waybarCSS,
        .alacrittyToml,
    ]
}

/// Resolved Omarchy Linux theme accent color and provenance metadata.
public struct OmarchyThemeAccent: Sendable, Equatable {
    /// Primary accent color extracted from the active Omarchy theme.
    public let color: RGBColor
    /// Theme file that supplied `color`.
    public let source: OmarchyThemeSource
    /// Human-readable theme name derived from the resolved symlink target
    /// directory (for example `"Tokyo Night"` for `.../themes/tokyo-night`),
    /// or `nil` when the theme directory has no meaningful distinct target name.
    public let themeName: String?

    /// Creates an `OmarchyThemeAccent` snapshot.
    public init(color: RGBColor, source: OmarchyThemeSource, themeName: String? = nil) {
        self.color = color
        self.source = source
        self.themeName = themeName
    }

    /// Synthesizes a 5-color Classic Mac OS 9 Appearance Manager Platinum ramp
    /// matching this accent's hue and saturation.
    public var platinumRamp: PlatinumAccentRamp {
        PlatinumAccentRamp.synthesized(from: color)
    }

    /// Concise status caption suitable for Platinum Appearance settings UI.
    public var summaryDescription: String {
        if let themeName, !themeName.isEmpty {
            return "\(themeName) (\(color.hexString), from \(source.rawValue))"
        }
        return "\(color.hexString) (from \(source.rawValue))"
    }
}

/// A Classic Mac OS 8.5–9 Appearance Manager 5-step Platinum accent color ramp.
///
/// Per *Mac OS 8 Human Interface Guidelines* and Apple's Appearance Manager
/// Platinum theme (`PLAT` color variations, reflected in `ColorSchemes.swift`
/// and `PlatinumSetColorScheme`), every Platinum accent variation defines five
/// tones:
/// - `c1`: lightest highlight bevel / bright fill (highest lightness)
/// - `c0`: primary accent fill (used for control fills and swatch left half)
/// - `c2`: mid-tone shade (thumb/border body)
/// - `c3`: dark shade bevel
/// - `c4`: deepest accent (selection highlight behind white text, progress
///   bar core, active focus ring)
public struct PlatinumAccentRamp: Sendable, Equatable {
    /// Primary accent fill (`c0`).
    public let c0: RGBColor
    /// Lightest highlight bevel (`c1`).
    public let c1: RGBColor
    /// Mid-tone shade (`c2`).
    public let c2: RGBColor
    /// Dark bevel shade (`c3`).
    public let c3: RGBColor
    /// Deepest highlight / focus accent (`c4`).
    public let c4: RGBColor

    /// Creates a 5-step Platinum accent ramp.
    public init(c0: RGBColor, c1: RGBColor, c2: RGBColor, c3: RGBColor, c4: RGBColor) {
        self.c0 = c0
        self.c1 = c1
        self.c2 = c2
        self.c3 = c3
        self.c4 = c4
    }

    /// Synthesizes an authentic 5-step Platinum accent ramp from a single sRGB
    /// accent color by preserving its HSL hue and fitting five monotonic
    /// Appearance Manager lightness tiers (`c1 > c0 > c2 > c3 > c4`).
    ///
    /// Keeping `c4` at lightness `0.26` guarantees crisp legibility for white
    /// text drawn over selected list/menu rows (matching Apple's Lavender,
    /// Bondi, and Sapphire presets), while capping saturation at `0.62` keeps
    /// bright terminal neon colors cohesive against `#DDDDDD` Platinum chrome.
    ///
    /// - Parameter accent: Base accent color from the active Omarchy theme.
    /// - Returns: A 5-step `PlatinumAccentRamp`.
    public static func synthesized(from accent: RGBColor) -> PlatinumAccentRamp {
        let (h, rawS, _) = rgbToHSL(accent)

        // Monochrome / near-gray accents (e.g. Matte Black / Graphite themes)
        // produce a crisp neutral Silver/Graphite ramp with zero chromatic tint.
        let s: Double = rawS < 0.06 ? 0.0 : min(max(rawS, 0.28), 0.62)

        // Lightness tiers calibrated against Apple's 21 Appearance Manager presets
        // (e.g. Lavender c1=0.83, c0=0.70, c2=0.57, c3=0.43, c4=0.30).
        let c1 = hslToRGB(h: h, s: s * 0.90, l: 0.80)
        let c0 = hslToRGB(h: h, s: s,        l: 0.64)
        let c2 = hslToRGB(h: h, s: s,        l: 0.50)
        let c3 = hslToRGB(h: h, s: s * 0.96, l: 0.37)
        let c4 = hslToRGB(h: h, s: s * 0.92, l: 0.26)
        return PlatinumAccentRamp(c0: c0, c1: c1, c2: c2, c3: c3, c4: c4)
    }

    /// Converts an 8-bit sRGB color to `(hue [0, 360), saturation [0, 1], lightness [0, 1])`
    /// using the standard CSS Color 4 §7 HSL algorithm.
    private static func rgbToHSL(_ color: RGBColor) -> (Double, Double, Double) {
        let r = Double(color.red) / 255.0
        let g = Double(color.green) / 255.0
        let b = Double(color.blue) / 255.0
        let maxC = max(r, max(g, b))
        let minC = min(r, min(g, b))
        let delta = maxC - minC
        let l = (maxC + minC) * 0.5

        guard delta > 0.0001 else {
            return (0.0, 0.0, l)
        }

        let s = delta / (1.0 - abs(2.0 * l - 1.0))
        let rawH: Double
        if maxC == r {
            rawH = ((g - b) / delta).truncatingRemainder(dividingBy: 6.0)
        } else if maxC == g {
            rawH = ((b - r) / delta) + 2.0
        } else {
            rawH = ((r - g) / delta) + 4.0
        }
        var h = rawH * 60.0
        if h < 0 { h += 360.0 }
        return (h, min(max(s, 0.0), 1.0), min(max(l, 0.0), 1.0))
    }

    /// Converts HSL (`h` in `[0, 360)`, `s`/`l` in `[0, 1]`) back to 8-bit sRGB
    /// using the standard CSS Color 4 §7 algorithm.
    private static func hslToRGB(h: Double, s: Double, l: Double) -> RGBColor {
        let clampedS = min(max(s, 0.0), 1.0)
        let clampedL = min(max(l, 0.0), 1.0)
        let c = (1.0 - abs(2.0 * clampedL - 1.0)) * clampedS
        let hPrime = (h.truncatingRemainder(dividingBy: 360.0) + 360.0)
            .truncatingRemainder(dividingBy: 360.0) / 60.0
        let x = c * (1.0 - abs(hPrime.truncatingRemainder(dividingBy: 2.0) - 1.0))
        let m = clampedL - c * 0.5

        let (r1, g1, b1): (Double, Double, Double)
        switch hPrime {
        case 0..<1: (r1, g1, b1) = (c, x, 0)
        case 1..<2: (r1, g1, b1) = (x, c, 0)
        case 2..<3: (r1, g1, b1) = (0, c, x)
        case 3..<4: (r1, g1, b1) = (0, x, c)
        case 4..<5: (r1, g1, b1) = (x, 0, c)
        default:    (r1, g1, b1) = (c, 0, x)
        }

        func toByte(_ v: Double) -> UInt8 {
            UInt8(min(max(Int((v * 255.0).rounded()), 0), 255))
        }
        return RGBColor(red: toByte(r1 + m), green: toByte(g1 + m), blue: toByte(b1 + m))
    }
}

/// Pure-Swift, regex-free parser and filesystem loader for Omarchy Linux theme
/// accent colors (`~/.config/omarchy/current/theme/`).
///
/// Inspects theme files in priority order (`colors.toml`, `hyprland.conf`,
/// `waybar.css`, `alacritty.toml`) using dedicated line/token scanners for each
/// format.
public enum OmarchyThemeParser {
    /// `UserDefaults` key storing whether `AfterTalkGUI` should match the active
    /// Omarchy theme accent on Linux.
    public static let matchAccentUserDefaultsKey = "AfterTalkGUI.MatchOmarchyThemeAccent"

    /// Resolves the Omarchy active theme directory per the XDG Base Directory
    /// Specification (`$XDG_CONFIG_HOME/omarchy/current/theme`, falling back to
    /// `$HOME/.config/omarchy/current/theme`).
    public static func defaultThemeDirectory(
        homeDirectory: String,
        xdgConfigHome: String? = nil
    ) -> URL {
        let baseConfig: String
        if let xdg = xdgConfigHome?.trimmingCharacters(in: .whitespacesAndNewlines), !xdg.isEmpty {
            baseConfig = xdg
        } else {
            let trimmedHome = homeDirectory.hasSuffix("/") && homeDirectory.count > 1
                ? String(homeDirectory.dropLast())
                : homeDirectory
            baseConfig = "\(trimmedHome)/.config"
        }
        return URL(fileURLWithPath: baseConfig, isDirectory: true)
            .appendingPathComponent("omarchy/current/theme", isDirectory: true)
    }

    /// Loads the active Omarchy theme accent from the current Linux host's
    /// `~/.config/omarchy/current/theme/` directory.
    ///
    /// Always returns `nil` on non-Linux platforms; use
    /// ``loadAccent(fromThemeDirectory:)`` for cross-platform tests and previews.
    public static func loadCurrentLinuxAccent() -> OmarchyThemeAccent? {
        #if os(Linux)
        let dir = defaultThemeDirectory(
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path,
            xdgConfigHome: ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]
        )
        return loadAccent(fromThemeDirectory: dir)
        #else
        return nil
        #endif
    }

    /// Loads an Omarchy theme accent from an explicit theme directory by checking
    /// `colors.toml`, `hyprland.conf`, `waybar.css`, and `alacritty.toml` in
    /// order.
    ///
    /// - Parameter themeDirectory: Path to an Omarchy theme directory (or symlink
    ///   pointing to one).
    /// - Returns: The first successfully parsed ``OmarchyThemeAccent``, or `nil`
    ///   if the directory does not exist or contains no recognizable accent color.
    public static func loadAccent(fromThemeDirectory themeDirectory: URL) -> OmarchyThemeAccent? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: themeDirectory.path, isDirectory: &isDir),
              isDir.boolValue else {
            return nil
        }

        let resolvedName = deriveThemeDisplayName(from: themeDirectory)

        for source in OmarchyThemeSource.lookupOrder {
            let fileURL = themeDirectory.appendingPathComponent(source.rawValue, isDirectory: false)
            guard let contents = try? String(contentsOf: fileURL, encoding: .utf8) else {
                continue
            }
            if let color = parse(contents, as: source) {
                return OmarchyThemeAccent(color: color, source: source, themeName: resolvedName)
            }
        }
        return nil
    }

    /// Dispatches raw file text to the format-specific scanner for `source`.
    public static func parse(_ contents: String, as source: OmarchyThemeSource) -> RGBColor? {
        switch source {
        case .colorsToml:    return parseColorsToml(contents)
        case .hyprlandConf:  return parseHyprlandConf(contents)
        case .waybarCSS:     return parseWaybarCSS(contents)
        case .alacrittyToml: return parseAlacrittyToml(contents)
        }
    }

    // MARK: - colors.toml (TOML 1.0 Flat Key-Value Palette)

    /// Parses Omarchy's unified `colors.toml` palette file (TOML 1.0 key/value
    /// syntax) and returns the highest-priority accent color.
    ///
    /// Key priority: `accent` → `active_border` → `selection_background` →
    /// `blue` → `color4` → `primary`.
    public static func parseColorsToml(_ contents: String) -> RGBColor? {
        let entries = scanTOMLKeyValues(contents)
        let preferredKeys = [
            "accent",
            "active_border",
            "selection_background",
            "blue",
            "color4",
            "primary",
        ]
        // Prefer top-level keys first, then fall back to any section carrying the key.
        for key in preferredKeys {
            if let raw = entries[""]?[key], let color = RGBColor.parse(raw) {
                return color
            }
        }
        for key in preferredKeys {
            for section in entries.keys.sorted() where !section.isEmpty {
                if let raw = entries[section]?[key], let color = RGBColor.parse(raw) {
                    return color
                }
            }
        }
        return nil
    }

    // MARK: - hyprland.conf (Hyprland Configuration Syntax)

    /// Parses a Hyprland theme file (`hyprland.conf`) for active border or accent
    /// color assignments.
    ///
    /// Handles Hyprland `#` comments, `$variable = value` substitutions
    /// (including `$activeBorderColor`), and multi-stop gradient border values
    /// such as `col.active_border = rgba(7aa2f7ee) rgba(bb9af7ee) 45deg` (taking
    /// the first valid color stop).
    public static func parseHyprlandConf(_ contents: String) -> RGBColor? {
        var variables: [String: String] = [:]
        var assignments: [String: String] = [:]

        // Split on `.isNewline` so both LF and CRLF files parse identically.
        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let line = stripHashComment(rawLine)
            guard !line.isEmpty else { continue }
            guard let eqIdx = line.firstIndex(of: "=") else { continue }

            let key = String(RGBColor.trimASCIIWhitespace(line[..<eqIdx]))
            let value = String(RGBColor.trimASCIIWhitespace(line[line.index(after: eqIdx)...]))
            guard !key.isEmpty, !value.isEmpty else { continue }

            if key.hasPrefix("$") {
                variables[key] = value
            } else {
                assignments[key.lowercased()] = value
            }
        }

        let preferredKeys = ["col.active_border", "col.border_active"]
        for key in preferredKeys {
            if let rawVal = assignments[key],
               let color = extractFirstHyprlandColor(from: rawVal, variables: variables) {
                return color
            }
        }

        // Fall back to explicit Omarchy Hyprland accent variables when no border rule is present.
        let preferredVars = ["$activeBorderColor", "$accent", "$accentColor"]
        for varName in preferredVars {
            if let rawVal = variables[varName],
               let color = extractFirstHyprlandColor(from: rawVal, variables: variables) {
                return color
            }
        }
        return nil
    }

    /// Extracts the first parseable color token from a Hyprland border expression,
    /// expanding `$variable` references up to a bounded depth (preventing cycles).
    private static func extractFirstHyprlandColor(
        from raw: String,
        variables: [String: String],
        depth: Int = 0
    ) -> RGBColor? {
        guard depth < 4 else { return nil }
        // Tokenize on whitespace while keeping `rgb(...)` / `rgba(...)` intact even
        // when CSS-style comma arguments include spaces (`rgba(122, 162, 247, 1)`).
        let tokens = splitHyprlandTokens(raw)
        for token in tokens {
            if token.hasPrefix("$") {
                if let expanded = variables[token],
                   let resolved = extractFirstHyprlandColor(from: expanded, variables: variables, depth: depth + 1) {
                    return resolved
                }
                continue
            }
            if let color = RGBColor.parse(token) {
                return color
            }
        }
        return nil
    }

    /// Splits a Hyprland value string on ASCII whitespace outside parentheses.
    private static func splitHyprlandTokens(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var parenDepth = 0

        for ch in text {
            if ch == "(" {
                parenDepth += 1
                current.append(ch)
            } else if ch == ")" {
                if parenDepth > 0 { parenDepth -= 1 }
                current.append(ch)
            } else if parenDepth == 0 && RGBColor.isASCIIWhitespace(ch) {
                if !current.isEmpty {
                    tokens.append(current)
                    current.removeAll(keepingCapacity: true)
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    // MARK: - waybar.css (GTK 3/4 CSS `@define-color` Directives)

    /// Parses GTK CSS `@define-color <name> <color>;` directives from Waybar's
    /// `waybar.css` stylesheet (per GTK CSS Overview, `@define-color` syntax).
    ///
    /// Properly strips `/* ... */` CSS block comments (including multi-line
    /// comments) before scanning statements, and resolves `@other_name` color
    /// aliases.
    ///
    /// Color name priority: `accent` → `active` → `primary` → `border` →
    /// `selected` → `highlight` → `blue`.
    public static func parseWaybarCSS(_ contents: String) -> RGBColor? {
        let cleaned = stripCSSComments(contents)
        var definitions: [String: String] = [:]

        // Scan semicolon-terminated statements for `@define-color <ident> <value>`.
        for rawStatement in cleaned.split(separator: ";") {
            let stmt = RGBColor.trimASCIIWhitespace(rawStatement)
            guard !stmt.isEmpty else { continue }

            // Handle statements that may follow a closing `}` from a previous CSS rule.
            let candidate: Substring
            if let braceIdx = stmt.lastIndex(of: "}") {
                candidate = RGBColor.trimASCIIWhitespace(stmt[stmt.index(after: braceIdx)...])
            } else {
                candidate = stmt
            }

            let prefix = "@define-color"
            guard candidate.count > prefix.count,
                  candidate.prefix(prefix.count).lowercased() == prefix else {
                continue
            }
            let afterPrefix = candidate.dropFirst(prefix.count)
            // Directive keyword must be separated from the color name by whitespace.
            guard let firstChar = afterPrefix.first, RGBColor.isASCIIWhitespace(firstChar) else {
                continue
            }
            let rest = RGBColor.trimASCIIWhitespace(afterPrefix)
            guard let nameEnd = rest.firstIndex(where: RGBColor.isASCIIWhitespace) else {
                continue
            }
            let name = String(rest[..<nameEnd]).lowercased()
            let value = String(RGBColor.trimASCIIWhitespace(rest[nameEnd...]))
            guard !name.isEmpty, !value.isEmpty else { continue }
            definitions[name] = value
        }

        let preferredNames = [
            "accent",
            "active",
            "primary",
            "border",
            "selected",
            "highlight",
            "blue",
        ]
        for name in preferredNames {
            if let color = resolveGTKColor(name: name, definitions: definitions) {
                return color
            }
        }
        return nil
    }

    /// Resolves a GTK `@define-color` entry, following `@alias` references up to
    /// 4 hops to avoid infinite loops on cyclic stylesheets.
    private static func resolveGTKColor(
        name: String,
        definitions: [String: String],
        depth: Int = 0
    ) -> RGBColor? {
        guard depth < 4, let raw = definitions[name] else { return nil }
        if raw.hasPrefix("@") {
            let target = String(raw.dropFirst()).lowercased()
            return resolveGTKColor(name: target, definitions: definitions, depth: depth + 1)
        }
        return RGBColor.parse(raw)
    }

    /// Strips CSS `/* ... */` block comments while preserving string literals.
    private static func stripCSSComments(_ text: String) -> String {
        var output = ""
        output.reserveCapacity(text.count)
        let chars = Array(text)
        var i = 0
        var inSingleQuote = false
        var inDoubleQuote = false

        while i < chars.count {
            let ch = chars[i]
            if !inSingleQuote && !inDoubleQuote && ch == "/" && i + 1 < chars.count && chars[i + 1] == "*" {
                // Skip until matching `*/` or EOF
                i += 2
                while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") {
                    i += 1
                }
                i = min(i + 2, chars.count)
                output.append(" ")
                continue
            }
            if ch == "'" && !inDoubleQuote {
                inSingleQuote.toggle()
            } else if ch == "\"" && !inSingleQuote {
                inDoubleQuote.toggle()
            }
            output.append(ch)
            i += 1
        }
        return output
    }

    // MARK: - alacritty.toml (TOML 1.0 Sectioned Palette)

    /// Parses an Alacritty TOML color theme (`alacritty.toml`) using a proper
    /// TOML section + key/value scanner.
    ///
    /// Lookup priority:
    /// 1. `[colors.accent].primary` or `[colors].accent` (explicit custom accent)
    /// 2. `[colors.normal].blue` (standard ANSI accent color across Omarchy themes)
    /// 3. `[colors.selection].background`
    /// 4. `[colors.bright].blue`
    /// 5. `[colors.cursor].cursor`
    public static func parseAlacrittyToml(_ contents: String) -> RGBColor? {
        let sections = scanTOMLKeyValues(contents)
        let candidates: [(section: String, key: String)] = [
            ("colors.accent", "primary"),
            ("colors", "accent"),
            ("colors.normal", "blue"),
            ("colors.selection", "background"),
            ("colors.bright", "blue"),
            ("colors.cursor", "cursor"),
        ]
        for (section, key) in candidates {
            if let raw = sections[section]?[key], let color = RGBColor.parse(raw) {
                return color
            }
        }
        return nil
    }

    // MARK: - Minimal Spec-Compliant TOML Key/Value Scanner

    /// Scans TOML 1.0 `[table]` headers and `key = value` pairs into
    /// `[lowercaseSection: [lowercaseKey: rawValue]]`.
    ///
    /// Respects quoted strings so `#` inside `"#7aa2f7"` or `'#7aa2f7'` is never
    /// mistakenly treated as a TOML comment delimiter (TOML 1.0 §Comment / §String).
    private static func scanTOMLKeyValues(_ contents: String) -> [String: [String: String]] {
        var result: [String: [String: String]] = [:]
        var currentSection = ""

        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let line = stripHashComment(rawLine)
            guard !line.isEmpty else { continue }

            // Table header: `[colors.normal]` (ignore array-of-tables `[[...]]`)
            if line.hasPrefix("[") && line.hasSuffix("]") && !line.hasPrefix("[[") {
                let header = RGBColor.trimASCIIWhitespace(line.dropFirst().dropLast())
                currentSection = normalizeTOMLTablePath(header)
                continue
            }

            // Key = Value assignment (first `=` outside quotes)
            guard let eqIdx = findUnquotedChar("=", in: line) else { continue }
            let rawKey = RGBColor.trimASCIIWhitespace(line[..<eqIdx])
            let rawVal = RGBColor.trimASCIIWhitespace(line[line.index(after: eqIdx)...])
            guard !rawKey.isEmpty, !rawVal.isEmpty else { continue }

            let key = unquoteTOMLKey(rawKey).lowercased()
            guard !key.isEmpty else { continue }

            // Handle dotted keys like `colors.normal.blue = '#7aa2f7'` by splitting the
            // prefix into the effective section path per TOML 1.0 §Keys.
            if key.contains(".") && !rawKey.hasPrefix("\"") && !rawKey.hasPrefix("'") {
                let segments = key.split(separator: ".").map(String.init)
                if let leaf = segments.last {
                    let prefix = segments.dropLast().joined(separator: ".")
                    let effectiveSection = currentSection.isEmpty ? prefix : "\(currentSection).\(prefix)"
                    result[effectiveSection, default: [:]][leaf] = String(rawVal)
                    continue
                }
            }

            result[currentSection, default: [:]][key] = String(rawVal)
        }
        return result
    }

    /// Normalizes a TOML table path such as `colors . "normal"` to `"colors.normal"`.
    private static func normalizeTOMLTablePath(_ header: Substring) -> String {
        header
            .split(separator: ".")
            .map { unquoteTOMLKey(RGBColor.trimASCIIWhitespace($0)).lowercased() }
            .filter { !$0.isEmpty }
            .joined(separator: ".")
    }

    /// Removes surrounding single or double quotes from a TOML key segment.
    private static func unquoteTOMLKey(_ key: Substring) -> String {
        if key.count >= 2 &&
           ((key.first == "\"" && key.last == "\"") || (key.first == "'" && key.last == "'")) {
            return String(key.dropFirst().dropLast())
        }
        return String(key)
    }

    /// Strips a `# ...` comment from a line while preserving `#` inside single-
    /// or double-quoted strings (essential for `#RRGGBB` color literals in TOML).
    private static func stripHashComment(_ line: Substring) -> Substring {
        var inSingleQuote = false
        var inDoubleQuote = false
        var escaped = false
        var idx = line.startIndex

        while idx < line.endIndex {
            let ch = line[idx]
            if escaped {
                escaped = false
            } else if ch == "\\" && inDoubleQuote {
                escaped = true
            } else if ch == "'" && !inDoubleQuote {
                inSingleQuote.toggle()
            } else if ch == "\"" && !inSingleQuote {
                inDoubleQuote.toggle()
            } else if ch == "#" && !inSingleQuote && !inDoubleQuote {
                return RGBColor.trimASCIIWhitespace(line[..<idx])
            }
            idx = line.index(after: idx)
        }
        return RGBColor.trimASCIIWhitespace(line)
    }

    /// Finds the first occurrence of `target` outside single/double quotes.
    private static func findUnquotedChar(_ target: Character, in slice: Substring) -> Substring.Index? {
        var inSingleQuote = false
        var inDoubleQuote = false
        var escaped = false
        var idx = slice.startIndex

        while idx < slice.endIndex {
            let ch = slice[idx]
            if escaped {
                escaped = false
            } else if ch == "\\" && inDoubleQuote {
                escaped = true
            } else if ch == "'" && !inDoubleQuote {
                inSingleQuote.toggle()
            } else if ch == "\"" && !inSingleQuote {
                inDoubleQuote.toggle()
            } else if ch == target && !inSingleQuote && !inDoubleQuote {
                return idx
            }
            idx = slice.index(after: idx)
        }
        return nil
    }

    /// Derives a friendly display name from the resolved symlink target of the
    /// Omarchy theme directory (e.g. `.../themes/tokyo-night` -> `"Tokyo Night"`).
    private static func deriveThemeDisplayName(from themeDirectory: URL) -> String? {
        let resolved = themeDirectory.resolvingSymlinksInPath()
        let rawName = resolved.lastPathComponent
        let lower = rawName.lowercased()
        // Ignore generic folder names like "theme" when the directory is not a named theme.
        guard !rawName.isEmpty, lower != "theme", lower != "current" else {
            return nil
        }
        let words = rawName
            .split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == " " })
            .map { segment -> String in
                guard let first = segment.first else { return "" }
                return first.uppercased() + segment.dropFirst().lowercased()
            }
            .filter { !$0.isEmpty }
        return words.isEmpty ? nil : words.joined(separator: " ")
    }
}
