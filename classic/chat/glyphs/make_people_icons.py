#!/usr/bin/env python3
"""Writes ../PeopleIcons.r, the pictures in the list of people, from the desktop app's icons of 16 by 16 dots.

Each comes in black and white with its mask, in 16 and in 256 colors. Needs Pillow.
Usage: make_people_icons.py [folder of the icons] [preview.png]
"""
import pathlib
import sys
from PIL import Image

HERE = pathlib.Path(__file__).resolve().parent
ICONS = HERE.parents[2] / "Sources/AfterTalkGUI/Resources/Icons"

# The name of each, in the order of `kPeerIcon` and the ones after it in Chat.h. What is darker than the number (of
# 255) is black without colors.
NAMES = [
    ("peer", 100), ("macCompact", 145), ("macAllInOne", 145), ("macPizzaBox", 145), ("macDesktop", 145),
    ("macBeigeTower", 145), ("macPowerBook", 65), ("macIMacG3", 65), ("macIBook", 120), ("macTowerG4", 125),
]

# The system's own colors (Inside Macintosh: Imaging With QuickDraw, Chapter 4): the 16 of `clut` 4, and of `clut` 8
# the cube of 6 steps, which has no black, and the grays between its steps.
FOUR = [
    0xFFFFFF, 0xFCF305, 0xFF6402, 0xDD0806, 0xF20884, 0x4600A5, 0x0000D4, 0x02ABEA,
    0x1FB714, 0x006411, 0x562C05, 0x90713A, 0xC0C0C0, 0x808080, 0x404040, 0x000000,
]
EIGHT = {i: (255 - 51 * (i // 36)) << 16 | (255 - 51 * (i // 6 % 6)) << 8 | (255 - 51 * (i % 6)) for i in range(215)}
EIGHT.update({245 + i: gray * 0x010101 for i, gray in enumerate([0xEE, 0xDD, 0xBB, 0xAA, 0x88, 0x77, 0x55, 0x44, 0x22, 0x11, 0])})


def split(color):
    return color >> 16, color >> 8 & 255, color & 255


def nearest(dot, colors):
    """The number of the color that looks most like the dot."""
    return min(colors, key=lambda i: sum(w * (a - b) ** 2 for w, a, b in zip((3, 6, 1), dot, split(colors[i]))))


def bits(rows):
    return b"".join(sum(1 << (15 - x) for x in range(16) if row[x]).to_bytes(2, "big") for row in rows)


def resource(kind, number, name, data):
    words = [data[i:i + 2].hex().upper() for i in range(0, len(data), 2)]
    lines = [f'        $"{" ".join(words[i:i + 8])}"\n' for i in range(0, len(words), 8)]
    return f"data '{kind}' ({number}, \"{name}\") {{\n{''.join(lines)}}};\n"


def main():
    folder = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else ICONS
    parts, preview = [], Image.new("RGB", (20 * len(NAMES), 60), "white")
    for i, (name, limit) in enumerate(NAMES):
        icon = Image.open(folder / f"{name}_16.png").convert("RGBA")
        assert icon.size == (16, 16), name
        dots = [[icon.getpixel((x, y)) for x in range(16)] for y in range(16)]
        # A soft shadow is not part of the shape.
        inside = [[dot[3] > 127 for dot in row] for row in dots]
        black = [[dot[3] > 127 and dot[0] * 0.3 + dot[1] * 0.59 + dot[2] * 0.11 < limit for dot in row] for row in dots]
        four = [nearest(dot[:3], dict(enumerate(FOUR))) if dot[3] > 127 else 0 for row in dots for dot in row]
        eight = [nearest(dot[:3], EIGHT) if dot[3] > 127 else 0 for row in dots for dot in row]
        parts += [
            resource("ics#", 129 + i, name, bits(black) + bits(inside)),
            resource("ics4", 129 + i, name, bytes(four[j] << 4 | four[j + 1] for j in range(0, 256, 2))),
            resource("ics8", 129 + i, name, bytes(eight)),
        ]
        for j in range(256):
            x, y = j % 16, j // 16
            preview.putpixel((i * 20 + 2 + x, 2 + y), (0, 0, 0) if black[y][x] else (255, 255, 255))
            preview.putpixel((i * 20 + 2 + x, 22 + y), split(FOUR[four[j]]))
            preview.putpixel((i * 20 + 2 + x, 42 + y), split(EIGHT[eight[j]]))
    (HERE.parent / "PeopleIcons.r").write_text(
        "// PeopleIcons.r\n"
        "// The pictures in the list of people, each 16 by 16 dots: black and white with its mask, 16 colors, 256 colors.\n"
        "// `glyphs/make_people_icons.py` made them from the desktop app's icons, so change them there.\n"
        "// With Icon Utilities the system picks the one for the screen.\n\n" + "\n".join(parts)
    )
    if len(sys.argv) > 2:
        preview.resize((preview.width * 8, preview.height * 8), Image.NEAREST).save(sys.argv[2])


main()
