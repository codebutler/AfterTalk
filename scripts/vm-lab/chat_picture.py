#!/usr/bin/env python3
"""Takes the picture of AfterTalk Chat on Mac OS 9 for the website's home page: the conversation of the desktop
app's own screenshot (`ChatRoomService.loadDemo`), typed by people on two emulated Macs.

    sudo python3 scripts/vm-lab/chat_picture.py --aft aft-bin/aft
"""

from __future__ import annotations

import argparse
import os
import shutil
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Dict, List

sys.path.insert(0, str(Path(__file__).resolve().parent))

from live_chat_app import NAME, PROGRAM, ROOT, WHITE, install, join, named, say  # noqa: E402
from live_mac import Mac, Network, Server, print_screenshots, wait_until  # noqa: E402

ROOM = "Lounge"
HOST = "Ada"
STARTUP_PANEL = (0xDD, 0xDD, 0xDD)
MACS = {"Grace": "mac-os-9.0.4", "Alan": "mac-os-8.1"}


def set_clock(hour: int, minute: int) -> None:
    """Let the emulators, which use the computer's local time, start at this time of day."""
    now = datetime.now(timezone.utc)
    behind = (now.hour * 60 + now.minute - hour * 60 - minute) % (24 * 60)
    if behind > 12 * 60:
        behind -= 24 * 60
    sign = "-" if behind < 0 else ""
    os.environ["TZ"] = f"MAC{sign}{abs(behind) // 60}:{abs(behind) % 60:02d}"
    time.tzset()


def wait_for_rooms(mac: Mac) -> None:
    """Wait for the window with the rooms. While the system starts, its panel is white there too, but also
    covers a place below that window."""
    wait_until(f"{mac.id} to start", lambda: mac.shows(200, 250, WHITE) and not mac.shows(140, 300, STARTUP_PANEL), 240)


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
    set_clock(14, 25)
    os.environ["AFTERTALK_NO_TELEMETRY"] = "1"
    macs: Dict[str, Mac] = {}
    booted: List[Mac] = []
    with Network("aftp") as network:
        # The computer's name is above the people.
        command = ["unshare", "--uts", "sh", "-c", 'hostname Studio && exec "$@"', "aft", str(args.aft.resolve()),
                   "chat", "serve", "--name", ROOM, "--nickname", HOST, "--interface", network.add_host_port("ch")]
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
            say(alan, "Ada, did the new ImageWriter ribbon arrive?", room, "Alan: Ada, did")
            time.sleep(70)
            room.type("Yes, and it prints again! 🎉 I put the page in the shared folder.")
            time.sleep(50)
            say(alan, "Nice :thumbsup: I will copy it to the Quadra. :floppy_disk:", room, "Alan: Nice")
            time.sleep(50)
            say(grace, "@Ada can you print one for me too?", room, "Grace: @Ada")
            time.sleep(5)
            for mac in macs.values():
                mac.move(mac.width - 2, mac.height // 2)  # The pointer is not in the way there
                time.sleep(1)
                mac.screenshot("conversation")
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
