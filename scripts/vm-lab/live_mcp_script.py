#!/usr/bin/env python3
"""Runs AfterTalk Chat on an emulated Mac (8.1) with AppleScript, through `aft mcp`.

AfterTalk's tools copy the program to the Mac, turn on Program Linking there and send it scripts. Needs the Mac
program from `classic/` (see its README.md).

    sudo python3 scripts/vm-lab/live_mcp_script.py --aft aft-bin/aft
"""

from __future__ import annotations

import argparse
import shutil
import sys
import time
import traceback
from pathlib import Path
from typing import Any, Dict

sys.path.insert(0, str(Path(__file__).resolve().parent))

from live_chat_app import NAME, PROGRAM, ROOM, ROOT, named  # noqa: E402
from live_mac import Mac, Network, Server, log, print_screenshots  # noqa: E402
from live_mcp_chat import MCP  # noqa: E402
from live_tests import APPLE_MENU, ASSISTANT_HOST, MAC_OS_81, boot_to_desktop  # noqa: E402


def drive(mcp: MCP, room: Server, mac: Mac, program: Path, wire: Dict[str, Any]) -> None:
    ana = {**wire, "credentials": {"mode": "password", "password": "xyzzy"}, "target": ASSISTANT_HOST}
    mcp.call("ana_copy_items", ana, local_paths=[str(program)], destination="desktop", copy_and_open=True, timeout_seconds=60)
    time.sleep(15)
    mcp.call("ana_input", ana, action="type", text="Ada")
    mcp.call("ana_input", ana, action="key", key="return", capture_screenshot=True, settle_ms=4000)
    room.wait_for("Ada joined", 30)
    mcp.call("ppc_list_ports", {**wire, "target": "Quadra 650"}, must=False)
    # Exploring
    mac.click(600, 400)
    time.sleep(2)
    mac.choose_menu(APPLE_MENU, MAC_OS_81.control_panels_item, "control-panels")
    mac.wait_stable(3)
    mac.type("file sh")
    time.sleep(2)
    mac.key("alt+o")
    time.sleep(8)
    mac.screenshot("sharing")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--aft", type=Path, required=True)
    parser.add_argument("--program", type=Path, default=PROGRAM)
    parser.add_argument("--print-screenshots", action="store_true", help="also write screenshots to the log as base64")
    args = parser.parse_args()
    aft = args.aft.resolve()
    shots, work = ROOT / "shots" / "script", ROOT / "work" / "script"
    for folder in (shots, work):
        shutil.rmtree(folder, ignore_errors=True)
        folder.mkdir(parents=True)
    program = work / f"{NAME}.bin"
    program.write_bytes(named(args.program.read_bytes(), NAME))
    with Network("afts") as network:
        mac = Mac("mac-os-8.1", network, work, ROOT / "assets", shots, 91)
        room = Server("chat room", [str(aft), "--log-level", "debug", "chat", "serve", "--name", ROOM,
                                    "--interface", network.add_host_port("ch")], work / "room.log")
        mcp = None
        try:
            mac.prepare()
            boot_to_desktop(mac, MAC_OS_81, 180)
            mcp = MCP(aft, shots, work / "mcp.log")
            drive(mcp, room, mac, program, {"transport": {"type": "ethertalk", "interface": network.add_host_port("mc")}})
            print("PASS")
            return 0
        except Exception:
            log("FAILED\n" + traceback.format_exc())
            mac.screenshot("failure")
            return 1
        finally:
            if mcp:
                mcp.stop()
            mac.stop()
            room.stop()
            for path in (work / "mcp.log", work / "room.log"):
                print(f"--- {path.name}\n" + "\n".join(path.read_text(errors="replace").splitlines()[-25:]) if path.exists() else "")
            if args.print_screenshots:
                print_screenshots(sorted(shots.glob("*.png")))


if __name__ == "__main__":
    sys.exit(main())
