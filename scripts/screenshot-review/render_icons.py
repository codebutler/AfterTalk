#!/usr/bin/env python3
"""Render paired Light & Dark Platinum 2x Retina Icon Inspection Plates.

Covers 100% of `Sources/AfterTalkGUI/Resources/Icons/` plus AppIcon exports,
Linux hicolor icons, favicon, website SVGs, and runtime Platinum transforms
(`openFolder32` ttOpen, `kTransformDisabled`, status LEDs & pixel badge).

Requires Pillow (`pip install pillow` or `uv run --with pillow python3 ...`).
Gracefully skips with a clear message if Pillow is not installed.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable, Optional

try:
    from PIL import Image, ImageDraw, ImageFont
except ImportError:
    print(
        "WARNING: Pillow is not installed — skipping Icons plate rendering.\n"
        "         Install with `python3 -m pip install pillow` or install `uv` "
        "so `generate-screenshot-review.sh` can run `uv run --with pillow`.",
        file=sys.stderr,
    )
    sys.exit(0)


# ---------------------------------------------------------------------------
# Theme palettes (Light & Dark Classic Mac OS 9 Platinum)
# ---------------------------------------------------------------------------

THEMES = {
    "light": {
        "name": "LIGHT PLATINUM (#DDDDDD)",
        "bg": (0xDD, 0xDD, 0xDD, 0xFF),
        "header_bg": (0xEA, 0xEA, 0xEA, 0xFF),
        "card_bg": (0xE9, 0xE9, 0xE9, 0xFF),
        "well_bg": (0xDD, 0xDD, 0xDD, 0xFF),
        "border_outer": (0x9A, 0x9A, 0x9A, 0xFF),
        "border_inner": (0xFF, 0xFF, 0xFF, 0xFF),
        "well_border": (0xBF, 0xBF, 0xBF, 0xFF),
        "divider": (0xBC, 0xBC, 0xBC, 0xFF),
        "title": (0x14, 0x14, 0x18, 0xFF),
        "subtitle": (0x50, 0x52, 0x5B, 0xFF),
        "label": (0x18, 0x18, 0x1D, 0xFF),
        "meta": (0x56, 0x58, 0x62, 0xFF),
        "scale_tag": (0x62, 0x65, 0x70, 0xFF),
        "svg_fg": "#111111",
    },
    "dark": {
        "name": "DARK PLATINUM (#2B2E36)",
        "bg": (0x2B, 0x2E, 0x36, 0xFF),
        "header_bg": (0x34, 0x38, 0x43, 0xFF),
        "card_bg": (0x32, 0x36, 0x40, 0xFF),
        "well_bg": (0x25, 0x28, 0x30, 0xFF),
        "border_outer": (0x17, 0x19, 0x1F, 0xFF),
        "border_inner": (0x45, 0x4A, 0x58, 0xFF),
        "well_border": (0x1E, 0x21, 0x28, 0xFF),
        "divider": (0x3C, 0x41, 0x4E, 0xFF),
        "title": (0xF2, 0xF4, 0xFA, 0xFF),
        "subtitle": (0xA3, 0xAB, 0xBC, 0xFF),
        "label": (0xEC, 0xEF, 0xF6, 0xFF),
        "meta": (0x9B, 0xA3, 0xB5, 0xFF),
        "scale_tag": (0x85, 0x8E, 0xA2, 0xFF),
        "svg_fg": "#F0F2F8",
    },
}


# ---------------------------------------------------------------------------
# Font helpers
# ---------------------------------------------------------------------------

def _find_font(candidates: list[str], size: int) -> ImageFont.FreeTypeFont | ImageFont.ImageFont:
    for path in candidates:
        if os.path.exists(path):
            try:
                return ImageFont.truetype(path, size=size)
            except OSError:
                continue
    return ImageFont.load_default()


def load_fonts(repo_root: Path) -> dict[str, ImageFont.FreeTypeFont | ImageFont.ImageFont]:
    sans_regular = [
        "/System/Library/Fonts/SFNS.ttf",
        "/System/Library/Fonts/Helvetica.ttc",
        "/System/Library/Fonts/Supplemental/Arial.ttf",
        "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
        "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf",
        str(repo_root / "Sources/AfterTalkGUI/Resources/Fonts/Geneva.ttf"),
    ]
    sans_bold = [
        "/System/Library/Fonts/SFNS.ttf",
        "/System/Library/Fonts/Supplemental/Arial Bold.ttf",
        "/System/Library/Fonts/Helvetica.ttc",
        "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
        "/usr/share/fonts/truetype/liberation/LiberationSans-Bold.ttf",
        str(repo_root / "Sources/AfterTalkGUI/Resources/Fonts/Charcoal.ttf"),
    ]
    mono_bold = [
        "/System/Library/Fonts/SFNSMono.ttf",
        "/System/Library/Fonts/Menlo.ttc",
        "/System/Library/Fonts/Monaco.ttf",
        "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf",
        "/usr/share/fonts/truetype/liberation/LiberationMono-Bold.ttf",
    ]
    mono_regular = [
        "/System/Library/Fonts/SFNSMono.ttf",
        "/System/Library/Fonts/Menlo.ttc",
        "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
        "/usr/share/fonts/truetype/liberation/LiberationMono-Regular.ttf",
    ]
    return {
        "title": _find_font(sans_bold, 34),
        "subtitle": _find_font(sans_regular, 18),
        "label": _find_font(mono_bold, 17),
        "meta": _find_font(sans_regular, 14),
        "scale": _find_font(mono_regular, 13),
    }


# ---------------------------------------------------------------------------
# Runtime icon transforms & SVG rasterization
# ---------------------------------------------------------------------------

def tint_template_icon(img: Image.Image, dark: bool) -> Image.Image:
    """Tint a monochrome NSImage template icon (e.g. menubar_36.png) for Light/Dark chrome."""
    rgba = img.convert("RGBA")
    r, g, b = (0xF2, 0xF4, 0xFA) if dark else (0x14, 0x14, 0x18)
    out = Image.new("RGBA", rgba.size, (0, 0, 0, 0))
    px_in = rgba.load()
    px_out = out.load()
    for y in range(rgba.height):
        for x in range(rgba.width):
            a = px_in[x, y][3]
            if a > 0:
                px_out[x, y] = (r, g, b, a)
    return out


def apply_tt_open_transform(img: Image.Image) -> Image.Image:
    """Replicate SystemIconTextures.applyTransform(..., .open) (CLUT -20233 silhouette)."""
    rgba = img.convert("RGBA")
    w, h = rgba.size
    src = rgba.load()
    out = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    dst = out.load()

    dark_col = (0x33, 0x33, 0x99, 0xFF)
    light_col = (0xCC, 0xCC, 0xFF, 0xFF)

    opaque = [[src[x, y][3] > 0 for x in range(w)] for y in range(h)]
    for y in range(h):
        for x in range(w):
            if not opaque[y][x]:
                continue
            dst[x, y] = dark_col if (x + y) % 2 == 0 else light_col

    # 1px black outline on pixels adjacent to transparent or canvas edge
    for y in range(h):
        for x in range(w):
            if not opaque[y][x]:
                continue
            is_edge = False
            for nx, ny in ((x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)):
                if nx < 0 or nx >= w or ny < 0 or ny >= h or not opaque[ny][nx]:
                    is_edge = True
                    break
            if is_edge:
                dst[x, y] = (0, 0, 0, 0xFF)
    return out


def apply_checkerboard_disabled(img: Image.Image) -> Image.Image:
    """Replicate SystemIconTextures.applyCheckerboardDisabledMask (kTransformDisabled)."""
    rgba = img.convert("RGBA").copy()
    px = rgba.load()
    for y in range(rgba.height):
        for x in range(rgba.width):
            if ((x + y) & 1) == 1:
                px[x, y] = (0, 0, 0, 0)
    return rgba


def build_leds_and_badge_sprite() -> Image.Image:
    """Render a 32x32 specimen of Platinum 7x7 status LEDs + 3x5px numeric badge ('12')."""
    img = Image.new("RGBA", (32, 32), (0, 0, 0, 0))
    px = img.load()

    def draw_led(cx: int, cy: int, fill: tuple[int, int, int], hi: tuple[int, int, int], rim: tuple[int, int, int]) -> None:
        # 7x7 classic circular pixel LED
        pattern = [
            "..XXX..",
            ".XFFFX.",
            "XFHFFFX",
            "XFFFFFX",
            "XFFFFFX",
            ".XFFFX.",
            "..XXX..",
        ]
        for dy, row in enumerate(pattern):
            for dx, ch in enumerate(row):
                if ch == ".":
                    continue
                x, y = cx + dx, cy + dy
                if 0 <= x < 32 and 0 <= y < 32:
                    if ch == "X":
                        px[x, y] = (*rim, 255)
                    elif ch == "H":
                        px[x, y] = (*hi, 255)
                    else:
                        px[x, y] = (*fill, 255)

    # Four 7x7 LEDs: Running, Starting, Error, Idle
    draw_led(1, 5, (0x38, 0xC9, 0x76), (0xB6, 0xF7, 0xD0), (0x1B, 0x5E, 0x35))
    draw_led(9, 5, (0xF5, 0x9E, 0x0B), (0xFD, 0xE6, 0x8A), (0x78, 0x47, 0x06))
    draw_led(17, 5, (0xEF, 0x44, 0x44), (0xFC, 0xA5, 0xA5), (0x7F, 0x1D, 0x1D))
    draw_led(25, 5, (0x9A, 0x9D, 0xA8), (0xDC, 0xDF, 0xE8), (0x4D, 0x50, 0x5C))

    # Crisp red pixel badge box reading "12" (3x5 bitmap font)
    bx, by, bw, bh = 9, 17, 14, 11
    for y in range(by, by + bh):
        for x in range(bx, bx + bw):
            is_border = x == bx or x == bx + bw - 1 or y == by or y == by + bh - 1
            if is_border:
                px[x, y] = (0x18, 0x18, 0x18, 255)
            else:
                px[x, y] = (0xCC, 0x22, 0x22, 255)

    digits = {
        "1": [".X.", "XX.", ".X.", ".X.", "XXX"],
        "2": ["XXX", "..X", "XXX", "X..", "XXX"],
    }
    for idx, ch in enumerate("12"):
        ox = bx + 3 + idx * 5
        oy = by + 3
        for dy, row in enumerate(digits[ch]):
            for dx, bit in enumerate(row):
                if bit == "X":
                    px[ox + dx, oy + dy] = (0xFF, 0xFF, 0xFF, 255)
    return img


def rasterize_svg(svg_path: Path, size: int, fg_hex: str, force_dark_media: bool = False) -> Optional[Image.Image]:
    """Rasterize an SVG using rsvg-convert if available."""
    rsvg = shutil.which("rsvg-convert")
    if not rsvg or not svg_path.exists():
        return None
    svg_text = svg_path.read_text(encoding="utf-8")
    # Replace currentColor with target foreground
    svg_text = svg_text.replace("currentColor", fg_hex)
    # Handle favicon.svg prefers-color-scheme media query explicitly
    if force_dark_media and ".fg { fill: #111111; }" in svg_text:
        svg_text = svg_text.replace(".fg { fill: #111111; }", ".fg { fill: #ffffff; }")
    with tempfile.TemporaryDirectory() as td:
        tmp_svg = Path(td) / "in.svg"
        tmp_png = Path(td) / "out.png"
        tmp_svg.write_text(svg_text, encoding="utf-8")
        proc = subprocess.run(
            [rsvg, "-w", str(size), "-h", str(size), str(tmp_svg), "-o", str(tmp_png)],
            capture_output=True,
        )
        if proc.returncode == 0 and tmp_png.exists():
            return Image.open(tmp_png).convert("RGBA")
    return None


def build_website_svgs_composite(repo_root: Path, theme: str) -> Image.Image:
    """Render the 4 website UI SVGs in a crisp 2x2 grid."""
    fg = THEMES[theme]["svg_fg"]
    svg_dir = repo_root / "website/src/assets/icons"
    names = ["check.svg", "chevron-right.svg", "close.svg", "copy.svg"]
    canvas = Image.new("RGBA", (136, 136), (0, 0, 0, 0))
    cell = 52
    positions = [(12, 12), (72, 12), (12, 72), (72, 72)]
    for name, (x, y) in zip(names, positions):
        p = svg_dir / name
        im = rasterize_svg(p, cell, fg)
        if im is not None:
            canvas.alpha_composite(im, (x, y))
        else:
            # Minimal fallback box if rsvg-convert is unavailable
            d = ImageDraw.Draw(canvas)
            d.rectangle([x + 6, y + 6, x + cell - 6, y + cell - 6], outline=fg, width=2)
    return canvas


# ---------------------------------------------------------------------------
# Plate definition structures
# ---------------------------------------------------------------------------

@dataclass
class IconItem:
    label: str
    meta1: str
    meta2: str = ""
    light_path: Optional[str] = None
    dark_path: Optional[str] = None
    mode: str = "sprite"  # "sprite" (1x + zoomed) | "large" (centered 136px)
    zoom: Optional[int] = None
    template: bool = False
    builder: Optional[Callable[[Path, str], Optional[Image.Image]]] = None
    covered_icons: list[str] = field(default_factory=list)


@dataclass
class PlateSpec:
    slug: str
    title: str
    subtitle: str
    cols: int
    sources: list[str]
    items: list[IconItem]


def build_plates(repo_root: Path) -> list[PlateSpec]:
    icons_rel = "Sources/AfterTalkGUI/Resources/Icons"

    def sprite(
        filename: str,
        meta1: str,
        meta2: str = "",
        *,
        dark_filename: Optional[str] = None,
        zoom: Optional[int] = None,
        template: bool = False,
        label: Optional[str] = None,
    ) -> IconItem:
        lp = f"{icons_rel}/{filename}"
        dp = f"{icons_rel}/{dark_filename}" if dark_filename else lp
        covered = [filename] + ([dark_filename] if dark_filename else [])
        return IconItem(
            label=label or filename,
            meta1=meta1,
            meta2=meta2,
            light_path=lp,
            dark_path=dp,
            mode="sprite",
            zoom=zoom,
            template=template,
            covered_icons=covered,
        )

    def large(
        label: str,
        light_path: str,
        meta1: str,
        meta2: str = "",
        *,
        dark_path: Optional[str] = None,
        covered_icons: Optional[list[str]] = None,
    ) -> IconItem:
        return IconItem(
            label=label,
            meta1=meta1,
            meta2=meta2,
            light_path=light_path,
            dark_path=dark_path or light_path,
            mode="large",
            covered_icons=covered_icons or [],
        )

    def load_favicon(root: Path, theme: str) -> Optional[Image.Image]:
        svg = root / "website/public/favicon.svg"
        im = rasterize_svg(svg, 136, THEMES[theme]["svg_fg"], force_dark_media=(theme == "dark"))
        if im is not None:
            return im
        fallback = root / f"{icons_rel}/menubar_36.png"
        if fallback.exists():
            return tint_template_icon(Image.open(fallback), dark=(theme == "dark")).resize((136, 136), Image.Resampling.NEAREST)
        return None

    def load_open_folder(root: Path, _theme: str) -> Optional[Image.Image]:
        p = root / f"{icons_rel}/folder_32.png"
        return apply_tt_open_transform(Image.open(p)) if p.exists() else None

    def load_disabled_service(root: Path, _theme: str) -> Optional[Image.Image]:
        p = root / f"{icons_rel}/appleShare_32.png"
        return apply_checkerboard_disabled(Image.open(p)) if p.exists() else None

    plates: list[PlateSpec] = [
        PlateSpec(
            slug="icons-app-and-branding",
            title="Icons — App, Menu Bar, Favicon & Cross-Platform Branding",
            subtitle="AppIcon.icon exports (Light & Dark), menu bar template, favicon, Linux hicolor & website SVGs",
            cols=4,
            sources=[
                "Sources/AfterTalkGUI/Resources/AppIcon.icon/icon.json",
                "Sources/AfterTalkGUI/Resources/Icons/menubar_36.png",
                "website/public/favicon.svg",
                "packaging/arch/icons/hicolor/512x512/apps/aftertalk.png",
            ],
            items=[
                large("aftertalk_128.png", f"{icons_rel}/aftertalk_128.png", "256x256, About & Setup (Light)", "256x256 @2x sRGB", covered_icons=["aftertalk_128.png"]),
                large("aftertalk_128_dark.png", f"{icons_rel}/aftertalk_128_dark.png", "256x256, About & Setup (Dark)", "256x256 @2x Dark Aqua", covered_icons=["aftertalk_128_dark.png"]),
                sprite("aftertalk_32.png", "64x64, In-App 32pt Brand (Light)", "64x64 @2x sRGB", zoom=2),
                sprite("aftertalk_32_dark.png", "64x64, In-App 32pt Brand (Dark)", "64x64 @2x Dark Aqua", zoom=2),
                sprite("menubar_36.png", "36x36, macOS Menu Bar (18pt @2x)", "NSImage.isTemplate = true", zoom=3, template=True),
                IconItem(label="favicon.svg", meta1="36x36 SVG, Website Adaptive Favicon", meta2="prefers-color-scheme", mode="large", builder=load_favicon),
                large("apple-touch-icon.png", "website/public/apple-touch-icon.png", "180x180, iOS / Web Touch Icon", "website/public/"),
                large("app-icon(-dark).png", "website/public/app-icon.png", "256x256, Website Brand Icon", "Light & Dark variants", dark_path="website/public/app-icon-dark.png"),
                large("aftertalk-icon(-dark).png", "docs/screenshots/aftertalk-icon.png", "256x256, GitHub README Icon", "docs/screenshots/", dark_path="docs/screenshots/aftertalk-icon-dark.png"),
                IconItem(label="icons/aftertalk_32.png", meta1="32x32, Website 32px Badge", meta2="website/public/icons/", light_path="website/public/icons/aftertalk_32.png", dark_path="website/public/icons/aftertalk_32.png", mode="sprite", zoom=3),
                large("hicolor 512x512", "packaging/arch/icons/hicolor/512x512/apps/aftertalk.png", "512x512, Linux Desktop Icon", "packaging/arch/icons/"),
                large("hicolor 256x256", "packaging/arch/icons/hicolor/256x256/apps/aftertalk.png", "256x256, Linux Desktop Icon", "packaging/arch/icons/"),
                large("hicolor 128x128", "packaging/arch/icons/hicolor/128x128/apps/aftertalk.png", "128x128, Linux Desktop Icon", "packaging/arch/icons/"),
                IconItem(label="hicolor 32x32", meta1="32x32, Linux Desktop Icon", meta2="packaging/arch/icons/", light_path="packaging/arch/icons/hicolor/32x32/apps/aftertalk.png", dark_path="packaging/arch/icons/hicolor/32x32/apps/aftertalk.png", mode="sprite", zoom=3),
                IconItem(label="hicolor 16x16", meta1="16x16, Linux Small Icon", meta2="packaging/arch/icons/", light_path="packaging/arch/icons/hicolor/16x16/apps/aftertalk.png", dark_path="packaging/arch/icons/hicolor/16x16/apps/aftertalk.png", mode="sprite", zoom=4),
                IconItem(label="website UI SVGs (4)", meta1="SVG, check, chevron, close, copy", meta2="website/src/assets/icons/", mode="large", builder=build_website_svgs_composite),
            ],
        ),
        PlateSpec(
            slug="icons-toolbar-and-settings",
            title="Icons — Main Toolbar, Settings Sidebar & Services",
            subtitle="Floating toolbar actions, Settings tabs, service toggles, alerts & website AppleScript icon",
            cols=5,
            sources=[
                "Sources/AfterTalkGUI/Screens/ToolbarScreen.swift",
                "Sources/AfterTalkGUI/Screens/Settings/SettingsScreen.swift",
                "Sources/AfterTalkGUI/Rendering/SystemIconTextures.swift",
            ],
            items=[
                sprite("connect_32.png", "32x32, Toolbar, Connect... (Cmd+K)"),
                sprite("utilities_32.png", "32x32, Toolbar, Utilities"),
                sprite("controls_32.png", "32x32, Settings, Appearance"),
                sprite("controls_16.png", "16x16, Settings, Compact 16px"),
                sprite("tools_32.png", "32x32, AppleTalk Tools & Web"),
                sprite("tools_16.png", "16x16, AppleTalk Tools 16px"),
                sprite("monitor_32.png", "32x32, Activity & Helper Monitor"),
                sprite("monitor_16.png", "16x16, Monitor Rows 16px"),
                sprite("time_32.png", "32x32, TimeLord / SNTP Service"),
                sprite("time_16.png", "16x16, Time Service 16px"),
                sprite("chat_32.png", "32x32, Chat Room Service"),
                sprite("chat_16.png", "16x16, Chat Room 16px"),
                sprite("mcp_32.png", "32x32, MCP Server Service"),
                sprite("mcp_16.png", "16x16, MCP Service 16px"),
                sprite("proxy_32.png", "32x32, Retro HTTP/TLS Proxy"),
                sprite("proxy_16.png", "16x16, Retro Proxy 16px"),
                sprite("modem_32.png", "32x32, ARAP Dial-In Service"),
                sprite("modem_16.png", "16x16, Dial-In Service 16px"),
                sprite("stop_32.png", "32x32, kAlertStopIcon Alert"),
                sprite("stop_16.png", "16x16, Error Messages and Lists"),
                IconItem(label="appleScript_32.png", meta1="32x32, Website Compat Matrix", meta2="website/public/icons/", light_path="website/public/icons/appleScript_32.png", dark_path="website/public/icons/appleScript_32.png", mode="sprite", zoom=4),
            ],
        ),
        PlateSpec(
            slug="icons-macs-and-hardware",
            title="Icons — Vintage Macs, Apple IIgs, OS Fallbacks & Peers",
            subtitle="All 11 VintageHardwareIcon computer silhouettes, OS-era fallbacks, devices & P2P user icons",
            cols=5,
            sources=[
                "Sources/AfterTalkClient/VintageHardwareIconCatalog.swift",
                "Sources/AfterTalkGUI/Rendering/SystemIconTextures.swift",
            ],
            items=[
                sprite("macCompact_32.png", "32x32, Plus, SE, SE/30, Classic"),
                sprite("macCompact_16.png", "16x16, Plus, SE, SE/30, Classic"),
                sprite("macPizzaBox_32.png", "32x32, LC, Quadra 605, PM 6100"),
                sprite("macPizzaBox_16.png", "16x16, LC, Quadra 605, PM 6100"),
                sprite("macDesktop_32.png", "32x32, Mac II, IIci, PM 7500"),
                sprite("macDesktop_16.png", "16x16, Mac II, IIci, PM 7500"),
                sprite("macBeigeTower_32.png", "32x32, Quadra 800, PM 8500-9600"),
                sprite("macBeigeTower_16.png", "16x16, Quadra 800, PM 8500-9600"),
                sprite("macAllInOne_32.png", "32x32, Performa 575, Color Classic"),
                sprite("macAllInOne_16.png", "16x16, Performa 575, Color Classic"),
                sprite("macPowerBook_32.png", "32x32, PowerBook 100/500/G3/G4"),
                sprite("macPowerBook_16.png", "16x16, PowerBook 100/500/G3/G4"),
                sprite("macIMacG3_32.png", "32x32, iMac G3 (Bondi/Slot)"),
                sprite("macIMacG3_16.png", "16x16, iMac G3 (Bondi/Slot)"),
                sprite("macIBook_32.png", "32x32, iBook Clamshell / Snow"),
                sprite("macIBook_16.png", "16x16, iBook Clamshell / Snow"),
                sprite("macTowerG4_32.png", "32x32, PowerMac G3 B&W / G4 / G5"),
                sprite("macTowerG4_16.png", "16x16, PowerMac G3 B&W / G4 / G5"),
                sprite("macMiniG4_32.png", "32x32, Mac mini G4 / Intel"),
                sprite("macMiniG4_16.png", "16x16, Mac mini G4 / Intel"),
                sprite("appleIIgs_32.png", "32x32, Apple IIgs / GS/OS"),
                sprite("appleIIgs_16.png", "16x16, Apple IIgs / GS/OS"),
                sprite("macSystem6_32.png", "32x32, Fallback, System 6"),
                sprite("macSystem7_32.png", "32x32, Fallback, System 7"),
                sprite("macOS9_32.png", "32x32, Fallback, Mac OS 8/9"),
                sprite("devices_32.png", "32x32, Local Devices & Network"),
                sprite("devices_16.png", "16x16, Devices 16px"),
                sprite("peers_32.png", "32x32, P2P Peers Service"),
                sprite("peers_16.png", "16x16, P2P Peers 16px"),
                sprite("peer_32.png", "32x32, Single Peer Identity"),
                sprite("peer_16.png", "16x16, Peer Row / User 16px"),
            ],
        ),
        PlateSpec(
            slug="icons-printers-and-network",
            title="Icons — Printers, AppleTalk, Routing & Network Map Controls",
            subtitle="LaserWriter, ImageWriter, StyleWriter, Chooser, Router, MacIP, Game Lobby & Map toolbar sprites",
            cols=5,
            sources=[
                "Sources/AfterTalkGUI/Screens/NetworkMapView.swift",
                "Sources/AfterTalkGUI/Screens/ChooserScreen.swift",
                "Sources/AfterTalkGUI/Rendering/SystemIconTextures.swift",
            ],
            items=[
                sprite("laserWriter_32.png", "32x32, PostScript LaserWriter"),
                sprite("laserWriter_16.png", "16x16, LaserWriter 16px"),
                sprite("imageWriter_32.png", "32x32, ImageWriter II / LQ"),
                sprite("imageWriter_16.png", "16x16, ImageWriter 16px"),
                sprite("styleWriter_32.png", "32x32, StyleWriter / DeskWriter"),
                sprite("styleWriter_16.png", "16x16, StyleWriter 16px"),
                sprite("chooser_32.png", "32x32, Chooser Discovery"),
                sprite("chooser_16.png", "16x16, Chooser 16px"),
                sprite("appleTalk_32.png", "32x32, AppleTalk / LocalTalk"),
                sprite("appleTalk_16.png", "16x16, AppleTalk 16px"),
                sprite("router_32.png", "32x32, Seed Router / AURP"),
                sprite("router_16.png", "16x16, Router 16px"),
                sprite("macip_32.png", "32x32, MacIP Gateway"),
                sprite("macip_16.png", "16x16, MacIP 16px"),
                sprite("networkMap_32.png", "32x32, Network Map View"),
                sprite("gameLobby_16.png", "16x16, AppleTalk Game Lobby"),
                sprite("mapTopDown_16.png", "16x16, Map, Top-Down Layout", "Auto-selects _dark PNG", dark_filename="mapTopDown_16_dark.png", label="mapTopDown_16(_dark)"),
                sprite("mapLeftRight_16.png", "16x16, Map, Left-Right Layout", "Auto-selects _dark PNG", dark_filename="mapLeftRight_16_dark.png", label="mapLeftRight_16(_dark)"),
                sprite("mapZoomIn_16.png", "16x16, Map, Zoom In", "Auto-selects _dark PNG", dark_filename="mapZoomIn_16_dark.png", label="mapZoomIn_16(_dark)"),
                sprite("mapZoomOut_16.png", "16x16, Map, Zoom Out", "Auto-selects _dark PNG", dark_filename="mapZoomOut_16_dark.png", label="mapZoomOut_16(_dark)"),
                sprite("mapZoomFit_16.png", "16x16, Map, Zoom to Fit", "Auto-selects _dark PNG", dark_filename="mapZoomFit_16_dark.png", label="mapZoomFit_16(_dark)"),
            ],
        ),
        PlateSpec(
            slug="icons-finder-and-files",
            title="Icons — Finder, AppleShare, Volumes & Classic File Types",
            subtitle="File Sharing, AFP Volumes, Finder face, Folders, Documents, Applications, Extensions, DAs & Suitcases",
            cols=5,
            sources=[
                "Sources/AfterTalkGUI/Rendering/SystemIconTextures.swift",
                "Sources/AfterTalkGUI/Rendering/IconRenderer.swift",
            ],
            items=[
                sprite("appleShare_32.png", "32x32, AppleShare Service / AFP"),
                sprite("appleShare_16.png", "16x16, AppleShare 16px"),
                sprite("fileSharing_32.png", "32x32, File Sharing (AFP alias)", "Byte-identical to appleShare_32"),
                sprite("fileSharing_16.png", "16x16, File Sharing 16px", "Byte-identical to appleShare_16"),
                sprite("volume_32.png", "32x32, AFP Volume / NetBoot"),
                sprite("volume_16.png", "16x16, Volume Row 16px"),
                sprite("finder_32.png", "32x32, Finder & Classic Mac"),
                sprite("finder_16.png", "16x16, Finder 16px"),
                sprite("folder_32.png", "32x32, Finder Folder 32px"),
                sprite("folder_16.png", "16x16, Finder Folder 16px"),
                sprite("document_32.png", "32x32, Generic Document 32px"),
                sprite("document_16.png", "16x16, Generic Document 16px"),
                sprite("application_32.png", "32x32, APPL Application 32px"),
                sprite("application_16.png", "16x16, APPL Application 16px"),
                sprite("extension_32.png", "32x32, INIT System Extension"),
                sprite("extension_16.png", "16x16, INIT Extension 16px"),
                sprite("deskAccessory_32.png", "32x32, cdev / DFIL Desk Accessory"),
                sprite("deskAccessory_16.png", "16x16, Desk Accessory 16px"),
                sprite("suitcase_32.png", "32x32, FFIL / sfil Suitcase"),
                sprite("suitcase_16.png", "16x16, Suitcase 16px"),
            ],
        ),
        PlateSpec(
            slug="icons-remote-and-ui",
            title="Icons — Remote Control, ANA & Programmatic Platinum Glyphs",
            subtitle="Remote Control & ANA sprites, Caution PNGs, dynamic transforms & Canvas glyphs",
            cols=5,
            sources=[
                "Sources/AfterTalkGUI/Screens/RemoteControlCaptureControls.swift",
                "Sources/AfterTalkGUI/Screens/NetworkAssistantScreen.swift",
                "Sources/AfterTalkGUI/Screens/ServerNoticeBanner.swift",
                "Sources/AfterTalkGUI/Screens/UnpackSummaryBanner.swift",
                "Packages/SwiftImGui/Sources/SwiftImGui/Widgets/Buttons.swift",
            ],
            items=[
                sprite("remoteControl_32.png", "32x32, Remote Control 32px"),
                sprite("remoteControl_16.png", "16x16, Remote Control 16px"),
                sprite("remoteManagement_32.png", "32x32, Remote Management"),
                sprite("remoteManagement_16.png", "16x16, Remote Mgmt 16px"),
                sprite("remoteObserve_16.png", "16x16, Remote, Observe"),
                sprite("remoteControlCursor_16.png", "16x16, Remote, Control Cursor"),
                sprite("remoteCamera_16.png", "16x16, Remote, 1x Screenshot"),
                sprite("remoteRecord_16.png", "16x16, Remote, Record GIF"),
                sprite("remoteStop_16.png", "16x16, Remote, Stop Recording"),
                sprite("remoteKeys_16.png", "16x16, Remote, Send Keys"),
                sprite("remoteClipboard_16.png", "16x16, Remote, Clipboard Sync"),
                sprite("remoteFlashNote_16.png", "16x16, Remote, Flash Note"),
                sprite("remoteLock_16.png", "16x16, Remote, Screen Locked"),
                sprite("remoteUnlock_16.png", "16x16, Remote, Screen Unlocked"),
                sprite("remoteActions_16.png", "16x16, Remote, Actions Menu"),
                sprite("caution_32.png", "32x32, UnpackSummaryBanner", "kAlertCautionIcon 32px"),
                sprite("caution_16.png", "16x16, ServerNoticeBanner", "kAlertCautionIcon 16px"),
                IconItem(label="openFolder32 (ttOpen)", meta1="Runtime 32x32, Dynamic ttOpen Transform", meta2="CLUT -20233 silhouette", mode="sprite", zoom=4, builder=load_open_folder),
                IconItem(label="kTransformDisabled", meta1="Runtime 32x32, 50% Checkerboard Mask", meta2="Stopped toolbar services", mode="sprite", zoom=4, builder=load_disabled_service),
                IconItem(label="LEDs & Pixel Badge", meta1="7x7 & 3x5px, Buttons.swift Canvas", meta2="Run/Start/Err/Idle + badge", mode="sprite", zoom=4, builder=lambda _r, _t: build_leds_and_badge_sprite()),
            ],
        ),
    ]

    # Automatic 100% coverage guard: pick up any newly added icon in Resources/Icons/
    covered: set[str] = set()
    for plate in plates:
        for item in plate.items:
            covered.update(item.covered_icons)

    icons_dir = repo_root / icons_rel
    if icons_dir.is_dir():
        extra_files = sorted(p.name for p in icons_dir.glob("*.png") if p.name not in covered)
        if extra_files:
            extra_items = []
            for fname in extra_files:
                p = icons_dir / fname
                try:
                    with Image.open(p) as im:
                        w, h = im.size
                except OSError:
                    w, h = 32, 32
                mode = "large" if max(w, h) > 64 else "sprite"
                zoom = None if mode == "large" else (4 if max(w, h) <= 32 else 2)
                extra_items.append(
                    IconItem(
                        label=fname,
                        meta1=f"{w}x{h}, Newly added icon",
                        meta2=icons_rel + "/",
                        light_path=f"{icons_rel}/{fname}",
                        dark_path=f"{icons_rel}/{fname}",
                        mode=mode,
                        zoom=zoom,
                        covered_icons=[fname],
                    )
                )
            plates.append(
                PlateSpec(
                    slug="icons-additional",
                    title="Icons — Additional & Newly Added Assets",
                    subtitle="Auto-discovered icons in Sources/AfterTalkGUI/Resources/Icons/",
                    cols=5,
                    sources=[icons_rel],
                    items=extra_items,
                )
            )

    return plates


# ---------------------------------------------------------------------------
# Plate renderer
# ---------------------------------------------------------------------------

def load_item_image(repo_root: Path, item: IconItem, theme: str) -> Optional[Image.Image]:
    if item.builder is not None:
        return item.builder(repo_root, theme)
    rel = item.dark_path if (theme == "dark" and item.dark_path) else item.light_path
    if not rel:
        return None
    p = repo_root / rel
    if not p.exists():
        return None
    im = Image.open(p).convert("RGBA")
    if item.template:
        im = tint_template_icon(im, dark=(theme == "dark"))
    return im


def render_plate(repo_root: Path, plate: PlateSpec, theme: str, fonts: dict) -> Image.Image:
    pal = THEMES[theme]
    cols = plate.cols
    rows = (len(plate.items) + cols - 1) // cols

    outer_pad = 28
    header_h = 104
    header_gap = 22
    card_w = 340
    card_h = 264
    card_gap = 18

    total_w = outer_pad * 2 + cols * card_w + (cols - 1) * card_gap
    total_h = outer_pad * 2 + header_h + header_gap + rows * card_h + (rows - 1) * card_gap

    canvas = Image.new("RGBA", (total_w, total_h), pal["bg"])
    draw = ImageDraw.Draw(canvas)

    # Header card
    hx0, hy0 = outer_pad, outer_pad
    hx1, hy1 = total_w - outer_pad, outer_pad + header_h
    draw.rectangle([hx0, hy0, hx1, hy1], fill=pal["header_bg"], outline=pal["border_outer"], width=2)
    draw.line([(hx0 + 2, hy0 + 2), (hx1 - 2, hy0 + 2)], fill=pal["border_inner"], width=1)
    draw.line([(hx0 + 2, hy0 + 2), (hx0 + 2, hy1 - 2)], fill=pal["border_inner"], width=1)

    draw.text((hx0 + 24, hy0 + 18), plate.title, fill=pal["title"], font=fonts["title"])
    sub_text = f"{plate.subtitle} — {len(plate.items)} items — {pal['name']}"
    draw.text((hx0 + 24, hy0 + 64), sub_text, fill=pal["subtitle"], font=fonts["subtitle"])

    # Cards
    grid_y0 = hy1 + header_gap
    for idx, item in enumerate(plate.items):
        r = idx // cols
        c = idx % cols
        cx0 = outer_pad + c * (card_w + card_gap)
        cy0 = grid_y0 + r * (card_h + card_gap)
        cx1 = cx0 + card_w
        cy1 = cy0 + card_h

        # Card bevel
        draw.rectangle([cx0, cy0, cx1, cy1], fill=pal["card_bg"], outline=pal["border_outer"], width=2)
        draw.line([(cx0 + 2, cy0 + 2), (cx1 - 2, cy0 + 2)], fill=pal["border_inner"], width=1)
        draw.line([(cx0 + 2, cy0 + 2), (cx0 + 2, cy1 - 2)], fill=pal["border_inner"], width=1)

        # Preview well
        wx0, wy0 = cx0 + 14, cy0 + 14
        wx1, wy1 = cx1 - 14, cy0 + 178
        draw.rectangle([wx0, wy0, wx1, wy1], fill=pal["well_bg"], outline=pal["well_border"], width=1)

        im = load_item_image(repo_root, item, theme)
        well_w = wx1 - wx0
        well_h = wy1 - wy0

        if im is None:
            draw.text((wx0 + 16, wy0 + well_h // 2 - 8), "Missing asset", fill=pal["meta"], font=fonts["meta"])
        elif item.mode == "large":
            target = 136
            if im.width != target or im.height != target:
                scale_filter = Image.Resampling.NEAREST if max(im.width, im.height) <= 36 else Image.Resampling.LANCZOS
                scaled = im.copy()
                scaled.thumbnail((target, target), scale_filter)
            else:
                scaled = im
            px_x = wx0 + (well_w - scaled.width) // 2
            px_y = wy0 + (well_h - scaled.height) // 2
            canvas.alpha_composite(scaled, (px_x, px_y))
            tag = "136px"
            tw = draw.textlength(tag, font=fonts["scale"])
            draw.text((wx1 - tw - 10, wy0 + 8), tag, fill=pal["scale_tag"], font=fonts["scale"])
        else:
            # Split 1x native on left, nearest-neighbor zoomed on right
            split_x = wx0 + (88 if im.width >= 48 else 62)
            draw.line([(split_x, wy0 + 10), (split_x, wy1 - 10)], fill=pal["divider"], width=1)

            # 1x native
            left_w = split_x - wx0
            lx = wx0 + (left_w - im.width) // 2
            ly = wy0 + (well_h - im.height) // 2
            canvas.alpha_composite(im, (lx, ly))
            draw.text((wx0 + 8, wy1 - 22), "1x", fill=pal["scale_tag"], font=fonts["scale"])

            # Zoomed nearest-neighbor preview
            zoom = item.zoom
            if zoom is None:
                zoom = 4 if max(im.width, im.height) <= 32 else (2 if max(im.width, im.height) <= 64 else 1)
            zw, zh = im.width * zoom, im.height * zoom
            right_w = wx1 - split_x
            # Clamp zoom if oversized
            while zoom > 1 and (zw > right_w - 16 or zh > well_h - 16):
                zoom -= 1
                zw, zh = im.width * zoom, im.height * zoom
            zoomed = im.resize((zw, zh), Image.Resampling.NEAREST)
            rx = split_x + (right_w - zw) // 2
            ry = wy0 + (well_h - zh) // 2
            canvas.alpha_composite(zoomed, (rx, ry))
            tag = f"{zoom}x"
            tw = draw.textlength(tag, font=fonts["scale"])
            draw.text((wx1 - tw - 10, wy0 + 8), tag, fill=pal["scale_tag"], font=fonts["scale"])

        # Text labels below preview well
        tx = cx0 + 14
        draw.text((tx, wy1 + 12), item.label, fill=pal["label"], font=fonts["label"])
        draw.text((tx, wy1 + 38), item.meta1, fill=pal["meta"], font=fonts["meta"])
        if item.meta2:
            draw.text((tx, wy1 + 58), item.meta2, fill=pal["meta"], font=fonts["meta"])

    return canvas.convert("RGB")


def main() -> int:
    parser = argparse.ArgumentParser(description="Render Light & Dark Platinum 2x Retina Icon Inspection Plates.")
    parser.add_argument("--repo-root", type=Path, required=True, help="Path to AfterTalk repository root")
    parser.add_argument("--output-dir", type=Path, required=True, help="Review output directory (writes screenshots/{light,dark}/icons-*.png)")
    args = parser.parse_args()

    repo_root = args.repo_root.resolve()
    out_dir = args.output_dir.resolve()
    light_dir = out_dir / "screenshots" / "light"
    dark_dir = out_dir / "screenshots" / "dark"
    light_dir.mkdir(parents=True, exist_ok=True)
    dark_dir.mkdir(parents=True, exist_ok=True)

    fonts = load_fonts(repo_root)
    plates = build_plates(repo_root)
    manifest_entries = []

    for plate in plates:
        entry: dict = {
            "slug": plate.slug,
            "category": "Icons",
            "title": plate.title,
            "sources": plate.sources,
            "light": None,
            "dark": None,
            "other": None,
        }
        for theme, tdir in (("light", light_dir), ("dark", dark_dir)):
            img = render_plate(repo_root, plate, theme, fonts)
            dest = tdir / f"{plate.slug}.png"
            img.save(dest, format="PNG", optimize=True)
            entry[theme] = {
                "rel": f"./screenshots/{theme}/{plate.slug}.png",
                "abs": str(dest),
                "width": img.width,
                "height": img.height,
                "bytes": dest.stat().st_size,
            }
        manifest_entries.append(entry)
        print(f"  [icons] {plate.slug}: {entry['light']['width']}x{entry['light']['height']} ({len(plate.items)} items)")

    manifest_path = out_dir / "screenshots" / "icons-manifest.json"
    manifest_path.write_text(json.dumps(manifest_entries, indent=2) + "\n", encoding="utf-8")
    print(f"==> Rendered {len(plates)} paired Light & Dark icon plates into {out_dir / 'screenshots'}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
