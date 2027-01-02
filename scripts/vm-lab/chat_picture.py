#!/usr/bin/env python3
"""Takes the picture of AfterTalk Chat on Mac OS 9 for the website's home page: the conversation of the desktop
app's own screenshot (`ChatRoomService.seedDemo`), typed by people on two emulated Macs. One of them sends the
picture of that screenshot, too.

    sudo python3 scripts/vm-lab/chat_picture.py --aft aft-bin/aft
"""

from __future__ import annotations

import argparse
import os
import shutil
import struct
import subprocess
import sys
import time
from pathlib import Path
from typing import Dict, List

sys.path.insert(0, str(Path(__file__).resolve().parent))

import live_chat_app  # noqa: E402
from live_chat_app import NAME, PICTURE, PROGRAM, ROOT, WHITE, choose_picture, install, join, named, say  # noqa: E402
from live_mac import Mac, Network, Server, print_screenshots, wait_until  # noqa: E402

ROOM = "Lounge"
HOST = "Workshop"
STARTUP_PANEL = (0xDD, 0xDD, 0xDD)
MACS = {"Grace": "mac-os-9.0.4", "Alan": "mac-os-8.1"}


SCREENSHOT = Path(__file__).resolve().parents[2] / "website/public/gui/light/chat-picture.png"
SUNSET = "522x326+126+238"  # Where the picture is in the screenshot, which has two dots for each of the app's


def sunset(file: Path) -> Path:
    subprocess.run(["convert", str(SCREENSHOT), "-crop", SUNSET, "+repage", "-sample", "50%", str(file)], check=True)
    return file


def sunset_for_mac(work: Path) -> bytes:
    """The sunset as a PICT file in MacBinary."""
    picture = work / "sunset.pict"
    subprocess.run(["convert", str(sunset(work / "sunset.png")), "-alpha", "off", "-type", "palette", "-colors", "250", str(picture)], check=True)
    data = picture.read_bytes()
    header = bytearray(128)
    header[65:73] = b"PICTttxt"
    struct.pack_into(">L", header, 83, len(data))
    return named(bytes(header) + data.ljust((len(data) + 127) // 128 * 128, b"\0"), PICTURE)


def wait_for_rooms(mac: Mac) -> None:
    """Wait for the window with the rooms. While the system starts, its panel is white there too, but also
    covers a place below that window."""
    wait_until(f"{mac.id} to start", lambda: mac.shows(200, 250, WHITE) and not mac.shows(140, 300, STARTUP_PANEL), 240)


def show(macs: Dict[str, Mac], name: str) -> None:
    for mac in macs.values():
        mac.move(mac.width - 2, mac.height // 2)  # The pointer is not in the way there
        time.sleep(1)
        mac.screenshot(name)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--aft", type=Path, required=True)
    parser.add_argument("--program", type=Path, default=PROGRAM, help="AfterTalk Chat as MacBinary")
    parser.add_argument("--print-screenshots", action="store_true", help="also write screenshots to the log as base64")
    args = parser.parse_args()
    shots, work = ROOT / "shots" / "picture", ROOT / "work" / "picture"
    for folder in (shots, work):
        shutil.rmtree(folder, ignore_errors=True)
    work.mkdir(parents=True)
    program = work / "program.bin"
    program.write_bytes(named(args.program.read_bytes(), NAME))
    picture = sunset_for_mac(work)
    live_chat_app.picture_file = lambda: picture  # What `install` puts on the desktop
    os.environ["AFTERTALK_NO_TELEMETRY"] = "1"
    macs: Dict[str, Mac] = {}
    booted: List[Mac] = []
    with Network("aftp") as network:
        command = [str(args.aft.resolve()), "chat", "serve", "--name", ROOM, "--join", "--computer-name", HOST, "--interface", network.add_host_port("ch")]
        room = Server("chat room", command, work / "room.log", takes_input=True)
        try:
            room.wait_for("is open", 30)
            for index, (name, kind) in enumerate(MACS.items()):
                macs[name] = Mac(kind, network, work, ROOT / "assets", shots, 80 + index)
                macs[name].prepare()
                install(macs[name], program)
                macs[name].boot()
                booted.append(macs[name])
            grace, alan = macs["Grace"], macs["Alan"]
            wait_for_rooms(grace)
            join(grace, "Grace", room)
            say(grace, "Hello! :wave: Is anyone else on the LAN tonight?", room, "Grace: Hello!")
            time.sleep(40)
            room.type("I am, from my desk.")
            time.sleep(40)
            wait_for_rooms(alan)
            join(alan, "Alan", room)
            say(alan, "/me waves", room, "* Alan waves")
            time.sleep(50)
            say(alan, f"{HOST}, did the new ImageWriter ribbon arrive?", room, f"Alan: {HOST}, did")
            time.sleep(70)
            room.type("Yes, and it prints again! 🎉 I put the page in the shared folder.")
            time.sleep(50)
            say(alan, "Nice :thumbsup: I will copy it to the Quadra. :floppy_disk:", room, "Alan: Nice")
            time.sleep(50)
            grace.key("alt+y")  # Reply
            say(grace, "It goes to the Quadra too.", room, "It goes to the Quadra too.")
            time.sleep(40)
            since = room.size()
            choose_picture(alan)
            room.wait_for("Alan: [Picture", 45, since)
            time.sleep(25)
            show(macs, "conversation")
        except Exception:
            for mac in booted:
                mac.screenshot("failure")
            raise
        finally:
            for mac in macs.values():
                mac.stop()
            room.stop()
            print(room.text()[-3000:])
            if args.print_screenshots:
                print_screenshots(sorted(shots.glob("*.png")))
    return 0


if __name__ == "__main__":
    sys.exit(main())
