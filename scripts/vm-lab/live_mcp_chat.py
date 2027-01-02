#!/usr/bin/env python3
"""Puts a program on an emulated Mac and drives it through `aft mcp`, the way an AI assistant does.

Nothing but the start of the emulator touches the Mac from outside: the program is copied, opened, looked
at, used and quit with AfterTalk's own tools.

    sudo python3 scripts/vm-lab/live_mcp_chat.py --aft aft-bin/aft --probe ChatProbe.bin
"""

from __future__ import annotations

import argparse
import base64
import json
import queue
import shutil
import subprocess
import sys
import threading
import time
import traceback
from pathlib import Path
from typing import Any, Dict, Optional

sys.path.insert(0, str(Path(__file__).resolve().parent))

from live_chat_probe import PROBE, ROOM, ROOT, application  # noqa: E402
from live_mac import LiveMacError, Mac, Network, Server, log, print_screenshots, wait_until  # noqa: E402
from live_tests import ASSISTANT_HOST, MAC_OS_81, boot_to_desktop  # noqa: E402


class MCP:
    """A client of `aft mcp` on its standard input and output: one JSON-RPC message per line."""

    def __init__(self, aft: Path, shots: Path, log_path: Path):
        self.shots, self.log_path = shots, log_path
        self._errors = log_path.open("wb")
        self.process = subprocess.Popen([str(aft), "--log-level", "debug", "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self._errors)
        self._answers: "queue.Queue[Dict[str, Any]]" = queue.Queue()
        self._number = 0
        self._shot = 0
        threading.Thread(target=self._read, daemon=True).start()
        self._request("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                     "clientInfo": {"name": "live-test", "version": "1"}})
        self._send({"jsonrpc": "2.0", "method": "notifications/initialized"})

    def _read(self) -> None:
        for line in self.process.stdout:
            self._answers.put(json.loads(line))

    def _send(self, message: Dict[str, Any]) -> None:
        self.process.stdin.write(json.dumps(message).encode() + b"\n")
        self.process.stdin.flush()

    def _request(self, method: str, params: Dict[str, Any], timeout: float = 90) -> Dict[str, Any]:
        self._number += 1
        self._send({"jsonrpc": "2.0", "id": self._number, "method": method, "params": params})
        deadline = time.monotonic() + timeout
        while True:
            answer = self._answers.get(timeout=max(0.1, deadline - time.monotonic()))
            if answer.get("id") == self._number:
                return answer

    def call(self, tool: str, arguments: Optional[Dict[str, Any]] = None, must: bool = True, **more: Any) -> str:
        """Use a tool. Writes what it says to the log and keeps its pictures. Returns the text."""
        arguments = {**(arguments or {}), **more}
        started = time.monotonic()
        try:
            answer = self._request("tools/call", {"name": tool, "arguments": arguments})
        except queue.Empty:
            raise LiveMacError(f"{tool} gave no answer") from None
        result = answer.get("result", {})
        texts = [part["text"] for part in result.get("content", []) if part["type"] == "text"]
        for part in result.get("content", []):
            if part["type"] == "image":
                self._shot += 1
                self.shots.joinpath(f"mcp-{self._shot:02d}-{tool}.png").write_bytes(base64.b64decode(part["data"]))
                texts.append(f"[picture {self._shot}]")
        text = "\n".join(texts) or json.dumps(answer.get("error", ""))
        failed = "error" in answer or result.get("isError", False)
        shown = {key: value for key, value in arguments.items() if key not in ("transport", "credentials")}
        log(f"MCP {tool} {json.dumps(shown)} took {time.monotonic() - started:.1f}s{' and FAILED' if failed else ''}:\n{text[:1800]}")
        if failed and must:
            raise LiveMacError(f"{tool} failed")
        return text

    def read(self, uri: str) -> str:
        """The text of a resource."""
        answer = self._request("resources/read", {"uri": uri})
        if "error" in answer:
            raise LiveMacError(f"{uri}: {answer['error']}")
        return answer["result"]["contents"][0]["text"]

    def size(self) -> int:
        return self.log_path.stat().st_size

    def wait_for(self, needle: str, timeout: float, since: int = 0) -> None:
        """Wait for a line in the log of `aft mcp`, which also has what its services say."""
        wait_until(f"aft mcp to log '{needle}'", lambda: needle.encode() in self.log_path.read_bytes()[since:], timeout)

    def stop(self) -> None:
        try:
            self.process.stdin.close()
        except BrokenPipeError:
            pass  # It died before it read the last request.
        try:
            self.process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.process.kill()
        self._errors.close()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--aft", type=Path, required=True)
    parser.add_argument("--probe", type=Path, default=PROBE)
    parser.add_argument("--print-screenshots", action="store_true", help="also write screenshots to the log as base64")
    args = parser.parse_args()
    aft = args.aft.resolve()
    shots, work = ROOT / "shots" / "mcp", ROOT / "work" / "mcp"
    for folder in (shots, work):
        shutil.rmtree(folder, ignore_errors=True)
        folder.mkdir(parents=True)
    with Network("aftm") as network:
        mac = Mac("mac-os-8.1", network, work, ROOT / "assets", shots, 90)
        room = Server("chat room", [str(aft), "--log-level", "debug", "chat", "serve", "--name", ROOM,
                                    "--interface", network.add_host_port("ch")], work / "room.log")
        mcp = None
        try:
            mac.prepare()
            boot_to_desktop(mac, MAC_OS_81, 180)
            mcp = MCP(aft, shots, work / "mcp.log")
            network_port = {"type": "ethertalk", "interface": network.add_host_port("mc")}
            drive(mcp, room, mac, args.probe.read_bytes(), work, {"transport": network_port})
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


def drive(mcp: MCP, room: Server, mac: Mac, blob: bytes, work: Path, wire: Dict[str, Any]) -> None:
    mcp.call("talk_discover", wire, must=False)
    mcp.call("ana_discover", wire)
    # The client 3.6.1 on this disk has this password.
    ana = {**wire, "credentials": {"mode": "password", "password": "xyzzy"}, "target": ASSISTANT_HOST}
    mcp.call("ana_command", ana, action="inventory", must=False)

    program = work / "Alan 30 3.bin"
    program.write_bytes(application(blob, "Alan 30 3"))
    mcp.call("ana_copy_items", ana, local_paths=[str(program)], destination="desktop", copy_and_open=True, timeout_seconds=60)
    room.wait_for("Alan joined", 60)
    time.sleep(10)
    mcp.call("ana_screenshot", ana, must=False)
    mcp.call("ana_input", ana, action="key", key="q", modifiers=["command"], capture_screenshot=True, settle_ms=3000, must=False)
    room.wait_for("Alan left", 30)

    # The next build replaces the last one, and runs.
    start = room.size()
    mcp.call("ana_copy_items", ana, local_paths=[str(program)], destination="desktop", conflict_policy="replace",
             copy_and_open=True, timeout_seconds=60)
    room.wait_for("Alan joined", 60, since=start)

    # File sharing and Program Linking are off on a new Mac, and only its owner can turn them on.
    mcp.call("ana_command", ana, action="launch", params={"app": "File Sharing"}, must=False)
    time.sleep(6)
    mcp.call("ana_screenshot", ana, must=False)


if __name__ == "__main__":
    sys.exit(main())
