#!/usr/bin/env python3
"""A LocalTalk cable with a TashTalk adapter for each path given, as terminal devices.

Each adapter is a simulated PIC12F1840 microcontroller that runs the real firmware (lampmerchant/tashtalk), and they
hear each other over a simulated line, bit by bit. `aft` can't tell them from hardware. Stopping the program unplugs
every adapter at once.

    tashtalk_cable.py /tmp/adapter-a /tmp/adapter-b

Needs the packages gpsim-dev, gputils, g++, pkg-config and libglib2.0-dev. The firmware is GPL-3.0, so it is downloaded
and assembled here and never committed.
"""

import fcntl
import hashlib
import os
import subprocess
import sys
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
CACHE = Path(os.environ.get("AFT_TASHTALK_CACHE", "/var/cache/aft-live/tashtalk"))
COMMIT = "d80c75e16c367d1fc496580de1fb0a481ce128b8"  # The code of v2.1.3; only comments changed since
FIRMWARE = f"https://raw.githubusercontent.com/lampmerchant/tashtalk/{COMMIT}/firmware/one-chip.asm"
FIRMWARE_SHA256 = "2edbe8ab03c56ecbafbf98ca00c5e7fb7a90730625d94a60359341dde4ac3f86"
SOURCES = [HERE / name for name in ("tashtalk_cable.py", "tashtalk_cable.cc", "tashtalk_chip.cc", "tashtalk_chip.h")]


def build() -> Path:
    """Build the firmware and the simulator once for this version of the sources, and return their folder."""
    digest = hashlib.sha256(b"".join(path.read_bytes() for path in SOURCES)).hexdigest()[:16]
    folder = CACHE / digest
    folder.mkdir(parents=True, exist_ok=True)
    with open(folder / "lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if not (folder / "done").exists():
            build_firmware(folder)
            build_simulator(folder)
            (folder / "done").touch()
    return folder


def build_firmware(folder: Path) -> None:
    source = folder / "one-chip.asm"
    with urllib.request.urlopen(FIRMWARE, timeout=60) as response:
        source.write_bytes(response.read())
    if hashlib.sha256(source.read_bytes()).hexdigest() != FIRMWARE_SHA256:
        raise SystemExit(f"{FIRMWARE} is not the expected file")
    subprocess.run(["gpasm", "-w", "2", "-o", "tashtalk.hex", source.name], cwd=folder, check=True)


def build_simulator(folder: Path) -> None:
    glib = subprocess.run(["pkg-config", "--cflags", "--libs", "glib-2.0"], check=True, capture_output=True, text=True)
    compiler = ["g++", "-std=c++17", "-O2"]
    subprocess.run([
        *compiler, "-w", "-shared", "-fPIC", "-I/usr/include/gpsim", "-o", str(folder / "tashtalk_chip.so"),
        str(HERE / "tashtalk_chip.cc"), *glib.stdout.split(), "-lgpsim",
    ], check=True)
    subprocess.run([
        *compiler, "-Wall", "-o", str(folder / "tashtalk_cable"), str(HERE / "tashtalk_cable.cc"), "-ldl", "-lutil",
    ], check=True)


def main() -> None:
    folder = build()
    program = str(folder / "tashtalk_cable")
    os.execv(program, [program, str(folder / "tashtalk_chip.so"), str(folder / "tashtalk.hex"), *sys.argv[1:]])


if __name__ == "__main__":
    main()
