// OmarchyThemeAccentTests.swift
// AfterTalkClientTests
//
// Unit tests for the regex-free Omarchy Linux theme accent parser
// (colors.toml, hyprland.conf, waybar.css, alacritty.toml), RGBColor syntax
// handling, Platinum 5-step accent ramp synthesis, and directory loading.

import Foundation
import Testing
@testable import AfterTalkClient

@Suite("Omarchy Theme Accent Parser & Platinum Ramp Synthesis")
struct OmarchyThemeAccentTests {
    @Test("RGBColor parses CSS hex, 0x hex, Hyprland rgb/rgba, and CSS rgb/rgba formats")
    func rgbColorValidFormats() {
        #expect(RGBColor.parse("#7aa2f7") == RGBColor(red: 0x7A, green: 0xA2, blue: 0xF7))
        #expect(RGBColor.parse("  \"#7AA2F7\"  ") == RGBColor(red: 0x7A, green: 0xA2, blue: 0xF7))
        #expect(RGBColor.parse("'#89b4faee'") == RGBColor(red: 0x89, green: 0xB4, blue: 0xFA))
        #expect(RGBColor.parse("#36c") == RGBColor(red: 0x33, green: 0x66, blue: 0xCC))
        #expect(RGBColor.parse("0x7aa2f7") == RGBColor(red: 0x7A, green: 0xA2, blue: 0xF7))
        #expect(RGBColor.parse("0X458588") == RGBColor(red: 0x45, green: 0x85, blue: 0x88))
        #expect(RGBColor.parse("rgb(7aa2f7)") == RGBColor(red: 0x7A, green: 0xA2, blue: 0xF7))
        #expect(RGBColor.parse("rgba(33ccffee)") == RGBColor(red: 0x33, green: 0xCC, blue: 0xFF))
        #expect(RGBColor.parse("rgb(122, 162, 247)") == RGBColor(red: 122, green: 162, blue: 247))
        #expect(RGBColor.parse("rgba(122, 162, 247, 0.85)") == RGBColor(red: 122, green: 162, blue: 247))
        #expect(RGBColor.parse("rgba(122, 162, 247, 80%)") == RGBColor(red: 122, green: 162, blue: 247))
        #expect(RGBColor(red: 0x7A, green: 0xA2, blue: 0xF7).hexString == "#7AA2F7")
    }

    @Test("RGBColor rejects malformed, truncated, out-of-range, and garbage inputs")
    func rgbColorMalformedInputs() {
        let invalidInputs = [
            "",
            "   ",
            "#",
            "#12",
            "#1234",
            "#12345",
            "#1234567",
            "#123456789",
            "#gggggg",
            "#7aa2f7zz",
            "0x123",
            "0xZZZZZZ",
            "rgb()",
            "rgb(7aa2f7ee)",          // 8 hex digits in rgb() instead of rgba()
            "rgba(7aa2f7)",           // 6 hex digits in rgba() instead of 8
            "rgb(256, 0, 0)",         // > 255
            "rgb(-1, 10, 20)",        // negative channel
            "rgb(10, 20)",            // missing channel
            "rgba(10, 20, 30)",       // missing alpha
            "rgba(10, 20, 30, 1.5)",  // alpha > 1.0
            "rgba(10, 20, 30, 150%)", // alpha > 100%
            "rgba(10, 20, 30, nope)", // non-numeric alpha
            "#7aa2f7 trailing",
            "hsl(210, 50%, 50%)",
            "not-a-color",
        ]
        for raw in invalidInputs {
            #expect(RGBColor.parse(raw) == nil, "Expected nil for malformed color: \(raw)")
        }
    }

    @Test("parseColorsToml parses Omarchy colors.toml with comments, quotes, and priority fallback")
    func parseColorsToml() {
        let tokyoNight = """
        # Omarchy Tokyo Night palette
        accent = "#7aa2f7" # inline comment after quoted hex
        cursor = "#c0caf5"
        foreground = "#c0caf5"
        background = "#1a1b26"
        selection_background = "#33467c"
        color4 = "#7aa2f7"
        """
        #expect(OmarchyThemeParser.parseColorsToml(tokyoNight) == RGBColor(red: 0x7A, green: 0xA2, blue: 0xF7))

        // Falls back to selection_background / color4 when accent is missing or malformed
        let fallback = """
        accent = "invalid"
        color4 = '#89b4fa'
        """
        #expect(OmarchyThemeParser.parseColorsToml(fallback) == RGBColor(red: 0x89, green: 0xB4, blue: 0xFA))

        // Empty / malformed TOML returns nil cleanly
        #expect(OmarchyThemeParser.parseColorsToml("# only comments\nfoo = bar\n") == nil)
    }

    @Test("parseHyprlandConf extracts active border colors, gradients, and variable aliases")
    func parseHyprlandConf() {
        let directGradient = """
        general {
            col.active_border = rgba(7aa2f7ee) rgba(bb9af7ee) 45deg # Tokyo Night gradient
            col.inactive_border = rgba(595959aa)
        }
        """
        #expect(OmarchyThemeParser.parseHyprlandConf(directGradient) == RGBColor(red: 0x7A, green: 0xA2, blue: 0xF7))

        let withVariable = """
        $activeBorderColor = rgb(88c0d0)
        general {
            col.active_border = $activeBorderColor
        }
        """
        #expect(OmarchyThemeParser.parseHyprlandConf(withVariable) == RGBColor(red: 0x88, green: 0xC0, blue: 0xD0))

        let variableOnly = """
        $activeBorderColor = rgba(33ccffee) rgba(00ff99ee) 45deg
        """
        #expect(OmarchyThemeParser.parseHyprlandConf(variableOnly) == RGBColor(red: 0x33, green: 0xCC, blue: 0xFF))

        // Guard against cyclic variable references
        let cyclic = """
        $a = $b
        $b = $a
        col.active_border = $a
        """
        #expect(OmarchyThemeParser.parseHyprlandConf(cyclic) == nil)
    }

    @Test("parseWaybarCSS handles @define-color directives, aliases, and multiline CSS comments")
    func parseWaybarCSS() {
        let css = """
        /* Omarchy Catppuccin Mocha
           @define-color accent #ff0000; (inside comment — must be ignored!)
        */
        @define-color foreground #cdd6f4;
        @define-color background #1e1e2e;
        @define-color blue #89b4fa;
        @define-color accent @blue;

        window#waybar {
            background-color: @background;
            color: @foreground;
        }
        """
        #expect(OmarchyThemeParser.parseWaybarCSS(css) == RGBColor(red: 0x89, green: 0xB4, blue: 0xFA))

        // Priority fallback to @define-color primary / border when accent is absent
        let fallbackCSS = """
        @define-color border rgb(167, 192, 128);
        """
        #expect(OmarchyThemeParser.parseWaybarCSS(fallbackCSS) == RGBColor(red: 167, green: 192, blue: 128))

        // Guard against cyclic @define-color aliases
        let cyclicCSS = """
        @define-color accent @primary;
        @define-color primary @accent;
        """
        #expect(OmarchyThemeParser.parseWaybarCSS(cyclicCSS) == nil)
    }

    @Test("parseAlacrittyToml reads sectioned and dotted TOML color keys including 0x hex")
    func parseAlacrittyToml() {
        let gruvbox = """
        [colors.primary]
        background = '#282828'
        foreground = '#ebdbb2'

        [colors.normal]
        black   = '#282828'
        red     = '#cc241d'
        green   = '#98971a'
        yellow  = '#d79921'
        blue    = '#458588'
        magenta = '#b16286'
        cyan    = '#689d6a'
        white   = '#a89984'
        """
        #expect(OmarchyThemeParser.parseAlacrittyToml(gruvbox) == RGBColor(red: 0x45, green: 0x85, blue: 0x88))

        // Legacy 0x hex + dotted key syntax + selection fallback
        let dotted = """
        colors.selection.background = "0x33467c"
        """
        #expect(OmarchyThemeParser.parseAlacrittyToml(dotted) == RGBColor(red: 0x33, green: 0x46, blue: 0x7C))
    }

    @Test("loadAccent follows deterministic file priority and resolves symlink theme name")
    func loadAccentFromThemeDirectory() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("aftertalk-omarchy-\(UUID().uuidString)", isDirectory: true)
        let themesDir = root.appendingPathComponent("themes/tokyo-night", isDirectory: true)
        let currentDir = root.appendingPathComponent("current", isDirectory: true)
        let themeLink = currentDir.appendingPathComponent("theme", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        try fm.createDirectory(at: themesDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: currentDir, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: themeLink, withDestinationURL: themesDir)

        // 1. Only alacritty.toml present
        try "[colors.normal]\nblue = '#458588'\n".write(
            to: themesDir.appendingPathComponent("alacritty.toml"),
            atomically: true,
            encoding: .utf8
        )
        let fromAlacritty = OmarchyThemeParser.loadAccent(fromThemeDirectory: themeLink)
        #expect(fromAlacritty?.color == RGBColor(red: 0x45, green: 0x85, blue: 0x88))
        #expect(fromAlacritty?.source == .alacrittyToml)
        #expect(fromAlacritty?.themeName == "Tokyo Night")

        // 2. Adding waybar.css takes priority over alacritty.toml
        try "@define-color accent #89b4fa;\n".write(
            to: themesDir.appendingPathComponent("waybar.css"),
            atomically: true,
            encoding: .utf8
        )
        let fromWaybar = OmarchyThemeParser.loadAccent(fromThemeDirectory: themeLink)
        #expect(fromWaybar?.color == RGBColor(red: 0x89, green: 0xB4, blue: 0xFA))
        #expect(fromWaybar?.source == .waybarCSS)

        // 3. Adding hyprland.conf takes priority over waybar.css
        try "col.active_border = rgba(33ccffee)\n".write(
            to: themesDir.appendingPathComponent("hyprland.conf"),
            atomically: true,
            encoding: .utf8
        )
        let fromHyprland = OmarchyThemeParser.loadAccent(fromThemeDirectory: themeLink)
        #expect(fromHyprland?.color == RGBColor(red: 0x33, green: 0xCC, blue: 0xFF))
        #expect(fromHyprland?.source == .hyprlandConf)

        // 4. Adding malformed colors.toml falls back cleanly to hyprland.conf
        try "accent = not-valid\n".write(
            to: themesDir.appendingPathComponent("colors.toml"),
            atomically: true,
            encoding: .utf8
        )
        let fallbackToHypr = OmarchyThemeParser.loadAccent(fromThemeDirectory: themeLink)
        #expect(fallbackToHypr?.source == .hyprlandConf)

        // 5. Valid colors.toml wins top priority
        try "accent = \"#7aa2f7\"\n".write(
            to: themesDir.appendingPathComponent("colors.toml"),
            atomically: true,
            encoding: .utf8
        )
        let fromColorsToml = OmarchyThemeParser.loadAccent(fromThemeDirectory: themeLink)
        #expect(fromColorsToml?.color == RGBColor(red: 0x7A, green: 0xA2, blue: 0xF7))
        #expect(fromColorsToml?.source == .colorsToml)
        #expect(fromColorsToml?.summaryDescription == "Tokyo Night (#7AA2F7, from colors.toml)")

        // 6. Missing directory returns nil
        let missing = root.appendingPathComponent("does-not-exist", isDirectory: true)
        #expect(OmarchyThemeParser.loadAccent(fromThemeDirectory: missing) == nil)
    }

    @Test("defaultThemeDirectory respects XDG_CONFIG_HOME and falls back to ~/.config")
    func defaultThemeDirectoryResolution() {
        let defaultURL = OmarchyThemeParser.defaultThemeDirectory(homeDirectory: "/home/eric")
        #expect(defaultURL.path == "/home/eric/.config/omarchy/current/theme")

        let xdgURL = OmarchyThemeParser.defaultThemeDirectory(
            homeDirectory: "/home/eric",
            xdgConfigHome: "/custom/config"
        )
        #expect(xdgURL.path == "/custom/config/omarchy/current/theme")
    }

    @Test("PlatinumAccentRamp synthesizes monotonic Appearance Manager ramps for chromatic and grayscale accents")
    func platinumRampSynthesis() {
        func perceivedLuminance(_ c: RGBColor) -> Double {
            0.2126 * Double(c.red) + 0.7152 * Double(c.green) + 0.0722 * Double(c.blue)
        }

        // Chromatic Tokyo Night blue
        let blueRamp = PlatinumAccentRamp.synthesized(from: RGBColor(red: 0x7A, green: 0xA2, blue: 0xF7))
        #expect(perceivedLuminance(blueRamp.c1) > perceivedLuminance(blueRamp.c0))
        #expect(perceivedLuminance(blueRamp.c0) > perceivedLuminance(blueRamp.c2))
        #expect(perceivedLuminance(blueRamp.c2) > perceivedLuminance(blueRamp.c3))
        #expect(perceivedLuminance(blueRamp.c3) > perceivedLuminance(blueRamp.c4))
        // c4 must stay dark enough for crisp white highlight text
        #expect(perceivedLuminance(blueRamp.c4) < 110.0)
        // Blue hue preserved (blue channel dominant across the ramp)
        #expect(blueRamp.c0.blue > blueRamp.c0.red)
        #expect(blueRamp.c4.blue > blueRamp.c4.red)

        // Monochrome / graphite accent stays strictly neutral gray
        let grayRamp = PlatinumAccentRamp.synthesized(from: RGBColor(red: 0x80, green: 0x80, blue: 0x80))
        #expect(grayRamp.c0.red == grayRamp.c0.green && grayRamp.c0.green == grayRamp.c0.blue)
        #expect(grayRamp.c4.red == grayRamp.c4.green && grayRamp.c4.green == grayRamp.c4.blue)
        #expect(grayRamp.c1.red > grayRamp.c0.red)
        #expect(grayRamp.c0.red > grayRamp.c4.red)
    }
}
