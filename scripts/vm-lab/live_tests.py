#!/usr/bin/env python3
"""End-to-end tests: real emulated Classic Macs against real `aft` servers.

Every test boots its own Mac from a pristine disk on its own network, works the
way a person would (Chooser, Finder, Print), and checks files on disk.

    sudo python3 scripts/vm-lab/live_tests.py --aft .build/debug/aft [test ...]
"""

from __future__ import annotations

import argparse
import concurrent.futures
import os
import random
import shutil
import subprocess
import sys
import threading
import time
import traceback
from pathlib import Path
from typing import Callable, Dict, List

sys.path.insert(0, str(Path(__file__).resolve().parent))

from live_mac import (  # noqa: E402
    HFSDisk,
    LiveMacError,
    Mac,
    Network,
    Server,
    log,
    print_screenshots,
    wait_until,
)

SERVER_NAME = "AfterTalk"
VOLUME_NAME = "AfterTalk Shared"
PRINTER_NAME = "AfterTalk LaserWriter"

# System 7.5.5 at 640x480, in screen coordinates.
HARD_DISK_ICON = (597, 50)
UPLOAD_ICON = (597, 100)  # A file on the desktop pushes the Trash down one place
SHARED_VOLUME_ICON = (598, 196)
STICKY_NOTE_CORNER, STICKY_YELLOW = (200, 190), (255, 255, 153)
CHOOSER_FIRST_ROW = (332, 105, 520, 115)


def payload(seed: int, size: int) -> bytes:
    """Repeatable incompressible bytes, covering every byte value."""
    return random.Random(seed).randbytes(size)


class Lab:
    """Everything one test uses: a network, the servers and a Mac."""

    def __init__(self, name: str, index: int, aft: Path, root: Path, cache: Path, shots: Path):
        self.aft = aft
        self.dir = root / name
        shutil.rmtree(self.dir, ignore_errors=True)
        self.share = self.dir / "share"
        self.prints = self.dir / "prints"
        self.share.mkdir(parents=True)
        self.prints.mkdir()
        self.network = Network(f"aft{index}")
        self.shots = shots / name
        self.mac = Mac("system-7.5.5", self.network, self.dir, cache, self.shots, 70 + index)
        self.servers: List[Server] = []

    def __enter__(self) -> "Lab":
        self.network.__enter__()
        self.mac.prepare()
        return self

    def __exit__(self, *_exc) -> None:
        self.mac.stop()
        for server in self.servers:
            server.stop()
        self.network.__exit__()

    def start_file_server(self) -> Server:
        server = Server("file server", [
            str(self.aft), "--log-level", "debug", "afp", "serve", "--name", SERVER_NAME,
            "--volume", f"{self.share}:{VOLUME_NAME}", "--interface", self.network.add_host_port("fs"),
        ], self.dir / "file-server.log")
        self.servers.append(server)
        server.wait_for("ready - listening", 30)
        return server

    def start_printer(self) -> Server:
        server = Server("print server", [
            str(self.aft), "--log-level", "debug", "print", "--interface", self.network.add_host_port("pr"),
            "serve", "--name", PRINTER_NAME, "--no-pdf", "--output-dir", str(self.prints),
        ], self.dir / "print-server.log")
        self.servers.append(server)
        server.wait_for("Press Ctrl+C", 30)
        return server

    # What a person does on the Mac

    def boot(self) -> None:
        self.mac.boot()
        # Stickies is the last thing to open at startup.
        self.mac.wait_colour(*STICKY_NOTE_CORNER, STICKY_YELLOW, 90)
        self.mac.wait_stable(3)
        self.mac.screenshot("desktop")

    def open_chooser(self) -> None:
        self.mac.act(lambda: self.mac.drag((18, 10), (48, 106)))

    def close_chooser(self) -> None:
        self.mac.act(lambda: self.mac.click(100, 70))

    def mount(self, server: Server) -> None:
        mac, start = self.mac, server.size()
        self.open_chooser()
        mac.click(150, 104)
        mac.wait_ink(*CHOOSER_FIRST_ROW)
        mac.screenshot("server-in-chooser")
        mac.click(380, 110)
        mac.act(lambda: mac.key("Return"))
        mac.act(lambda: mac.key("Return"))
        mac.screenshot("volume-list")
        mac.act(lambda: mac.key("Return"))
        server.wait_for(f"OpenVol: '{VOLUME_NAME}'", 30, since=start)
        self.close_chooser()
        mac.screenshot("mounted")

    def shut_down(self) -> None:
        """Shut down from the Finder so the guest writes its disk cache out."""
        self.mac.click(400, 400)
        self.mac.drag((231, 10), (231, 140), shot="shut-down-menu")
        self.mac.wait_power_off()


def expect(condition: bool, message: str) -> None:
    if not condition:
        raise LiveMacError(message)


def expect_same(what: str, actual: bytes, wanted: bytes) -> None:
    if actual != wanted:
        first = next((i for i, (a, b) in enumerate(zip(actual, wanted)) if a != b), min(len(actual), len(wanted)))
        raise LiveMacError(f"{what}: got {len(actual)} bytes, wanted {len(wanted)}, first difference at {first}")
    log(f"{what}: {len(actual)} bytes match")


def test_mount_and_copy(lab: Lab) -> None:
    """Mount in the Chooser, then copy both ways in the Finder, both forks intact."""
    served = {"Hello.txt": b"Hello from AfterTalk\r", "Payload.bin": payload(1, 700_001)}
    for name, data in served.items():
        lab.share.joinpath(name).write_bytes(data)
    data, resource = payload(2, 500_003), payload(3, 40_001)
    with HFSDisk(lab.mac.disk) as disk:
        disk.add_file(":Desktop Folder:", "Upload Me", data, resource)

    server = lab.start_file_server()
    lab.boot()
    lab.mount(server)

    log("Copying the shared volume to the Mac's hard disk")
    lab.mac.act(lambda: lab.mac.drag(SHARED_VOLUME_ICON, HARD_DISK_ICON), 120)
    lab.mac.screenshot("downloaded")

    log("Copying a file from the Mac to the shared volume")
    uploaded, sidecar = lab.share / "Upload Me", lab.share / "._Upload Me"
    lab.mac.act(lambda: lab.mac.drag(UPLOAD_ICON, SHARED_VOLUME_ICON), 120)
    lab.mac.screenshot("uploaded")
    log(f"Share now holds: {sorted((p.name, p.stat().st_size) for p in lab.share.iterdir())}")
    expect(uploaded.is_file(), "The Mac's file never reached the server")
    expect_same("Uploaded data fork", uploaded.read_bytes(), data)
    expect_same("Uploaded resource fork", sidecar.read_bytes() if sidecar.exists() else b"", resource)

    lab.shut_down()
    with HFSDisk(lab.mac.disk) as disk:
        print(disk.listing(f":{VOLUME_NAME}:"))
        for name, wanted in served.items():
            expect_same(f"Downloaded {name}", disk.read_file(f":{VOLUME_NAME}:{name}")[0], wanted)
    server.assert_alive()


def test_print(lab: Lab) -> None:
    """Pick the printer in the Chooser and print the Stickies note with LaserWriter 8."""
    server = lab.start_printer()
    lab.boot()
    mac = lab.mac
    lab.open_chooser()
    mac.click(245, 222)
    mac.wait_ink(*CHOOSER_FIRST_ROW)
    mac.click(390, 110)
    mac.wait_stable()
    mac.screenshot("printer-in-chooser")
    lab.close_chooser()
    mac.screenshot("chooser-closed")
    mac.key("Return")  # "You have changed your current printer"
    mac.wait_stable()
    mac.click(120, 100)
    mac.act(lambda: mac.key("alt+p"))
    mac.screenshot("print-dialog")
    mac.key("Return")
    server.wait_for("Received LaserWriter PAP job", 120)
    mac.screenshot("printed")

    jobs = [path for path in lab.prints.iterdir() if path.is_file()]
    expect(len(jobs) == 1, f"Expected one print job, got {[p.name for p in jobs]}")
    log(f"Received {jobs[0].name}, {jobs[0].stat().st_size} bytes")
    lab.shots.mkdir(parents=True, exist_ok=True)
    page = lab.shots / "printed-page.png"
    subprocess.run(["gs", "-q", "-dSAFER", "-dBATCH", "-dNOPAUSE", "-sDEVICE=pnggray", "-r72",
                    f"-sOutputFile={page}", str(jobs[0])], check=True)
    text = subprocess.run(["gs", "-q", "-dSAFER", "-dBATCH", "-dNOPAUSE", "-sDEVICE=txtwrite",
                           "-sOutputFile=-", str(jobs[0])], check=True, capture_output=True, text=True).stdout
    print(text)
    expect("Welcome to AfterTalk!" in text, "The printed page does not contain the note's text")


def test_disconnect_mid_write(lab: Lab) -> None:
    """Pull the Mac's network cable during an upload; the server and Mac both recover."""
    lab.share.joinpath("Keep.bin").write_bytes(payload(4, 200_000))
    data = payload(5, 6_000_000)
    with HFSDisk(lab.mac.disk) as disk:
        disk.add_file(":Desktop Folder:", "Upload Me", data, b"")

    server = lab.start_file_server()
    lab.boot()
    lab.mount(server)
    mac, upload = lab.mac, lab.share / "Upload Me"

    mac.drag(UPLOAD_ICON, SHARED_VOLUME_ICON)
    # The Finder sets the full length first, so progress is how far the contents match.
    mark = 500_000

    def under_way() -> bool:
        if not upload.exists():
            return False
        with upload.open("rb") as handle:
            handle.seek(mark)
            return handle.read(512) == data[mark:mark + 512]

    wait_until("the upload to be under way", under_way, 120, 0.05)
    mac.set_cable(False)
    unplugged = server.size()
    time.sleep(2)
    partial = upload.read_bytes()
    written = next((i for i, (a, b) in enumerate(zip(partial, data)) if a != b), min(len(partial), len(data)))
    log(f"Unplugged with {written} of {len(data)} bytes on the server")
    expect(written < len(data), "The upload finished before the cable was pulled")
    expect(not any(partial[written:]), "The server holds wrong bytes after the last complete write")
    mac.screenshot("unplugged")

    server.wait_for("nothing heard for", 200, since=unplugged)
    server.assert_alive()
    mac.screenshot("server-gave-up")
    mac.set_cable(True)
    time.sleep(5)
    mac.screenshot("replugged")
    for _ in range(3):
        mac.key("Return")
        mac.wait_stable()
        mac.screenshot("after-return")

    lab.mount(server)
    mac.drag(UPLOAD_ICON, SHARED_VOLUME_ICON)
    time.sleep(3)
    mac.screenshot("replace-partial-file")
    mac.key("Return")
    wait_until("the second upload to finish", lambda: upload.exists() and upload.read_bytes() == data, 90, 1)
    mac.wait_stable()
    mac.screenshot("uploaded-again")
    expect_same("Untouched file", lab.share.joinpath("Keep.bin").read_bytes(), payload(4, 200_000))


def test_explore81(lab: Lab) -> None:
    """Temporary."""
    m = lab.mac
    m.stop(); m = lab.mac = Mac("mac-os-8.1", lab.network, lab.dir, Path("/tmp/aft-assets"), lab.shots, 79); m.prepare()
    with HFSDisk(m.disk) as d:
        d.add_file(":Desktop Folder:", "Upload Me", b"x" * 1000, b"")
        for f in (":", ":System Folder:Apple Menu Items:", ":System Folder:Startup Items:", ":Desktop Folder:", ":System Folder:Extensions:"):
            print(f, d.listing(f))
    lab.start_file_server()
    m.boot()
    time.sleep(35)
    m.drag((18, 10), (48, 124)); time.sleep(5); m.screenshot("chooser")
    m.click(150, 104); time.sleep(5); m.screenshot("click")
    m.key("alt+w"); time.sleep(2); m.screenshot("closed")
    m.click(400, 400); m.drag((181, 10), (181, 100), shot="special"); time.sleep(3); m.screenshot("x")


def test_explore_copy(lab: Lab) -> None:
    """Temporary."""
    for n in ("Hello.txt", "Payload.bin"):
        lab.share.joinpath(n).write_bytes(payload(1, 300_000))
    server = lab.start_file_server(); lab.boot(); lab.mount(server)
    m = lab.mac; vol = (598, 144)
    at = server.size()
    m.drag(vol, HARD_DISK_ICON)
    for _ in range(6):
        m.screenshot("copying"); time.sleep(0.5)
    time.sleep(6); m.screenshot("done")
    print("LOG-DRAG\n" + server.log_path.read_bytes()[at:].decode()[:60000]); at = server.size()
    m.click(*vol, count=2); time.sleep(5); m.screenshot("volume-window")
    m.click(*HARD_DISK_ICON, count=2); time.sleep(5); m.screenshot("disk-window")
    print("LOG-OPEN\n" + server.log_path.read_bytes()[at:].decode()[:30000])


TESTS: Dict[str, Callable[[Lab], None]] = {
    "copy": test_mount_and_copy,
    "print": test_print,
    "explore81": test_explore81,
    "explorecopy": test_explore_copy,
    "disconnect": test_disconnect_mid_write,
}


def run_test(name: str, index: int, args: argparse.Namespace) -> bool:
    threading.current_thread().name = name
    started = time.monotonic()
    lab = Lab(name, index, args.aft.resolve(), args.work, args.cache, args.shots)
    try:
        with lab:
            try:
                TESTS[name](lab)
            except Exception:
                try:
                    lab.mac.screenshot("failure")
                except Exception as error:  # The guest may already be gone
                    log(f"No failure screenshot: {error}")
                raise
    except Exception:
        log("FAILED\n" + traceback.format_exc())
        for path in sorted(lab.dir.glob("*.log")):
            tail = path.read_text(encoding="utf-8", errors="replace").splitlines()[-60:]
            log(f"Last lines of {path.name}:\n" + "\n".join(tail))
        return False
    log(f"PASSED in {time.monotonic() - started:.0f}s")
    return True


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("tests", nargs="*", metavar="test", help=f"tests to run (default: all): {', '.join(TESTS)}")
    parser.add_argument("--aft", type=Path, required=True, help="the aft binary to test")
    parser.add_argument("--work", type=Path, default=Path("/tmp/aft-live"), help="scratch directory")
    parser.add_argument("--cache", type=Path, default=Path("/tmp/aft-assets"), help="downloaded ROMs and disk images")
    parser.add_argument("--shots", type=Path, default=Path("/tmp/aft-live-shots"), help="screenshot directory")
    parser.add_argument("--print-screenshots", action="store_true", help="also write screenshots to the log as base64")
    args = parser.parse_args()
    names = args.tests or list(TESTS)
    for name in names:
        if name not in TESTS:
            parser.error(f"unknown test '{name}'")
    if os.geteuid() != 0:
        parser.error("must run as root to create network interfaces")
    shutil.rmtree(args.shots, ignore_errors=True)

    with concurrent.futures.ThreadPoolExecutor(max_workers=len(names)) as pool:
        futures = [pool.submit(run_test, name, index, args) for index, name in enumerate(names)]
        passed = [future.result() for future in futures]
    if args.print_screenshots:
        print_screenshots(sorted(args.shots.rglob("*.png")))
    for name, ok in zip(names, passed):
        print(f"{'PASS' if ok else 'FAIL'}  {name}: {(TESTS[name].__doc__ or '').strip()}")
    return 0 if all(passed) else 1


if __name__ == "__main__":
    sys.exit(main())
