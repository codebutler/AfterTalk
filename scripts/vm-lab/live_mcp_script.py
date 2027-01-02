#!/usr/bin/env python3
"""Runs AfterTalk Chat on an emulated Mac (8.1) with AppleScript, through `aft mcp`.

AfterTalk's tools copy the program to the Mac and send it scripts. Then they install it in the other two ways of the
guide that AfterTalk gives to assistants (`ClassicChatInstallGuide.swift`): with File Sharing, and from a shared disk.
Needs the Mac program from `classic/` (see its README.md).

    sudo python3 scripts/vm-lab/live_mcp_script.py --aft aft-bin/aft
"""

from __future__ import annotations

import argparse
import json
import shutil
import sys
import time
import traceback
from pathlib import Path
from typing import Any, Dict, List, Tuple

sys.path.insert(0, str(Path(__file__).resolve().parent))

from live_chat_app import NAME, PROGRAM, ROOM, ROOT, named  # noqa: E402
from live_mac import MENU_BAR_ROWS, LiveMacError, Mac, Server, log, print_screenshots  # noqa: E402
from live_mcp_chat import MCP  # noqa: E402
from live_tests import APPLE_MENU, ASSISTANT_HOST, MAC_OS_81, Lab, boot_to_desktop  # noqa: E402

PASSWORD = "secret8"  # At most 8 characters
GUIDE = "aftertalk://guides/install-aftertalk-chat"
FILE = "AfterTalkChat"  # The program's name in the files that Retro68 makes, and the name of the floppy disk
HARD_DISK = "Macintosh HD"


def empty_boxes(mac: Mac) -> List[Tuple[int, int]]:
    """The checkboxes of Mac OS 8 without a mark: 12 dots wide and high, black around light gray."""
    pixels = mac.pixels()

    def level(x: int, y: int) -> int:
        return pixels[((y - MENU_BAR_ROWS) * mac.width + x) * 3]

    return [(x + 6, y + 6) for y in range(MENU_BAR_ROWS, mac.height - 12) for x in range(mac.width - 12)
            if all(level(x + i, y) == 0 == level(x + i, y + 11) for i in range(12))
            and all(level(x + i, y + j) > 200 for i in range(2, 10) for j in range(2, 10))]


def drive(mcp: MCP, room: Server, mac: Mac, program: Path, wire: Dict[str, Any]) -> None:
    ana = {**wire, "credentials": {"mode": "password", "password": "xyzzy"}, "target": ASSISTANT_HOST}
    mcp.call("ana_copy_items", ana, local_paths=[str(program)], destination="desktop", copy_and_open=True, timeout_seconds=60)
    time.sleep(15)
    mcp.call("ana_input", ana, action="type", text="Ada")
    mcp.call("ana_input", ana, action="key", key="return", capture_screenshot=True, settle_ms=4000)
    room.wait_for("Ada joined", 30)
    # Only somebody at the Mac can turn on Program Linking.
    mac.click(600, 400)
    time.sleep(2)
    mac.choose_menu(APPLE_MENU, MAC_OS_81.control_panels_item, "control-panels")
    mac.wait_stable(3)
    mac.type("file sh")
    time.sleep(2)
    mac.key("alt+o")
    time.sleep(8)
    mac.click(280, 197, 2)
    mac.key("alt+a")
    mac.type(PASSWORD)
    mac.click(175, 379)
    time.sleep(20)
    mac.screenshot("sharing")
    # On this disk, not even the owner may link to programs before someone allows it.
    mac.key("alt+w")
    time.sleep(3)
    mac.type("users")
    time.sleep(2)
    mac.key("alt+o")
    time.sleep(8)
    mac.type("own")
    time.sleep(1)
    mac.screenshot("users")
    mac.key("alt+o")
    time.sleep(4)
    mac.choose_menu((422, 195), (422, 212), "owner")  # Identity, Sharing
    time.sleep(2)
    for x, y in empty_boxes(mac)[-1:]:
        mac.click(x, y)
        time.sleep(1)
    mac.screenshot("allowed")
    for _ in range(2):  # The owner, then Users & Groups, which would cover the Chooser later
        mac.key("alt+w")
        time.sleep(3)
    linking = {**wire, "credentials": {"mode": "password", "username": "Owner", "password": PASSWORD}}
    there = {**linking, "target": ASSISTANT_HOST}
    mcp.call("ppc_list_ports", there, must=False)
    mcp.call("ppc_get_dictionary", there, port_name=NAME, must=False)

    def send(event: str, direct: str = "", **more: str) -> str:
        parameters = {**({"----": direct} if direct else {}), **more}
        return mcp.call("ppc_send_event", there, port_name=NAME, event_class="ATch", event_id=event, parameters=parameters,
                        wait_reply=True, must=False)

    send("LRoo")
    send("LPeo")
    send("Send", "Hello from a script")
    send("Send", "Hello again", Room=ROOM)
    time.sleep(3)
    send("Tran")
    send("Leav", "No such room")
    send("Leav")
    send("Join", ROOM, Nick="Ada L")
    # The room allows no empty nickname, so the program keeps the old one and the script hears of it.
    refused = send("Join", ROOM, Nick="   ")
    if "does not allow this name" not in refused:
        raise LiveMacError("A script does not hear that the room refused its nickname")
    if "Ada L" not in send("LPeo"):
        raise LiveMacError("The old nickname is gone")
    # Our own interpreter reads the script before it asks the program for its words.
    mcp.call("applescript_run", linking, script=f'tell application "{NAME}"\nlist people\nend tell',
             default_target=ASSISTANT_HOST, must=False)
    mcp.call("applescript_run", linking, script=f'tell application "{NAME}" to quit', default_target=ASSISTANT_HOST, must=False)
    mac.screenshot("scripted")
    for line in ("Ada: Hello from a script", "Ada: Hello again", "Ada left", "Ada L joined", "Ada L left"):
        room.wait_for(line, 15)


def script(mcp: MCP, linking: Dict[str, Any], text: str) -> None:
    answer = json.loads(mcp.call("applescript_run", linking, script=text, default_target=ASSISTANT_HOST))
    if not answer["ok"]:
        raise LiveMacError(f"The script failed: {text}")


def join(mcp: MCP, room: Server, ana: Dict[str, Any], name: str) -> None:
    """Enter the room in the program that was just opened, and quit it."""
    time.sleep(15)
    mcp.call("ana_input", ana, action="type", text=name)
    mcp.call("ana_input", ana, action="key", key="return", capture_screenshot=True, settle_ms=4000)
    room.wait_for(f"{name} joined", 30)
    mcp.call("ana_input", ana, action="key", key="q", modifiers=["command"])
    room.wait_for(f"{name} left", 30)
    time.sleep(3)


def follow_guide(mcp: MCP, room: Server, lab: Lab, program: Path, wire: Dict[str, Any]) -> None:
    """Install the program with File Sharing, then from a shared disk. `drive` has turned on sharing and linking."""
    guide = mcp.read(GUIDE)
    for tool in ("ana_copy_items", "afp_transfer", "applescript_run", "service_start"):
        if tool not in guide:
            raise LiveMacError(f"The guide does not mention {tool}")
    password = {"mode": "password", "password": "xyzzy"}
    ana = {**wire, "credentials": password, "target": ASSISTANT_HOST}
    owner = {"mode": "password", "username": "Owner", "password": PASSWORD}
    linking = {**wire, "credentials": owner}

    # With File Sharing
    found = json.loads(mcp.call("talk_discover", wire, nbp_type="=", group_by_machine=True))
    address = next(entity["address"] for entity in found["nbp_entities"]
                   if entity["type"] == "AFPServer" and entity["object"] == ASSISTANT_HOST)
    packed = {"kind": "archive", "source": {"kind": "local", "path": str(program)}}
    original = json.loads(mcp.call("afp_stat", target=packed))
    there = {"transport": {**wire["transport"], "host": address}, "credentials": owner}
    session = json.loads(mcp.call("afp_connect", there))["session_id"]
    mcp.call("afp_volumes", session_id=session, action="list")
    copy = {"kind": "afp", "session_id": session, "volume": HARD_DISK, "path": f"/{FILE}"}
    mcp.call("afp_transfer", source=packed, destination=copy)
    copied = json.loads(mcp.call("afp_stat", target=copy))
    for field in ("file_type", "creator", "data_fork_bytes", "resource_fork_bytes"):
        if copied[field] != original[field]:
            raise LiveMacError(f"{field} of the copy is {copied[field]}, not {original[field]}")
    mcp.call("afp_disconnect", session_id=session)
    script(mcp, linking, f'tell application "Finder" to open item "{HARD_DISK}:{FILE}"')
    join(mcp, room, ana, "Grace")

    # From a shared disk, which a person opens in the Chooser
    disk = {"image_path": str(program.with_suffix(".dsk"))}
    on_disk = {"kind": "disk_image", "source": {"kind": "local", "path": disk["image_path"]}, "path": f"/{FILE}/{FILE}"}
    if json.loads(mcp.call("afp_stat", target=on_disk))["creator"] != original["creator"]:
        raise LiveMacError("The disk image does not have the program")
    mcp.call("service_start", kind="afp_server", config={
        **wire, "server_name": "AfterTalk Chat Disk", "enable_tcp": False, "volumes": [disk]})
    lab.mount(mcp, FILE)
    # In place of the person's drag to the hard disk. A copy of the program is there already.
    script(mcp, linking, f'tell application "Finder" to make new folder at disk "{HARD_DISK}" with properties {{name:"Chat"}}')
    script(mcp, linking, f'tell application "Finder" to duplicate item "{FILE}:{FILE}" to folder "{HARD_DISK}:Chat"')
    script(mcp, linking, f'tell application "Finder" to open item "{HARD_DISK}:Chat:{FILE}"')
    join(mcp, room, ana, "Alan")

    mcp.call("service_start", kind="chat", config={**wire, "room": "Lounge"})


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--aft", type=Path, required=True)
    parser.add_argument("--program", type=Path, default=PROGRAM)
    parser.add_argument("--print-screenshots", action="store_true", help="also write screenshots to the log as base64")
    args = parser.parse_args()
    aft = args.aft.resolve()
    shutil.rmtree(ROOT / "shots" / "script", ignore_errors=True)
    lab = Lab("script", MAC_OS_81, 21, aft, ROOT / "work", ROOT / "assets", ROOT / "shots")
    shots, work, mac = lab.shots, lab.dir, lab.mac
    shots.mkdir(parents=True, exist_ok=True)
    program = work / f"{NAME}.bin"
    program.write_bytes(named(args.program.read_bytes(), NAME))
    with lab:
        network = lab.network
        room = Server("chat room", [str(aft), "--log-level", "debug", "chat", "serve", "--name", ROOM,
                                    "--interface", network.add_host_port("ch")], work / "room.log")
        mcp = None
        try:
            boot_to_desktop(mac, MAC_OS_81, 180)
            mcp = MCP(aft, shots, work / "mcp.log")
            wire = {"transport": {"type": "ethertalk", "interface": network.add_host_port("mc")}}
            drive(mcp, room, mac, program, wire)
            follow_guide(mcp, room, lab, args.program.resolve(), wire)
            print("PASS")
            return 0
        except Exception:
            log("FAILED\n" + traceback.format_exc())
            mac.screenshot("failure")
            return 1
        finally:
            if mcp:
                mcp.stop()
            room.stop()
            for path in (work / "mcp.log", work / "room.log"):
                print(f"--- {path.name}\n" + "\n".join(path.read_text(errors="replace").splitlines()[-25:]) if path.exists() else "")
            if args.print_screenshots:
                print_screenshots(sorted(shots.glob("*.png")))


if __name__ == "__main__":
    sys.exit(main())
