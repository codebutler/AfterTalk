#!/usr/bin/env python3
"""Uses AfterTalk Chat (classic/chat) on emulated Macs from System 6.0.8 to Mac OS 9.0.4, in a room of `aft`.

The Macs start the program themselves. The test then types like a person: a name, Return to join, and
messages. What the Macs said is checked in the server's log, and how it looks on the screenshots.

    sudo python3 scripts/vm-lab/live_chat_app.py --aft aft-bin/aft
"""

from __future__ import annotations

import argparse
import binascii
import shutil
import struct
import subprocess
import sys
import time
import traceback
import wave
from pathlib import Path
from typing import Callable, Dict, List, Optional, Tuple

sys.path.insert(0, str(Path(__file__).resolve().parent))

from live_mac import MENU_BAR_ROWS, HFSDisk, Mac, Network, Server, log, print_screenshots, wait_until  # noqa: E402
from live_snow import SnowMac  # noqa: E402

ROOT = Path("/var/cache/aft-live")
PROGRAM = Path(__file__).resolve().parents[2] / "classic" / "build" / "AfterTalkChat.bin"
# Where the icon of the program in front is in the menu bar.
MENU_ICON = {"mac-os-8.1": "24x18+606+1", "mac-os-9.0.4": "20x18+559+1"}
NAME = "AfterTalk Chat"
PICTURE = "Sunny Hill"
ROOM = "Test Room"
PEOPLE = {"Ada": "system-6.0.8", "Grace": "system-7.5.5", "Alan": "mac-os-8.1", "Edsger": "mac-os-9.0.4"}
# Typed as a name, and how it looks.
NICKNAMES = {"Edsger": ("Edsger :rocket:", "Edsger 🚀")}
HOST = "Zoë"
STARTUP_ITEMS = ":System Folder:Startup Items:"
WHITE = (255, 255, 255)


def shown(name: str) -> str:
    return NICKNAMES.get(name, (name, name))[1]


def named(blob: bytes, name: str) -> bytes:
    """A MacBinary file with another file name (MacBinary II: name at 1, checksum of the header at 124)."""
    header = bytearray(blob[:128])
    header[1:65] = bytes([len(name)]) + name.encode("mac_roman").ljust(63, b"\0")
    struct.pack_into(">H", header, 124, binascii.crc_hqx(bytes(header[:124]), 0))
    return bytes(header) + blob[128:]


def picture_file() -> bytes:
    """A PICT file of 160 by 120 dots as MacBinary: a yellow sun over a green hill, with the old opcodes that System 6
    has too (Imaging With QuickDraw, appendix A)."""
    def shape(opcode: int, color: int, *rect: int) -> bytes:  # Top, left, bottom, right
        return struct.pack(">BL", 0x0E, color) + struct.pack(">B4h", opcode, *rect)
    frame = struct.pack(">4h", 0, 0, 120, 160)
    body = frame + b"\x11\x01" + b"\x01" + struct.pack(">H", 10) + frame
    body += shape(0x31, 273, 0, 0, 120, 160) + shape(0x51, 69, 15, 90, 65, 140) + shape(0x51, 341, 70, -30, 200, 190) + b"\xFF"
    data = bytes(512) + struct.pack(">H", len(body) + 2) + body
    header = bytearray(128)
    header[65:73] = b"PICTttxt"
    struct.pack_into(">L", header, 83, len(data))
    return named(bytes(header) + data.ljust((len(data) + 127) // 128 * 128, b"\0"), PICTURE)


def install(mac: Mac, program: Path) -> None:
    (program.parent / "picture.bin").write_bytes(picture_file())
    with HFSDisk(mac.disk) as disk:
        # Where the dialog for files shows it first, or after Command-D.
        disk.add_macbinary(":System Folder:" if isinstance(mac, SnowMac) else ":Desktop Folder:", program.parent / "picture.bin")
        if isinstance(mac, SnowMac):
            disk.add_macbinary(":System Folder:", program)
        else:
            # Anything else that opens would lie on top.
            for line in disk.listing(STARTUP_ITEMS).splitlines():
                log(f"{mac.id}: {line}")
            disk.empty(STARTUP_ITEMS)
            disk.add_macbinary(STARTUP_ITEMS, program)
            strip = program.parent / "strip.bin"
            if mac.id == "mac-os-9.0.4" and strip.exists():
                disk.add_macbinary(":System Folder:Control Strip Modules:", strip)
    if isinstance(mac, SnowMac):
        mac.start_program(NAME)


def add_speech(mac: Mac, donor: Mac) -> None:
    """Copy the Speech Manager and its small voices from another Mac's disk. SheepShaver, which has them, can't play
    sound: it ends with a bad memory access at the first one, whatever it plays to."""
    donor.prepare()
    extensions = ":System Folder:Extensions:"
    local = mac.dir / "speech.bin"
    with HFSDisk(donor.disk) as disk:
        voices = [line for line in disk.listing(extensions + "Voices:").splitlines() if line.startswith("f")]
    # f  type/creator  resource fork  data fork  month  day  year  name
    small = [line.split(None, 7)[7] for line in voices if sum(map(int, line.split()[2:4])) < 300_000]
    log(f"Voices: {small} of {len(voices)}")
    with HFSDisk(mac.disk) as disk:
        disk._run("hmkdir", extensions + "Voices")
    for path in ["Speech Manager", "MacinTalk 3", *(f"Voices:{name}" for name in small)]:
        with HFSDisk(donor.disk) as disk:
            disk.save_macbinary(extensions + path, local)
        with HFSDisk(mac.disk) as disk:
            disk.add_macbinary(extensions + path.rpartition(":")[0], local)


def join(mac: Mac, name: str, room: Server) -> None:
    enter_room(mac, name)
    room.wait_for(f"{shown(name)} joined", 30)
    time.sleep(4)
    mac.screenshot("joined")


def enter_room(mac: Mac, name: str) -> None:
    """Enter the first room as soon as the program shows it."""
    if isinstance(mac, SnowMac):
        time.sleep(60)  # Its screen is scaled, so there is no fixed place to look at
    else:
        # The empty part of the window with the rooms, beside the button.
        wait_until(f"{mac.id} to show the rooms", lambda: mac.shows(200, 250, WHITE) and mac.shows(300, 250, WHITE), 240)
    time.sleep(8)  # The room's name comes after a few seconds
    mac.screenshot("rooms")
    mac.type(NICKNAMES.get(name, (name, name))[0])
    mac.screenshot("name")
    mac.key("Return")


def say(mac: Mac, text: str, room: Server, expected: str, patience: float = 20) -> None:
    since = room.size()
    mac.type(text)
    mac.key("Return")
    room.wait_for(expected, patience, since)


def write_directly(sender: Mac, receiver: Mac, people: List[str], room: Server) -> bool:
    """Grace double-clicks Alan in the list and writes to Alan alone. A window opens there by itself, and Alan answers."""
    ok = True
    row = 1 + sorted(people).index("Alan")  # After the computer, which also stands for its user
    sender.click(400, 44 + 17 * row + 8)
    time.sleep(1)
    sender.screenshot("selected")
    sender.click(400, 44 + 17 * row + 8, 2)
    time.sleep(2)
    sender.type("Nobody else can read this.")
    sender.key("Return")
    try:
        # A part of the new window that is outside the room's window
        wait_until(f"{receiver.id} to open a window for it", lambda: receiver.shows(555, 340, WHITE), 30)
    except Exception as error:
        log(f"PROBLEM {error}")
        ok = False
    time.sleep(1)
    receiver.screenshot("direct-arrived")
    receiver.click(450, 340)
    receiver.type("Good, a secret!")
    receiver.key("Return")
    time.sleep(5)
    for mac in (sender, receiver):
        mac.screenshot("direct")
    if "Nobody else" in room.text() or "a secret" in room.text():
        log("PROBLEM: the room shows a message to one person")
        ok = False
    sender.click(150, 200)  # Back to the room
    return ok


def people_list(mac: Mac, name: str) -> bytes:
    """What the list of people looks like, also on a screenshot."""
    return subprocess.run(["convert", str(mac.screenshot(name)), "-crop", "130x150+355+44", "+repage", "-depth", "8", "rgb:-"],
                          check=True, capture_output=True).stdout


def notice_writers(macs: Dict[str, Mac], room: Server) -> bool:
    """Grace writes: the list of the others says so until the message is there. The message names Alan, who sees
    the name in bold."""
    ok = True
    others = {name: mac for name, mac in macs.items() if name != "Grace" and not isinstance(mac, SnowMac)}
    time.sleep(10)  # Nobody is writing any more
    before = {name: people_list(mac, "nobody-typing") for name, mac in others.items()}
    macs["Grace"].type("Hello @Alan, how")
    time.sleep(3)
    for name, mac in others.items():
        if people_list(mac, "typing") == before[name]:
            log(f"PROBLEM {name}: the list does not say that Grace is writing")
            ok = False
    for name, mac in macs.items():
        if isinstance(mac, SnowMac):
            mac.screenshot("typing")
    say(macs["Grace"], " are you?", room, "Grace: Hello @Alan, how are you?")
    time.sleep(3)
    for name, mac in others.items():
        if people_list(mac, "mentioned") != before[name]:
            log(f"PROBLEM {name}: the list still says that Grace is writing")
            ok = False
    return ok


def change_name(mac: Mac, room: Server) -> bool:
    """Grace takes another name for the open room, and then the old one again."""
    for name, before in (("Hopper", "Grace"), ("Grace", "Hopper")):
        since = room.size()
        mac.key("alt+r")
        time.sleep(12)  # The list of rooms is made anew
        mac.key("alt+a")
        mac.type(name)
        mac.screenshot("other-name")
        mac.key("Return")
        room.wait_for(f"{before} left", 30, since)
        room.wait_for(f"{name} joined", 30, since)
        say(mac, f"Now I am {name}", room, f"{name}: Now I am {name}")
        mac.screenshot("renamed")
    return True


def click_smiley_twice(mac: Mac) -> bool:
    """The first click opens the palette, the second closes it."""
    looks = []
    for name in ("palette-none", "palette-by-click", "palette-closed"):
        if looks:
            mac.click(492, 281)
            time.sleep(3)
        mac.move(250, 420)
        time.sleep(1)
        shot = mac.screenshot(name)
        looks.append(subprocess.run(["convert", str(shot), "-crop", "190x150+150+70", "+repage", "-depth", "8", "rgb:-"],
                                    check=True, capture_output=True).stdout)
    if looks[0] == looks[1] or looks[0] != looks[2]:
        log(f"PROBLEM {mac.id}: a click on the smiley does not open or close the palette")
        return False
    return True


def leave_alone(macs: Dict[str, Mac], room: Server) -> bool:
    """Nobody touches the other Macs for five minutes: Grace's list says so."""
    time.sleep(10)
    before = people_list(macs["Grace"], "nobody-idle")
    for minute in range(6):
        time.sleep(58)
        say(macs["Grace"], f"Minute {minute}", room, f"Grace: Minute {minute}")
    time.sleep(10)
    if people_list(macs["Grace"], "idle") == before:
        log("PROBLEM Grace: nobody is idle")
        return False
    for mac in macs.values():
        if isinstance(mac, SnowMac):
            # Without colors too one must see who is online, idle and away, also in the selected row.
            mac.screenshot("idle")
            mac.click(600, 135)  # Alan, who stays idle
            time.sleep(4)
            mac.screenshot("idle-selected")
    return True


def use_emoji(macs: Dict[str, Mac], room: Server) -> bool:
    """Emoji typed by name and chosen in the palette, and letters that Geneva lacks."""
    ok = True
    for name, mac in macs.items():
        say(mac, "It works :tada: and :fire:", room, f"{shown(name)}: It works 🎉 and 🔥")
        # Not every `:ab:` is a name.
        say(mac, "Address 00:ab:cd:ef:12 :fire:", room, f"{shown(name)}: Address 00:ab:cd:ef:12 🔥")
    for text in ("Zażółć gęślą jaźń, καλημέρα, Привет, café, 10 € 😀👍🏽👩‍💻🇨🇦", "😂😍🤔😎😴🐶🐱🦄🍕☕🍺🚗🚀🌈⭐🎄🎁🏆💾📞💡🔑❤️✅⚠️💯"):
        room.type(text)
    time.sleep(5)
    for name, mac in macs.items():
        mac.screenshot("emoji")
        if isinstance(mac, SnowMac):  # Its screen is scaled
            mac.key("super+e")  # Snow takes Alt for Option
            time.sleep(6)
            mac.screenshot("palette")
            mac.key("Escape")
            continue
        mac.type("Look ")
        mac.key("alt+e")
        time.sleep(3)
        mac.move(132 + 4 + 15 * 5 + 7, 65 + 22 + 15 * 2 + 7)
        time.sleep(1)
        mac.screenshot("palette")
        mac.click(132 + 4 + 24 * 2 + 12, 65 + 12)  # The third group, animals
        time.sleep(3)
        mac.move(132 + 4 + 15 * 5 + 7, 65 + 22 + 15 + 7)
        time.sleep(1)
        mac.screenshot("palette-animals")
        mac.click(132 + 4 + 15 * 5 + 7, 65 + 22 + 15 + 7)
        time.sleep(2)
        mac.type("here")
        mac.screenshot("chosen")
        since = room.size()
        mac.key("Return")
        room.wait_for(f"{shown(name)}: Look ", 20, since)
        line = room.log_path.read_bytes()[since:].decode("utf-8", errors="replace")
        if not any(f"{shown(name)}: Look {chr(code)}here" in line for code in range(0x1F400, 0x1FB00)):
            log(f"PROBLEM {name}: no animal from the palette")
            ok = False
        # A stretch with emoji selected, copied and pasted: nothing may change.
        mac.type(":cat: and :dog:")
        mac.key("alt+a")
        time.sleep(1)
        mac.screenshot("emoji-selected")
        mac.key("alt+x")
        mac.key("alt+v")
        say(mac, "", room, f"{shown(name)}: 🐱 and 🐶")
    return ok


def use_styles(macs: Dict[str, Mac], away: List[str], room: Server) -> bool:
    """Bold, italic and underlined words with the keys, and a red one from the submenu, which all other Macs must show."""
    ok = True
    new_page(room)  # Emoji can be red too
    for name, mac in macs.items():
        command = "super" if isinstance(mac, SnowMac) else "alt"
        for word, key in (("bold", "b"), ("italic", "i"), ("under", "u")):
            mac.key(f"{command}+{key}")
            mac.type(word)
            mac.key(f"{command}+{key}")
            mac.type(" ")
        mac.screenshot("styles-typed")
        if name in away:
            mac.move(128, 10)
            mac._x(["xdotool", "mousedown", "1"])
            time.sleep(1.5)
            mac._glide((128, 10), (150, 108))
            time.sleep(1)
            mac._glide((150, 108), (250, 108))
            mac._glide((250, 108), (250, 131))
            mac.screenshot("colors")
            mac._x(["xdotool", "mouseup", "1"])
            time.sleep(1)
        say(mac, "end", room, f"{shown(name)}: bold italic under end")
        time.sleep(4)
        for other, receiver in macs.items():
            receiver.screenshot("styles")
            if name in away and other != name and not isinstance(receiver, SnowMac) and not has_red(receiver):
                log(f"PROBLEM {other}: no red word from {name}")
                ok = False
        new_page(room)
    return ok


def use_answers(macs: Dict[str, Mac], away: List[str], room: Server) -> bool:
    """A reply to the newest message with the key for it, and a reaction from the submenu."""
    ok = True
    new_page(room)
    for name, mac in macs.items():
        room.type("Lunch?")
        time.sleep(4)
        try:
            mac.key("super+y" if isinstance(mac, SnowMac) else "alt+y")
            mac.type("Su")
            mac.screenshot("reply-typed")
            say(mac, "re", room, f"{shown(name)}: (to {HOST}: “Lunch?”) Sure")
            if name in away:
                since = room.size()
                room.type("Pizza?")
                time.sleep(4)
                mac.move(172, 10)
                mac._x(["xdotool", "mousedown", "1"])
                time.sleep(1.5)
                mac._glide((172, 10), (192, 91))
                time.sleep(1)
                mac._glide((192, 91), (400, 91))
                mac._glide((400, 91), (400, 139))
                mac.screenshot("react-menu")
                mac._x(["xdotool", "mouseup", "1"])
                room.wait_for(f"{shown(name)} reacted 🎉 to {HOST}: “Pizza?”", 20, since)
        except Exception as error:
            log(f"PROBLEM {name}: {error}")
            ok = False
    time.sleep(4)
    for mac in macs.values():
        mac.screenshot("answers")
    return ok


def use_pictures(macs: Dict[str, Mac], room: Server, work: Path) -> bool:
    """A picture from the computer, which must survive scrolling and selecting, then one from each Mac."""
    ok = True
    new_page(room)
    photo = work / "photo.png"
    subprocess.run(["convert", "-size", "600x400", "gradient:blue-yellow", "-fill", "#00FF00", "-draw", "circle 300,200 300,60", str(photo)],
                   check=True)
    room.type(f"/picture {photo}")
    time.sleep(25)  # 30 KB for a Mac with colors
    for name, mac in macs.items():
        mac.screenshot("picture")
        if not isinstance(mac, SnowMac) and count_green(mac) < 1500:
            log(f"PROBLEM {name}: the picture is not there")
            ok = False
    for text in ("One", "Two", "Three"):
        room.type(text)
    time.sleep(5)
    for name, mac in macs.items():
        mac.screenshot("picture-scrolled")
        mac.key("super+a" if isinstance(mac, SnowMac) else "alt+a")
        if not isinstance(mac, SnowMac):  # Its screen is scaled
            mac.move(40, 60)
            mac._x(["xdotool", "mousedown", "1"])
            time.sleep(0.5)
            mac._glide((40, 60), (200, 250))
            mac._x(["xdotool", "mouseup", "1"])
            time.sleep(1)
            mac.screenshot("picture-selected")
            if count_green(mac) < 1000:
                log(f"PROBLEM {name}: the picture is gone after selecting over it")
                ok = False
            mac.click(150, 288)
    for name, mac in macs.items():
        size = "320 x 240" if name == "Edsger" else "160 x 120"
        for attempt in range(3):  # An emulator can miss a key or a move of the pointer
            since = room.size()
            paste_screen(mac) if name == "Edsger" else choose_picture(mac)
            try:
                room.wait_for(f"{shown(name)}: [Picture, {size}]", 45, since)
                break
            except Exception as error:
                log(f"{name}, attempt {attempt + 1}: {error}")
                mac.screenshot("picture-failed")
                mac.key("Escape")
                time.sleep(1)
                mac.key("super+a" if isinstance(mac, SnowMac) else "alt+a", "BackSpace")  # What was typed or pasted instead
        else:
            log(f"PROBLEM {name}: sent no picture")
            ok = False
        time.sleep(20)
        for other in macs.values():
            other.screenshot(f"picture-from-{name.lower()}")
            if name != "Edsger" and not isinstance(other, SnowMac) and count_sky(other) < 5000:
                log(f"PROBLEM {name}: the picture looks wrong on another Mac")
                ok = False
    return ok


def send_file(sender: Mac, receiver: Mac, room: Server, row: int) -> bool:
    """Grace sends Alan a file in their own window. The receiving program has compared its checksum when it says that all arrived."""
    sender.click(400, 44 + 17 * (1 + row) + 8, 2)  # The computer comes first
    time.sleep(2)
    ok = True
    try:
        since = room.size()
        sender.key("alt+f")
        time.sleep(4)
        sender.key("alt+d")  # The desktop
        time.sleep(3)
        sender.type(PICTURE[:2].lower())
        time.sleep(1)
        sender.screenshot("file-choose")
        sender.key("Return")
        room.wait_for("A file was offered", 30, since)
        time.sleep(4)
        for mac in (sender, receiver):
            mac.screenshot("file-offered")
        receiver.click(450, 340)  # The window that opened for the first message
        time.sleep(1)
        receiver.key("alt+s")
        time.sleep(4)
        receiver.screenshot("file-save")
        receiver.type("Got It")
        receiver.key("Return")
        room.wait_for("A file has arrived", 90, since)
        time.sleep(4)
    except Exception as error:
        log(f"PROBLEM {sender.id}: {error}")
        ok = False
    for mac in (sender, receiver):
        mac.screenshot("file-done")
        mac.click(150, 200)  # Back to the room
    return ok


def paste_screen(mac: Mac) -> None:
    """Put a picture of the screen on the clipboard (Command-Control-Shift-3) and paste it."""
    held = ("alt", "ctrl", "shift")
    for key in held:
        mac._x(["xdotool", "keydown", key])
        time.sleep(0.3)
    mac.key("3")
    time.sleep(0.5)
    for key in reversed(held):
        mac._x(["xdotool", "keyup", key])
    time.sleep(5)
    mac.key("alt+v")


def choose_picture(mac: Mac) -> None:
    """Send the picture file with Chat > Send Picture."""
    scale = 800 / 512 if isinstance(mac, SnowMac) else 1  # How large Snow shows the Mac's screen
    menu, item = (int(172 * scale), int(10 * scale)), (int(192 * scale), int(59 * scale))
    mac._glide((int(172 * scale), int(100 * scale)), menu)  # Snow can miss a single move
    time.sleep(1)
    mac._x(["xdotool", "mousedown", "1"])
    time.sleep(1.5)
    mac._glide(menu, item)
    mac.screenshot("picture-menu")
    mac._x(["xdotool", "mouseup", "1"])
    time.sleep(4)
    if not isinstance(mac, SnowMac):
        mac.key("alt+d")  # The desktop
    time.sleep(3)
    mac.type(PICTURE[:2].lower())
    time.sleep(1)
    mac.screenshot("picture-file")
    mac.key("Return")


def count_green(mac: Mac) -> int:
    """The dots of pure green in the transcript."""
    return count_dots(mac, lambda red, green, blue: red < 60 and green > 180 and blue < 60)


def count_sky(mac: Mac) -> int:
    """The dots in the blue of the sky of the picture file."""
    return count_dots(mac, lambda red, green, blue: red < 60 and 110 < green < 200 and blue > 200)


def count_dots(mac: Mac, matches: Callable[[int, int, int], bool]) -> int:
    pixels = mac.pixels()
    return sum(matches(*pixels[i:i + 3])
               for y in range(45, 265) for i in range(((y - MENU_BAR_ROWS) * mac.width + 12) * 3, ((y - MENU_BAR_ROWS) * mac.width + 320) * 3, 3))


def new_page(room: Server) -> None:
    for _ in range(20):
        room.type("Next")
    time.sleep(6)


def has_red(mac: Mac) -> bool:
    """Whether some dots in the transcript have the red of a message."""
    pixels = mac.pixels()
    dots = 0
    for y in range(45, 265):
        row = (y - MENU_BAR_ROWS) * mac.width * 3
        for x in range(12, 320):
            red, green, blue = pixels[row + x * 3:row + x * 3 + 3]
            dots += red > 180 and green < 50 and blue < 50
    return dots > 15


def fill_up(macs: Dict[str, Mac], room: Server) -> bool:
    """Many long messages: the program forgets the oldest lines and goes on. The forward Delete key deletes."""
    for number in range(40):
        room.type("\U0001FAE9" * 450 if number % 20 == 0 else f"{number} " + "All work and no play " * 23)  # No picture of this emoji
        time.sleep(1)
    time.sleep(20)
    ok = True
    for name, mac in macs.items():
        mac.screenshot("full")
        try:
            if isinstance(mac, SnowMac):
                say(mac, "Still here", room, f"{shown(name)}: Still here", 120)
            else:
                mac.type("Still herex")
                mac.key("Left")
                mac.key("Delete")
                say(mac, "!", room, f"{shown(name)}: Still here!")
        except Exception as error:
            log(f"PROBLEM {name}: {error}")
            ok = False
        mac.screenshot("full-later")
    return ok


def find_link(mac: Mac) -> Optional[Tuple[int, int]]:
    """A dot of a line under a link in the transcript, where the window opens: blue, and blue beside it."""
    pixels = mac.pixels()
    for y in range(45, 265):
        row = (y - MENU_BAR_ROWS) * mac.width * 3
        run = 0
        for x in range(12, 320):
            red, green, blue = pixels[row + x * 3:row + x * 3 + 3]
            run = run + 1 if red < 60 and green < 60 and blue > 150 else 0
            if run == 20:
                return x, y - 3
    return None


def show_menu(mac: Mac, x: int, y: int, name: str) -> None:
    """Hold Control and the button for a picture of the menu, and let go without a choice."""
    mac.move(x, y)
    mac._x(["xdotool", "keydown", "ctrl"])
    time.sleep(0.5)  # Basilisk II passes on the button before the keys
    mac._x(["xdotool", "mousedown", "1"])
    time.sleep(1.5)
    mac.screenshot(name)
    mac.move(x - 30, y - 20)
    mac._x(["xdotool", "mouseup", "1", "keyup", "ctrl"])
    time.sleep(1)


def save_sound(raw: bytes, to: Path) -> int:
    """Save 16-bit stereo sound at 44,100 Hz as a small WAV file. Returns how loud it gets, up to 32,767."""
    frames = [frame[0] for frame in struct.iter_unpack(">hh", raw[:len(raw) // 4 * 4])][::4]
    with wave.open(str(to), "wb") as file:
        file.setnchannels(1)
        file.setsampwidth(1)
        file.setframerate(11025)
        file.writeframes(bytes((level >> 8) + 128 for level in frames))
    loudest = max((abs(level) for level in frames), default=0)
    log(f"{to.name}: {len(frames) / 11025:.1f} s of sound, loudest {loudest}")
    return loudest


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--aft", type=Path, required=True)
    parser.add_argument("--program", type=Path, default=PROGRAM, help="AfterTalk Chat as MacBinary")
    parser.add_argument("--print-screenshots", action="store_true", help="also write screenshots to the log as base64")
    parser.add_argument("--sound", action="store_true", help="let Mac OS 8.1 speak and record it")
    parser.add_argument("people", nargs="*", help=f"default: {' '.join(PEOPLE)}")
    args = parser.parse_args()
    names = args.people or list(PEOPLE)
    shots, work = ROOT / "shots" / "app", ROOT / "work" / "app"
    shutil.rmtree(shots, ignore_errors=True)
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)
    program = work / "program.bin"
    program.write_bytes(named(args.program.read_bytes(), NAME))
    strip = args.program.parent / "AfterTalkChatStrip.bin"
    if strip.exists():
        (work / "strip.bin").write_bytes(named(strip.read_bytes(), "AfterTalk Chat Strip"))
    ok = True
    macs: Dict[str, Mac] = {}
    with Network("afta") as network:
        room = Server("chat room", [str(args.aft.resolve()), "--log-level", "debug", "chat", "serve", "--name", ROOM, "--join", "--computer-name", HOST,
                                    "--interface", network.add_host_port("ch")], work / "room.log", takes_input=True)
        try:
            room.wait_for("is open", 30)
            for index, name in enumerate(names):
                kind = SnowMac if PEOPLE[name] == "system-6.0.8" else Mac
                macs[name] = kind(PEOPLE[name], network, work, ROOT / "assets", shots, 70 + index)
                if name == "Alan" and args.sound:
                    macs[name].sound = macs[name].dir / "sound.raw"
                macs[name].prepare()
                install(macs[name], program)
                if macs[name].sound:
                    add_speech(macs[name], Mac("mac-os-9.0.4", network, work / "donor", ROOT / "assets", shots, 79))
                macs[name].boot()
            for name in names:
                try:
                    join(macs[name], name, room)
                except Exception as error:  # The others can still show something
                    log(f"PROBLEM {name}: {error}")
                    macs[name].screenshot("not-joined")
                    ok = False
            joined = [name for name in names if f"{shown(name)} joined" in room.text()]
            for name in joined:
                say(macs[name], f"Hello from {macs[name].id}!", room, f"{shown(name)}: Hello from {macs[name].id}!")
            for name in joined[:2]:
                say(macs[name], "/me waves", room, f"* {shown(name)} waves")
            time.sleep(3)
            for name in joined:
                macs[name].screenshot("talked")
            if "Alan" in joined and "Grace" in joined:
                if not notice_writers({name: macs[name] for name in joined}, room):
                    ok = False
                if not write_directly(macs["Grace"], macs["Alan"], joined, room):
                    ok = False
                # In the background, the program blinks in the menu bar.
                away = [name for name in ("Alan", "Edsger") if name in joined]
                for name in away:
                    macs[name].click(600, 400)
                time.sleep(2)
                say(macs["Grace"], "Alan, are you there?", room, "Grace: Alan, are you there?")
                time.sleep(2)  # Without sound, the alert sound flashes the whole menu bar
                looks: Dict[str, set] = {name: set() for name in away}
                for pause in (0.2, 0.33, 0.47, 0.1, 0.6, 0.27, 0.4, 0.15):  # Not in step with the blinking
                    for name in away:
                        shot = macs[name].screenshot("background")
                        looks[name].add(subprocess.run(
                            ["convert", str(shot), "-crop", MENU_ICON[macs[name].id], "+repage", "-depth", "8", "rgb:-"],
                            check=True, capture_output=True).stdout)
                    time.sleep(pause)
                for name in away:
                    if len(looks[name]) < 2:
                        log(f"PROBLEM {name}: the icon in the menu bar does not blink")
                        ok = False
                # It still receives, and says so when it comes back.
                say(macs["Grace"], "One more", room, "Grace: One more")
                time.sleep(3)
                for name in away:
                    macs[name].screenshot("background-later")
                    if name == "Edsger":
                        macs[name].click(40, 468)  # Our module in the Control Strip
                        time.sleep(3)
                    else:
                        macs[name].click(150, 200)
                    time.sleep(1)
                    say(macs[name], "I am back", room, f"{shown(name)}: I am back")
                    macs[name].screenshot("back")
                # Messages read aloud: the last item of the Chat menu. Mac OS 9.0.4 has it too, but SheepShaver
                # without sound stops for ever at the first word.
                speaker = macs["Alan"]
                if speaker.sound:
                    speaker.choose_menu((172, 10), (192, 194), "speak")
                    time.sleep(5)
                    before = speaker.sound.stat().st_size if speaker.sound.exists() else 0
                    for text in ("This is a test", "And one more [[volm 0]] test"):
                        say(macs["Grace"], text, room, f"Grace: {text}")
                    time.sleep(12)
                    spoken = speaker.sound.read_bytes()[before:] if speaker.sound.exists() else b""
                    if save_sound(spoken, shots / "spoken.wav") < 500:
                        log(f"PROBLEM {speaker.id}: nothing was spoken")
                        ok = False
                    speaker.screenshot("spoken")
                # A word of the conversation, dragged into the field to write in.
                for name in away:
                    mac = macs[name]
                    mac.click(105, 102, 2)
                    time.sleep(1)
                    mac._x(["xdotool", "mousedown", "1"])
                    time.sleep(0.5)
                    mac._glide((105, 102), (100, 288))
                    mac.screenshot("drag")
                    mac._x(["xdotool", "mouseup", "1"])
                    time.sleep(2)
                    mac.screenshot("dropped")
                    since = room.size()
                    mac.key("Return")
                    room.wait_for(f"{shown(name)}: ", 20, since)  # Which word it is depends on who else is there
                # The menu of a Control-click, on the first person.
                for name in away:
                    show_menu(macs[name], 400, 44 + 17 + 8, "menu")  # Below the computer
                if not use_emoji({name: macs[name] for name in joined}, room):
                    ok = False
                if not use_styles({name: macs[name] for name in joined}, away, room):
                    ok = False
                if not use_answers({name: macs[name] for name in joined}, away, room):
                    ok = False
                if not use_pictures({name: macs[name] for name in joined}, room, work):
                    ok = False
                if not send_file(macs["Grace"], macs["Alan"], room, sorted(joined).index("Alan")):
                    ok = False
                # A click on a web address. System 7.5.5 has no Internet Config, so there it stays plain text.
                text = "Look at http://example.com/ (and not at http://)."
                say(macs["Grace"], text, room, f"Grace: {text}")
                time.sleep(3)
                for name in ("Grace", *away):
                    macs[name].screenshot("link")
                # No browser is on these disks, which the program says: error -666 on 8.1, -5012 on 9.0.4.
                for name in away:
                    place = find_link(macs[name])
                    if place is None:
                        log(f"PROBLEM {name}: no link in the window")
                        ok = False
                        continue
                    show_menu(macs[name], *place, "link-menu")
                    macs[name].click(*place)
                    time.sleep(30)
                    macs[name].screenshot("link-clicked")
                    macs[name].key("Return")
            if not fill_up({name: macs[name] for name in joined}, room):
                ok = False
            if len(joined) > 1 and "Grace" in joined and not leave_alone({name: macs[name] for name in joined}, room):
                ok = False
            if "Grace" in joined:
                if not click_smiley_twice(macs["Grace"]) or not change_name(macs["Grace"], room):
                    ok = False
            for name in joined:
                if isinstance(macs[name], SnowMac) or name in ("Alan", "Edsger"):  # These show something else
                    continue
                since = room.size()
                macs[name].key("alt+q")
                room.wait_for(f"{shown(name)} left", 20, since)
                time.sleep(2)
                macs[name].screenshot("quit")
        except Exception:
            ok = False
            log(traceback.format_exc())
            for mac in macs.values():
                mac.screenshot("failure")
        finally:
            for mac in macs.values():
                mac.stop()
                if mac.sound:
                    print("--- The emulator\n" + mac.dir.joinpath("emulator.log").read_text(errors="replace")[-3000:])
            room.stop()
    print("--- The last lines of the room\n" + "\n".join(line[:300] for line in room.text().splitlines()[-40:]))
    if args.print_screenshots:
        print_screenshots(sorted(shots.glob("*.png")) + sorted(shots.glob("*.wav")))
    print("PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
