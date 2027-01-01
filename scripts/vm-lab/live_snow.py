"""Drives an emulated Macintosh SE/30 with System 6.0.8 in Snow, on the private network of live_mac.py.

Snow (https://github.com/twvd/snow, MIT) emulates the hardware, down to a DaynaPORT SCSI/Link Ethernet
adapter that Apple's EtherTalk driver talks to through its own driver on the disk. The adapter sends its
packets through a tap device, which this class plugs into the test's bridge.
"""

from __future__ import annotations

import json
import shutil
import struct
import subprocess
import time
from pathlib import Path

from live_mac import LiveMacError, Mac, log, run, wait_until

# Two names in the boot blocks (Inside Macintosh: Files, "Boot Blocks"), Pascal strings in 16 bytes: the
# program that runs in place of the Finder, and the one that the Mac starts first, here MultiFinder.
SHELL, FIRST_PROGRAM = 26, 90


def hfs_partition(image: Path) -> int:
    """The offset of the first HFS partition in a disk image (Inside Macintosh: Devices, "SCSI Manager")."""
    with image.open("rb") as file:
        for block in range(1, 64):
            file.seek(block * 512)
            entry = file.read(512)
            if entry[:2] != b"PM":
                break
            if entry[48:80].rstrip(b"\0") == b"Apple_HFS":
                return struct.unpack_from(">I", entry, 8)[0] * 512
        file.seek(1024)
        if file.read(2) == b"BD":  # No partitions
            return 0
    raise LiveMacError(f"No HFS partition in {image}")


class SnowMac(Mac):
    """A Macintosh SE/30. Basilisk II can't start System 6."""

    def prepare(self) -> None:
        shutil.rmtree(self.dir, ignore_errors=True)
        self.dir.mkdir(parents=True)
        self.shots_dir.mkdir(parents=True, exist_ok=True)
        assets = self.machine["assets"]
        for name, asset in {"rom": assets["rom"], "video.rom": assets["extraRoms"][0]["path"],
                            "disk.dsk": assets["disk"], "pram": assets["pram"]}.items():
            shutil.copyfile(self.fetch(asset), self.dir / name)
        targets = ["None"] * 7
        targets[0] = {"Disk": "disk.dsk"}
        targets[self.machine["ethernetScsiId"]] = "Ethernet"
        self.tap = f"{self.network.prefix}s{self.display[1:]}"
        self.dir.joinpath("mac.snoww").write_text(json.dumps({
            "rom_path": "rom", "display_card_rom_path": "video.rom", "pram_path": "pram", "model": "SE30",
            "scsi_targets": targets, "ethernet_link_type": {"TapBridge": self.tap}, "viewport_scale": 1.0,
            "init_args": {"audio_disabled": True},
        }))

    def start_program(self, program: str, multifinder: bool = True) -> None:
        """Start this program in place of the Finder. It must be in the System Folder."""
        name = program.encode("mac_roman")
        if not 0 < len(name) < 16:
            raise LiveMacError(f"{program} does not fit in the boot blocks")
        with self.disk.open("r+b") as file:
            start = hfs_partition(self.disk)
            file.seek(start)
            if file.read(2) != b"LK":
                raise LiveMacError("The disk has no boot blocks")
            place = start + (SHELL if multifinder else FIRST_PROGRAM)
            file.seek(place)
            log(f"{self.id}: starts {program} in place of {file.read(16)!r}")
            file.seek(place)
            file.write(bytes([len(name)]) + name.ljust(15, b"\0"))

    def boot(self) -> None:
        log(f"{self.id}: booting")
        subprocess.run(["ip", "link", "del", self.tap], stderr=subprocess.DEVNULL)
        run(["ip", "tuntap", "add", "dev", self.tap, "mode", "tap"])
        run(["ip", "link", "set", self.tap, "master", self.network.bridge, "up"])
        self.dir.joinpath("tap").write_text(self.tap)
        self._env.update(LIBGL_ALWAYS_SOFTWARE="1", RUST_LOG="info")
        self.width, self.height = 800, 600  # Snow's own window, with the Mac's screen in the middle
        self._start_display()
        self._spawn(["snowemu", str(self.dir / "mac.snoww"), "--zen"], "emulator")
        time.sleep(5)
        wait_until("Snow's window", lambda: self._x(["xdotool", "search", "--name", "Snow"], check=False).stdout.strip(), 60)

    def _focus(self) -> None:
        """Without a window manager nothing gives the window the keyboard, and it can lose it again."""
        self._x(["xdotool", "search", "--name", "Snow", "windowfocus"], check=False)
        time.sleep(0.3)

    def key(self, *keys: str) -> None:
        self._focus()
        super().key(*keys)

    def type(self, text: str) -> None:
        self._focus()
        super().type(text)

    def stop(self) -> None:
        super().stop()
        if hasattr(self, "tap"):  # prepare() may have failed before it
            subprocess.run(["ip", "link", "del", self.tap], stderr=subprocess.DEVNULL)

