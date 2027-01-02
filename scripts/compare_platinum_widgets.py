#!/usr/bin/env python3
"""Render appearence reference widgets and build a side-by-side HTML comparison.

Usage:
    uv run --project ~/Code/appearence python3 scripts/compare_platinum_widgets.py
"""

from __future__ import annotations

import os
import sys

APPEARENCE = os.environ.get("APPEARENCE_DIR", os.path.expanduser("~/Code/appearence"))
AFTERTALK = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT_DIR = os.path.join(AFTERTALK, "docs", "architecture", "platinum", "widget-comparison")

sys.path.insert(0, APPEARENCE)

from appearance.demo import (  # noqa: E402
    _draw_buttons_section,
    _draw_containers_section,
    _draw_indicators_section,
    _draw_menus_section,
    _draw_selection_section,
    _draw_sliders_section,
    _draw_text_section,
    _draw_windows_section,
    _load_font,
    render_demo,
)


WIDGETS = [
    {
        "id": "push-button",
        "name": "Push Button",
        "cdef": "CDEF 23",
        "aftertalk": "platinum_draw_push_button / ImGui.Button",
        "used_in_app": "Chooser, login, dialogs",
        "status": "wired",
        "notes": "Default ring follows keyboard nav (NavId). Pressed/default states in the gallery are CDEF draws.",
    },
    {
        "id": "checkbox",
        "name": "Checkbox",
        "cdef": "CDEF 23",
        "aftertalk": "12×12 glyphs in imgui_widgets.cpp Checkbox()",
        "used_in_app": "Chooser Read Only",
        "status": "wired",
        "notes": "Mixed state via ImGuiItemFlags_MixedValue. Inactive uses BeginDisabled.",
    },
    {
        "id": "radio",
        "name": "Radio Button",
        "cdef": "CDEF 23",
        "aftertalk": "glyphs in imgui_widgets.cpp RadioButton()",
        "used_in_app": "Login Guest / Registered User",
        "status": "wired",
        "notes": "No mixed-state radio in AfterTalk app UI.",
    },
    {
        "id": "bevel",
        "name": "Bevel Button",
        "cdef": "CDEF 2",
        "aftertalk": "platinum_draw_bevel_button",
        "used_in_app": "not used in AfterTalkGUI",
        "status": "drawn",
        "notes": "Renderer exists; gallery draws it directly. No ImGui widget wrapper.",
    },
    {
        "id": "popup-button",
        "name": "Popup Button",
        "cdef": "CDEF 25",
        "aftertalk": "platinum_draw_popup_button / Combo",
        "used_in_app": "Chooser transport + interface",
        "status": "wired",
        "notes": "ImGui Combo uses the CDEF 25 frame.",
    },
    {
        "id": "disclosure",
        "name": "Disclosure Triangle",
        "cdef": "CDEF 4",
        "aftertalk": "platinum_draw_disclosure_triangle / TreeNode",
        "used_in_app": "File list folder expand",
        "status": "wired",
        "notes": "List view uses a custom InvisibleButton + CDEF draw.",
    },
    {
        "id": "slider",
        "name": "Slider",
        "cdef": "CDEF 3",
        "aftertalk": "platinum_draw_slider / SliderFloat / VSliderFloat",
        "used_in_app": "not used in AfterTalkGUI",
        "status": "wired",
        "notes": "CDEF 3 4bpp diamond thumb + clut -20233. Gallery draws ticks=5 like the reference.",
    },
    {
        "id": "scrollbar",
        "name": "Scrollbar",
        "cdef": "CDEF 24",
        "aftertalk": "platinum_draw_scrollbar",
        "used_in_app": "File list, icon grid",
        "status": "wired",
        "notes": "68k single-arrow layout (arrows at opposite ends). ImGui windows use the same CDEF.",
    },
    {
        "id": "progress",
        "name": "Progress Bar",
        "cdef": "CDEF 5",
        "aftertalk": "platinum_draw_progress_bar / ProgressBar",
        "used_in_app": "Transfer progress dialog",
        "status": "wired",
        "notes": "Negative fraction draws the indeterminate barber pole.",
    },
    {
        "id": "edit-text",
        "name": "Edit Text",
        "cdef": "CDEF 17",
        "aftertalk": "platinum_draw_edit_text_frame / InputText",
        "used_in_app": "Login, rename, Get Info, Chooser TCP",
        "status": "wired",
        "notes": "Focus ring is CDEF 17 focused frame.",
    },
    {
        "id": "static-text",
        "name": "Static Text",
        "cdef": "CDEF 18",
        "aftertalk": "Text / TextDisabled",
        "used_in_app": "every screen",
        "status": "partial",
        "notes": "No dedicated CDEF 18 renderer; Charcoal labels via ImGui text.",
    },
    {
        "id": "group-box",
        "name": "Group Box",
        "cdef": "CDEF 10",
        "aftertalk": "platinum_draw_group_box",
        "used_in_app": "not used in AfterTalkGUI",
        "status": "drawn",
        "notes": "Title gap + label via platinum_draw_group_box_titled.",
    },
    {
        "id": "tabs",
        "name": "Tabs",
        "cdef": "CDEF 8",
        "aftertalk": "platinum_draw_tabs / platinum_draw_tab_pane",
        "used_in_app": "not used in AfterTalkGUI",
        "status": "drawn",
        "notes": "Labels and widths via platinum_draw_tabs_labeled. ImGui TabBar is not Platinum-themed.",
    },
    {
        "id": "list-box",
        "name": "List Box",
        "cdef": "CDEF 22",
        "aftertalk": "platinum_draw_list_box_frame / tables",
        "used_in_app": "Chooser server list, file list",
        "status": "drawn",
        "notes": "Frame matches CDEF 17. File browser still uses ImGui tables.",
    },
    {
        "id": "image-well",
        "name": "Image Well",
        "cdef": "CDEF 11",
        "aftertalk": "platinum_draw_image_well",
        "used_in_app": "not used in AfterTalkGUI",
        "status": "drawn",
        "notes": "",
    },
    {
        "id": "placard",
        "name": "Placard",
        "cdef": "CDEF 14",
        "aftertalk": "platinum_draw_placard",
        "used_in_app": "not used in AfterTalkGUI",
        "status": "drawn",
        "notes": "",
    },
    {
        "id": "window-header",
        "name": "Window Header",
        "cdef": "CDEF 21",
        "aftertalk": "platinum_draw_window_header / StatusBar",
        "used_in_app": "StatusBar (hand-drawn CDEF 21 sequence)",
        "status": "drawn",
        "notes": "StatusBar reimplements CDEF 21 rather than calling the C function.",
    },
    {
        "id": "separator",
        "name": "Separator",
        "cdef": "CDEF 9",
        "aftertalk": "platinum_draw_separator / Separator",
        "used_in_app": "dialogs, Chooser, Get Info",
        "status": "wired",
        "notes": "",
    },
    {
        "id": "window",
        "name": "Document Window",
        "cdef": "WDEF 64",
        "aftertalk": "imgui.cpp Platinum frame",
        "used_in_app": "every window",
        "status": "wired",
        "notes": "Close / zoom / collapse / grow box / titlebar stripes.",
    },
    {
        "id": "dialog",
        "name": "Dialog / Modal",
        "cdef": "WDEF 65 / 66",
        "aftertalk": "PopupModal + NoResize",
        "used_in_app": "Rename, delete, new folder, alerts",
        "status": "partial",
        "notes": "Uses document chrome with NoResize. No dedicated WDEF 65/66/67 ports.",
    },
    {
        "id": "menus",
        "name": "Menu Bar / Menu",
        "cdef": "MBDF / MDEF",
        "aftertalk": "NativeMenu (AppKit)",
        "used_in_app": "application menus",
        "status": "native",
        "notes": "Not Platinum-drawn. appearence has mbdf_standard / mdef_standard.",
    },
    {
        "id": "little-arrows",
        "name": "Little Arrows",
        "cdef": "CDEF 6",
        "aftertalk": "platinum_draw_little_arrows",
        "used_in_app": "—",
        "status": "drawn",
        "notes": "Procedural fallback (cdef_6.bin not bundled).",
    },
    {
        "id": "chasing-arrows",
        "name": "Chasing Arrows",
        "cdef": "CDEF 7",
        "aftertalk": "platinum_draw_chasing_arrows",
        "used_in_app": "—",
        "status": "drawn",
        "notes": "Procedural 8-frame spinner (cdef_7.bin not bundled; appearence draws nothing without the bin).",
    },
    {
        "id": "popup-arrow",
        "name": "Popup Arrow",
        "cdef": "CDEF 12",
        "aftertalk": "platinum_draw_popup_arrow",
        "used_in_app": "CDEF 25 popup button",
        "status": "drawn",
        "notes": "Procedural fallback (cdef_12.bin not bundled).",
    },
    {
        "id": "picture",
        "name": "Picture Frame",
        "cdef": "CDEF 19",
        "aftertalk": "platinum_draw_picture_frame",
        "used_in_app": "—",
        "status": "drawn",
        "notes": "EraseRect only, matching the CDEF.",
    },
    {
        "id": "icon-frame",
        "name": "Icon Frame",
        "cdef": "CDEF 20",
        "aftertalk": "platinum_draw_icon_frame",
        "used_in_app": "—",
        "status": "drawn",
        "notes": "EraseRect only, matching the CDEF.",
    },
    {
        "id": "user-pane",
        "name": "User Pane",
        "cdef": "CDEF 16",
        "aftertalk": "—",
        "used_in_app": "—",
        "status": "drawn",
        "notes": "CDEF 16 draws nothing; gallery reserves an empty rect.",
    },
    {
        "id": "radio-group",
        "name": "Radio Group",
        "cdef": "CDEF 26",
        "aftertalk": "—",
        "used_in_app": "—",
        "status": "missing",
        "notes": "Reference only. App uses individual radio buttons.",
    },
]


def render_reference(scheme: str = "Silver") -> dict[str, str]:
    os.makedirs(OUT_DIR, exist_ok=True)
    font = _load_font(12)
    small = _load_font(10)

    sections = {
        "demo": render_demo(scheme),
        "buttons": _draw_buttons_section(scheme, font, small),
        "selection": _draw_selection_section(scheme, font, small),
        "sliders": _draw_sliders_section(scheme, font, small),
        "text": _draw_text_section(scheme, font, small),
        "containers": _draw_containers_section(scheme, font, small),
        "indicators": _draw_indicators_section(scheme, font, small),
        "windows": _draw_windows_section(scheme, font, small),
        "menus": _draw_menus_section(scheme, font, small),
    }

    paths = {}
    for name, img in sections.items():
        path = os.path.join(OUT_DIR, f"reference-{name}.png")
        img.save(path)
        paths[name] = os.path.basename(path)
        print(f"Wrote {path} ({img.size[0]}x{img.size[1]})")
    return paths


def crop_aftertalk_framebuffer() -> None:
    """Trim the desktop-colored margin from a Metal framebuffer dump."""
    from PIL import Image

    src = os.path.join(OUT_DIR, "aftertalk-gallery.png")
    dst = os.path.join(OUT_DIR, "aftertalk-gallery-crop.png")
    if not os.path.exists(src):
        return
    im = Image.open(src)
    px = im.load()
    w, h = im.size

    def is_desk(c):
        return abs(c[0] - 102) < 8 and abs(c[1] - 102) < 8 and abs(c[2] - 153) < 8

    minx, miny, maxx, maxy = w, h, 0, 0
    for y in range(0, h, 2):
        for x in range(0, w, 2):
            if not is_desk(px[x, y][:3]):
                minx = min(minx, x)
                miny = min(miny, y)
                maxx = max(maxx, x)
                maxy = max(maxy, y)
    if maxx <= minx:
        return
    crop = im.crop((max(0, minx - 4), max(0, miny - 4), min(w, maxx + 5), min(h, maxy + 5)))
    crop.save(dst)
    print(f"Wrote {dst} ({crop.size[0]}x{crop.size[1]})")


def write_html(ref: dict[str, str]) -> str:
    aftertalk = "aftertalk-gallery-crop.png"
    if not os.path.exists(os.path.join(OUT_DIR, aftertalk)):
        aftertalk = "aftertalk-gallery.png"
    aftertalk_exists = os.path.exists(os.path.join(OUT_DIR, aftertalk))

    rows = []
    for w in WIDGETS:
        rows.append(
            "<tr>"
            f"<td>{w['name']}</td>"
            f"<td>{w['cdef']}</td>"
            f"<td>{w['aftertalk']}</td>"
            f"<td>{w['used_in_app']}</td>"
            f"<td class='st-{w['status']}'>{w['status']}</td>"
            f"<td>{w['notes']}</td>"
            "</tr>"
        )

    at_img = (
        f'<img src="{aftertalk}" alt="AfterTalk gallery">'
        if aftertalk_exists
        else "<p class='missing'>AfterTalk screenshot not captured yet. "
        "Run AfterTalk with <code>--widget-gallery --widget-gallery-out="
        f"{os.path.join(OUT_DIR, aftertalk)}</code>.</p>"
    )

    html = f"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>Platinum widget comparison — AfterTalk vs appearence</title>
<style>
  :root {{
    --bg: #2a2a3a;
    --panel: #ececec;
    --ink: #111;
    --muted: #555;
    --desk: #666699;
  }}
  body {{
    margin: 0;
    font: 13px/1.45 ui-sans-serif, system-ui, sans-serif;
    background: var(--bg);
    color: #eee;
  }}
  header {{
    padding: 20px 28px 8px;
  }}
  h1 {{ font-size: 20px; margin: 0 0 6px; }}
  p.lead {{ color: #ccc; max-width: 80ch; }}
  .pair {{
    display: grid;
    grid-template-columns: 1fr 1fr;
    gap: 16px;
    padding: 16px 28px 28px;
  }}
  figure {{
    margin: 0;
    background: var(--desk);
    border-radius: 6px;
    overflow: auto;
    padding: 12px;
  }}
  figure img {{
    display: block;
    max-width: 100%;
    height: auto;
    image-rendering: pixelated;
  }}
  figcaption {{
    color: #ddd;
    padding: 8px 4px 0;
    font-weight: 600;
  }}
  .sections {{
    display: grid;
    grid-template-columns: repeat(auto-fit, minmax(320px, 1fr));
    gap: 16px;
    padding: 0 28px 28px;
  }}
  table {{
    width: calc(100% - 56px);
    margin: 0 28px 40px;
    border-collapse: collapse;
    background: #1c1c28;
  }}
  th, td {{
    border-bottom: 1px solid #333;
    padding: 7px 8px;
    text-align: left;
    vertical-align: top;
  }}
  th {{ color: #bbb; font-size: 11px; text-transform: uppercase; letter-spacing: .04em; }}
  .st-wired {{ color: #7dcea0; }}
  .st-drawn {{ color: #f4d03f; }}
  .st-partial {{ color: #eb984e; }}
  .st-native {{ color: #85c1e9; }}
  .st-missing {{ color: #e74c3c; }}
  .missing {{ color: #f5b7b1; padding: 12px; }}
  code {{ background: #111; padding: 1px 4px; border-radius: 3px; }}
</style>
</head>
<body>
<header>
  <h1>Platinum widget comparison</h1>
  <p class="lead">
    AfterTalk (left) draws Mac OS 9 Platinum controls from
    <code>Packages/SwiftImGui/Sources/CImGui/platinum_cdef.cpp</code> and the WDEF 64
    path in <code>imgui.cpp</code>. The right column is the pixel-accurate
    Python reference in <code>appearence</code>, Silver scheme.
  </p>
</header>

<div class="pair">
  <figure>
    {at_img}
    <figcaption>AfterTalk — Platinum Widget Gallery</figcaption>
  </figure>
  <figure>
    <img src="{ref['demo']}" alt="appearence demo">
    <figcaption>appearence — render_demo(Silver)</figcaption>
  </figure>
</div>

<h2 style="padding:0 28px">Reference sections</h2>
<div class="sections">
  <figure><img src="{ref['buttons']}" alt="buttons"><figcaption>Buttons</figcaption></figure>
  <figure><img src="{ref['selection']}" alt="selection"><figcaption>Selection</figcaption></figure>
  <figure><img src="{ref['sliders']}" alt="sliders"><figcaption>Sliders &amp; scrollbars</figcaption></figure>
  <figure><img src="{ref['text']}" alt="text"><figcaption>Text &amp; input</figcaption></figure>
  <figure><img src="{ref['containers']}" alt="containers"><figcaption>Containers</figcaption></figure>
  <figure><img src="{ref['indicators']}" alt="indicators"><figcaption>Indicators</figcaption></figure>
  <figure><img src="{ref['windows']}" alt="windows"><figcaption>Window types</figcaption></figure>
  <figure><img src="{ref['menus']}" alt="menus"><figcaption>Menus</figcaption></figure>
</div>

<h2 style="padding:0 28px">Inventory</h2>
<table>
  <thead>
    <tr>
      <th>Widget</th>
      <th>Reference</th>
      <th>AfterTalk draw path</th>
      <th>Used in app</th>
      <th>Status</th>
      <th>Notes</th>
    </tr>
  </thead>
  <tbody>
    {''.join(rows)}
  </tbody>
</table>
</body>
</html>
"""
    html_path = os.path.join(OUT_DIR, "index.html")
    with open(html_path, "w") as f:
        f.write(html)
    print(f"Wrote {html_path}")
    return html_path


def main() -> None:
    refs = render_reference("Silver")
    crop_aftertalk_framebuffer()
    write_html(refs)


if __name__ == "__main__":
    main()
