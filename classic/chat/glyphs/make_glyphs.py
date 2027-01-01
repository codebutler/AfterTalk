#!/usr/bin/env python3
"""Makes ../Glyphs.r, the emoji and letters of AfterTalk Chat that Geneva does not have, and for the rest of AfterTalk
the names of the emoji and their pictures.

Only needed to change them, as all three files are in the repository. In an empty directory:

    npm pack @iconify-json/fluent-emoji-flat@1.2.6 @iconify-json/fluent-emoji-high-contrast@1.2.6 \\
        gemoji@8.1.0 unicode-emoji-json@0.9.0      # and unpack each into a directory with its name
    apt-get download xfonts-base                   # and unpack 6x12.pcf.gz from it
    pip install pillow resvg_py
    python3 make_glyphs.py <that directory> ../Glyphs.r ../../../Sources/AfterTalkChat/EmojiNameTable.swift \\
        ../../../Sources/AfterTalkGUI/Resources/Fonts/Emoji.pictures

Where they come from: the emoji are Microsoft's Fluent emoji (MIT), their names those of gemoji (MIT), and the
letters X11's font 6x12 (public domain). See ../../NOTICES.txt.

The resources, all numbered from 128 (Glyphs.c reads them):

- `NFNT` and `FOND`: fonts in black and white, for the emoji (from 16100) and the letters (from 16120)
- `EmoC`: the same emoji with the 256 colors of the system, 32 in each, as one picture of 12 rows
- `EmoN`: their names, one Pascal string for each emoji, with a space between two names
- `EmoG`: where each group of emoji begins, and the end of the last
- `UTab`: for each character its code point (24 bits), the nearest one in MacRoman or 0, its font and its place there

`Emoji.pictures` has for the desktop app each emoji with a picture, and the 26 letters that flags are made of, in
the same 12 by 12 dots and colors as on the Mac, but with clear dots around it. It begins with the number of pictures,
then 256 colors of red, green, blue and alpha, then the code points in their order, then for each the colors of its dots.
Numbers have 32 bits, the highest byte first.

An emoji's place among all of them is 223 * font + place - 0x21. Those after the last group have no picture.
"""
import gzip
import io
import json
import pathlib
import re
import struct
import subprocess
import sys
import unicodedata

import resvg_py
from PIL import Image

SOURCE = pathlib.Path(sys.argv[1])
FIRST, PAGE, DOTS = 0x21, 223, 12
EMOJI, LETTERS = 16100, 16120          # Numbers of fonts, as in Glyphs.c
GENEVA, LETTER_PAGE, NO_PICTURE = 0xFF, 0x40, 0x80
STRIP = 32                             # Emoji in an `EmoC`
GROUPS = ["Smileys & Emotion", "People & Body", "Animals & Nature", "Food & Drink", "Travel & Places", "Activities",
          "Objects", "Symbols", "Flags"]

resources = []


def add(kind, number, data, name=""):
    digits = data.hex()
    lines = "\n".join(f'$"{digits[i:i + 100]}"' for i in range(0, len(digits), 100))
    resources.append(f"data '{kind}' ({number}" + (f', "{name}"' if name else "") + ", purgeable) {\n" + lines + "\n};\n")


# MARK: - Fonts (Inside Macintosh: Text, Chapter 4 "Font Manager")

def font_strike(glyphs):
    """An `NFNT` with one bit for each dot. A glyph is its width and its rows, or None."""
    strip, places, widths, x = [[] for _ in range(DOTS)], [], [], 0
    missing = (3, [[1, 1, 1]] * DOTS)
    for glyph in glyphs + [missing]:
        places.append(x)
        if glyph is None:
            widths.append(0xFFFF)
            continue
        width, rows = glyph
        for y in range(DOTS):
            strip[y] += rows[y]
        x += width
        widths.append(width + 1)       # No space at the left, one dot at the right
    places.append(x)
    widths.append(0xFFFF)
    words = (x + 15) // 16
    image = b""
    for row in strip:
        bits = int("".join(map(str, row)) or "0", 2) << (words * 16 - len(row))
        image += bits.to_bytes(words * 2, "big")
    widest = max(glyph[0] + 1 for glyph in glyphs if glyph)
    head = struct.pack(">HHHHhhHHHHHHH", 0x9000, FIRST, FIRST + len(glyphs) - 1, widest, 0, 0, widest, DOTS,
                       5 + words * DOTS + len(glyphs) + 2, 10, 2, 0, words)
    return head + image + struct.pack(f">{len(places)}H", *places) + struct.pack(f">{len(widths)}H", *widths)


def font_family(number, count):
    head = struct.pack(">HHHHHHHHIII", 0x4000, number, FIRST, FIRST + count - 1, 0xC00, 0x400, 0, 0x1000, 0, 0, 0)
    return head + bytes(22) + struct.pack(">HHHHH", 2, 0, 9, 0, number)


# MARK: - Emoji

def system_colors():
    """The colors of an 8-bit screen, `clut` 8."""
    steps = range(0xFF, -1, -0x33)
    colors = [(r, g, b) for r in steps for g in steps for b in steps][:-1]
    ramp = [0xEE, 0xDD, 0xBB, 0xAA, 0x88, 0x77, 0x55, 0x44, 0x22, 0x11]
    for mask in ((1, 0, 0), (0, 1, 0), (0, 0, 1), (1, 1, 1)):
        colors += [tuple(value * on for on in mask) for value in ramp]
    return colors + [(0, 0, 0)]


COLORS = system_colors()
CLEAR = -1
nearest_memo = {}


def nearest(dot):
    if dot not in nearest_memo:
        nearest_memo[dot] = min(range(256), key=lambda i: sum(
            weight * (a - b) ** 2 for weight, a, b in zip((2, 4, 3), COLORS[i], dot)))
    return nearest_memo[dot]


def icon_set(name):
    folder = SOURCE / f"iconify-json-{name}" / "package"
    icons, names = json.loads((folder / "icons.json").read_text())["icons"], {}
    for code, icon in json.loads((folder / "chars.json").read_text()).items():
        codes = [int(part, 16) for part in code.split("-") if part != "fe0f"]
        if len(codes) == 1 and icon in icons:
            names.setdefault(codes[0], icons[icon])
    # The set has the hand that points to the right only as a mirror image of the one to the left.
    left = names[0x1F448]
    names[0x1F449] = {**left, "body": f'<g transform="translate({left.get("width", 32)} 0) scale(-1 1)">{left["body"]}</g>'}
    return names


def dots(icon):
    """Each fills its square, as 12 dots are few."""
    width, height = icon.get("width", 32), icon.get("height", 32)
    svg = (f'<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" '
           f'viewBox="0 0 {width} {height}" color="black">{icon["body"]}</svg>')
    drawn = resvg_py.svg_to_bytes(svg_string=svg, width=DOTS * 16, height=DOTS * 16)
    image = Image.open(io.BytesIO(bytes(drawn))).convert("RGBA")
    image = image.crop(image.getbbox())
    side = max(image.size)
    square = Image.new("RGBA", (side, side))
    square.paste(image, ((side - image.width) // 2, (side - image.height) // 2))
    return square


def draw(icon):
    square = dots(icon)
    paper = Image.new("RGBA", square.size, "white")
    paper.alpha_composite(square)
    small = paper.convert("RGB").resize((DOTS, DOTS), Image.BOX)
    return [[small.getpixel((x, y)) for x in range(DOTS)] for y in range(DOTS)]


def picture(icon):
    """A dot is clear if the emoji covers less than half of it."""
    small = dots(icon).resize((DOTS, DOTS), Image.BOX)
    return [CLEAR if small.getpixel((x, y))[3] < 128 else nearest(small.getpixel((x, y))[:3])
            for y in range(DOTS) for x in range(DOTS)]


def letter_tile(glyph):
    """A letter of a flag: the set has no flags, and two of these say which one it is."""
    _, _, rows = glyph
    blue, white = nearest((0x00, 0x74, 0xBA)), nearest((255, 255, 255))
    tile = [CLEAR if x in (0, DOTS - 1) and y in (0, DOTS - 1) else blue for y in range(DOTS) for x in range(DOTS)]
    left, top = (DOTS - len(rows[0])) // 2, (DOTS - len(rows)) // 2
    for y, row in enumerate(rows):
        for x, dot in enumerate(row):
            if dot:
                tile[(top + y) * DOTS + left + x] = white
    return tile


def emoji_names():
    """The names between colons, such as `tada`, by code point. One that begins with a letter goes first."""
    script = "import('file://' + process.argv[1]).then(m => console.log(JSON.stringify(m.gemoji)))"
    found = json.loads(subprocess.run(["node", "-e", script, str(SOURCE.resolve() / "gemoji/package/index.js")],
                                      capture_output=True, check=True, text=True).stdout)
    names = {}
    for entry in found:
        codes = [ord(c) for c in entry["emoji"] if c != "\ufe0f"]
        if len(codes) == 1:
            names[codes[0]] = sorted(entry["names"], key=lambda name: not name[0].isalpha())
    return names


roman = {bytes([byte]).decode("mac_roman"): byte for byte in range(0x80, 0x100)}
colored, plain, names = icon_set("fluent-emoji-flat"), icon_set("fluent-emoji-high-contrast"), emoji_names()
emoji, starts, without = [], [], []
by_group = {g["name"]: g["emojis"] for g in json.loads(
    (SOURCE / "unicode-emoji-json/package/data-by-group.json").read_text())}
for group in GROUPS:
    if group != "Flags":                # Only four are one character. They follow the symbols
        starts.append(len(emoji))
    for entry in by_group[group]:
        codes = [ord(c) for c in entry["emoji"] if c != "\ufe0f"]
        if len(codes) != 1 or chr(codes[0]) in roman:
            continue
        item = (codes[0], names.get(codes[0]) or [entry["slug"]])
        (emoji if codes[0] in colored and codes[0] in plain else without).append(item)
starts.append(len(emoji))
add("EmoG", 128, struct.pack(f">{len(starts)}H", *starts))

table = [(code, 0, (i // PAGE) | (0 if i < len(emoji) else NO_PICTURE), FIRST + i % PAGE)
         for i, (code, _) in enumerate(emoji + without)]
strings = b""
for _, words in emoji + without:
    name = " ".join(words).encode("ascii")
    assert len(name) < 256 and re.fullmatch(rb"[a-z0-9_+\- ]+", name), name
    strings += bytes([len(name)]) + name
add("EmoN", 128, strings)

for start in range(0, len(emoji), PAGE):
    glyphs = [(DOTS, [[int(sum(dot) < 450) for dot in row] for row in draw(plain[code])])
              for code, _ in emoji[start:start + PAGE]]
    number = EMOJI + start // PAGE
    add("NFNT", number, font_strike(glyphs))
    add("FOND", number, font_family(number, len(glyphs)), f"AfterTalk Emoji {start // PAGE + 1}")
for start in range(0, len(emoji), STRIP):
    pictures = [draw(colored[code]) for code, _ in emoji[start:start + STRIP]]
    pictures += [[[(255, 255, 255)] * DOTS] * DOTS] * (STRIP - len(pictures))
    add("EmoC", 128 + start // STRIP, bytes(nearest(dot) for y in range(DOTS) for p in pictures for dot in p[y]))


# MARK: - Letters

def read_pcf(path):
    """The characters of an X11 font: for each its place, size and dots. The format is that of libXfont's pcfread.c,
    as FontForge documents it (https://fontforge.org/docs/techref/pcf-format.html)."""
    data = gzip.open(path).read()
    tables = {}
    for i in range(struct.unpack_from("<I", data, 4)[0]):
        kind, _, _, offset = struct.unpack_from("<IIII", data, 8 + 16 * i)
        form, = struct.unpack_from("<I", data, offset)
        tables[kind] = (form, ">" if form & 4 else "<", offset + 4)
    form, order, at = tables[4]        # Metrics: left, right, width, ascent, descent
    if form & 0x100:
        count, = struct.unpack_from(order + "H", data, at)
        metrics = [[value - 0x80 for value in data[at + 2 + 5 * i:at + 7 + 5 * i]] for i in range(count)]
    else:
        count, = struct.unpack_from(order + "I", data, at)
        metrics = [struct.unpack_from(order + "hhhhh", data, at + 4 + 12 * i) for i in range(count)]
    form, order, at = tables[8]        # Bitmaps
    offsets = struct.unpack_from(f"{order}{count}I", data, at + 4)
    base, pad = at + 4 + 4 * count + 16, 1 << (form & 3)
    glyphs = []
    for (left, right, _, ascent, descent), offset in zip(metrics, offsets):
        size = ((right - left + 7) // 8 + pad - 1) // pad * pad
        rows = []
        for y in range(ascent + descent):
            row = data[base + offset + y * size:base + offset + (y + 1) * size]
            rows.append([row[x // 8] >> (7 - x % 8 if form & 8 else x % 8) & 1 for x in range(right - left)])
        glyphs.append((left, ascent, rows))
    _, order, at = tables[32]          # Encodings
    first, last, low, high, _ = struct.unpack_from(order + "hhhhh", data, at)
    width = last - first + 1
    indexes = struct.unpack_from(f"{order}{width * (high - low + 1)}H", data, at + 10)
    return {(low + i // width) << 8 | (first + i % width): glyphs[g] for i, g in enumerate(indexes) if g != 0xFFFF}


def nearest_roman(code):
    """What stands for a letter where only MacRoman is possible, such as in a window's title."""
    others = {"ł": "l", "Ł": "L", "đ": "d", "Đ": "D", "ħ": "h", "Ħ": "H", "ŧ": "t", "Ŧ": "T", "ı": "i", "ŀ": "l",
              "€": "\u20ac", "‐": "-", "‑": "-", "‒": "-", "―": "—", "‛": "'", "‟": '"', "′": "'", "″": '"'}
    text = others.get(chr(code)) or unicodedata.normalize("NFKD", chr(code))[0]
    return ord(text) if ord(text) < 0x80 else roman.get(text, 0)


drawn = read_pcf(next(SOURCE.rglob("6x12.pcf.gz")))
# These are no letters of Geneva on all systems: the apple, the dotless i, and the euro, which was another sign first.
late = {"\uf8ff", "ı", "€"}
ranges = [range(0xA0, 0x250), range(0x370, 0x530), range(0x1E00, 0x1F00), range(0x2010, 0x2040), range(0x2100, 0x2150),
          range(0x2190, 0x2200), range(0x2200, 0x2300), [0x20AC], range(0x2500, 0x2600)]
known = {code for code, *_ in table}
letters = [c for span in ranges for c in span if c in drawn and c not in known
           and (chr(c) not in roman or chr(c) in late) and c != 0xAD and unicodedata.category(chr(c)) != "Cf"]
for start in range(0, len(letters), PAGE):
    glyphs = []
    for code in letters[start:start + PAGE]:
        left, ascent, rows = drawn[code]
        cell = [[0] * 6 for _ in range(DOTS)]
        for y, row in enumerate(rows):
            for x, dot in enumerate(row):
                if dot and 0 <= 10 - ascent + y < DOTS and 0 <= left + x < 6:
                    cell[10 - ascent + y][left + x] = 1
        ink = [x for x in range(6) if any(row[x] for row in cell)] or [0, 1, 2]
        if not 0x2500 <= code < 0x2580:  # Lines must meet
            cell = [row[ink[0]:ink[-1] + 1] for row in cell]
        table.append((code, nearest_roman(code), LETTER_PAGE + start // PAGE, FIRST + len(glyphs)))
        glyphs.append((len(cell[0]), cell))
    number = LETTERS + start // PAGE
    add("NFNT", number, font_strike(glyphs))
    add("FOND", number, font_family(number, len(glyphs)), f"AfterTalk Letters {start // PAGE + 1}")

table += [(ord(text), byte, GENEVA, byte) for text, byte in roman.items() if text not in late - {"\uf8ff"}]
table.sort()
assert len({entry[0] for entry in table}) == len(table)
add("UTab", 128, b"".join(struct.pack(">IBB", code << 8 | near, page, place) for code, near, page, place in table))

pathlib.Path(sys.argv[2]).write_text(
    "// Glyphs.r\n// Made by glyphs/make_glyphs.py, which says what is in here and where it comes from. Don't edit it.\n\n"
    + "\n".join(resources))
print(f"{len(emoji)} emoji, {len(without)} without a picture, {len(letters)} letters, {len(table)} characters in all")
print("groups", starts)

lines = "\n".join(f"{code:x} {' '.join(words)}" for code, words in emoji + without)
pictures = {code: picture(colored[code]) for code, _ in emoji}
pictures |= {0x1F1E6 + i: letter_tile(drawn[ord("A") + i]) for i in range(26)}
used = sorted({color for dots_of_one in pictures.values() for color in dots_of_one} - {CLEAR})
assert len(used) < 256
place = {CLEAR: 0} | {color: i for i, color in enumerate(used, 1)}
table = b"".join(bytes(COLORS[color]) + b"\xff" for color in used)
pathlib.Path(sys.argv[4]).write_bytes(
    struct.pack(">I", len(pictures)) + (bytes(4) + table).ljust(256 * 4, b"\0")
    + b"".join(struct.pack(">I", code) for code in sorted(pictures))
    + b"".join(bytes(place[color] for color in pictures[code]) for code in sorted(pictures)))
parts = "\n".join(f'        ("{name}", {first}..<{last}),' for name, first, last in zip(GROUPS, starts, starts[1:]))

pathlib.Path(sys.argv[3]).write_text(f'''// EmojiNameTable.swift
// AfterTalkChat
//
// Made by classic/chat/glyphs/make_glyphs.py. Don't edit it. The names are those of gemoji, MIT License, Copyright (c)
// 2014 Titus Wormer and (c) 2019 GitHub, Inc.

extension EmojiNames {{
    /// A code point and its names on each line.
    static let table = """
{lines}
"""

    /// Where each group is among the lines of the table. Those after the last have no picture.
    static let groupRanges: [(name: String, lines: Range<Int>)] = [
{parts}
    ]
}}
''')
