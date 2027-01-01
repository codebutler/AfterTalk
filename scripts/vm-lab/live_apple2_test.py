#!/usr/bin/env python3
"""End-to-end test: an emulated Apple IIgs with no disk starts from `aft netboot serve --apple2`.

The IIgs is GSport, with one fix to its network port, running Apple's ROM 03. GSport passes everything the IIgs sends on
its LocalTalk port to an Ethernet card, as a LocalTalk bridge would, so Apple's own code finds the
server, downloads the boot blocks and "ProDOS16 Image", logs in to the AFP volume and starts ProDOS.

    sudo python3 scripts/vm-lab/live_apple2_test.py --aft .build/debug/aft
"""

from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
import tarfile
import time
from pathlib import Path
from typing import List, Sequence

sys.path.insert(0, str(Path(__file__).resolve().parent))

from live_mac import LiveMacError, Network, Server, fetch_asset, load_machine, log, print_screenshots, run, sha256, wait_until  # noqa: E402

ROOT = Path("/var/cache/aft-live")
ROM = ("a2gs/ROM.03", "01398a51b3aa16c40bb3d5df43494316cc12eebb87871712cecc396e1beb2df8")
BOOT_FILES = ("a2gs/a2gs-netboot-files.tar.gz", "6df79a0096b6a7e050d9d1d4fd6371b5c4e1f8b259d70ced1afde7b0680fa32b")
EMULATOR_URL = "https://downloads.sourceforge.net/project/gsport/GSport-0.31/gsport_0.31.tar.gz"
EMULATOR_SHA256 = "b6b8e4cd1487f22b90cb6d380e9bb626862a84bf3c45d4dd6a580552cbe89df5"
DISPLAY = ":95"
# Explicit non-default Apple II AFP credentials for the registered-user boot test
# (`aft netboot serve --apple2` never registers PowerPC BSDP's built-in `netboot`/`netboot` fallback).
USER = "a2user"
PASSWORD = "gsos86"


def apple_file(asset: Sequence[str]) -> Path:
    name, wanted = asset
    path = fetch_asset(load_machine("system-7.5.5")["assetBaseUrl"], name, ROOT / "assets")
    if sha256(path) != wanted:
        raise LiveMacError(f"{path} is not the expected file")
    return path


# GSport holds a received frame until the IIgs reads all of it. The ROM sometimes abandons one, and
# then never hears from the network again: about half of all starts failed that way. On a real IIgs the
# next frame takes its place, so give up on a frame after 50 ms, twice as long as the longest one takes.
FRAME_TIMEOUT = ("""	case 3:
		// LLAP deals""", """	case 3:
		{
			static double idle_dcycs;
			if (space_used_before_rx == 0 && scc_ptr->rx_queue_depth == 0 && !scc_ptr->sdlc_eof)
				idle_dcycs = dcycs;
			else if (dcycs - idle_dcycs > 50000.0) {
				scc_ptr->in_rdptr = scc_ptr->in_wrptr;
				scc_ptr->rx_queue_depth = scc_ptr->sdlc_eof = scc_ptr->did_int_rx_first = 0;
				scc_clr_rx_int(port);
				space_used_before_rx = 0;
				idle_dcycs = dcycs;
			}
		}
		// LLAP deals""")


def build_emulator() -> Path:
    """Compile GSport for 64-bit Linux, once."""
    home = ROOT / "assets" / "gsport_0.31"
    if (home / "gsportx").exists():
        return home
    archive = ROOT / "assets" / "gsport.tar.gz"
    archive.parent.mkdir(parents=True, exist_ok=True)
    run(["curl", "-sSfL", "--retry", "4", "-o", str(archive), EMULATOR_URL])
    if sha256(archive) != EMULATOR_SHA256:
        raise LiveMacError(f"{archive} is not the expected file")
    shutil.rmtree(home, ignore_errors=True)
    with tarfile.open(archive) as tar:
        tar.extractall(archive.parent, filter="data")
    options = home.joinpath("src", "vars_x86linux").read_text()
    home.joinpath("src", "vars").write_text(options.replace("-march=i686", "-fcommon -fno-strict-aliasing -w"))
    code = home / "src" / "scc.c"
    source = code.read_text(errors="surrogateescape")
    if source.count(FRAME_TIMEOUT[0]) != 1:
        raise LiveMacError("scc.c is not as expected")
    code.write_text(source.replace(*FRAME_TIMEOUT), errors="surrogateescape")
    with home.joinpath("build.log").open("wb") as out:
        run(["make"], cwd=home / "src", stdout=out, stderr=subprocess.STDOUT)
    log("Built GSport")
    return home


# What a IIgs with ROM 03 keeps in battery RAM after choosing AppleTalk for slot 1 and for StartUp
# in the Control Panel. The rest are the ROM's own defaults, except byte $62: "ProDOS16 Image" starts
# ProDOS 8 when it is 2, and otherwise GS/OS, which the test files don't include.
BATTERY_RAM = bytes.fromhex(
    "0200000100000d060201010001000000 00000706020101000000" "0f0606000506"
    "0102000000000001 0a00000005020200 00002d2d00000000 0000020202060800"
    "010203040506070a 0001020304050607 08090a0b0c0d0e0f 0200"
).ljust(0x62, b"\xff") + b"\x02"
BATTERY_RAM = BATTERY_RAM.ljust(252, b"\xff")  # the last four bytes are a checksum


def battery_ram() -> bytes:
    """Battery RAM with the checksum that the ROM verifies at startup."""
    total = 0
    for at in range(250, -1, -1):
        shifted = (total & 0xFFFF) << 1
        total = (shifted & 0xFFFF) + BATTERY_RAM[at] + (BATTERY_RAM[at + 1] << 8) + (shifted >> 16)
    total &= 0xFFFF
    return BATTERY_RAM + (total | (total ^ 0xAAAA) << 16).to_bytes(4, "little")


class AppleIIgs:
    def __init__(self, folder: Path, shots: Path, interface: str):
        self.shots, self.count, self.processes = shots, 0, []
        self.dir = folder / "iigs"
        self.dir.mkdir()
        emulator = build_emulator()
        self.log_path = folder / "emulator.log"
        devices = run(["tcpdump", "-D"], capture_output=True, text=True).stdout.splitlines()
        index = next(i for i, line in enumerate(devices) if line.split(".", 1)[1].split()[0] == interface)
        lines = [f"g_cfg_rom_path = {apple_file(ROM)}", f"g_ethernet_interface = {index}",
                 "g_joystick_type = 0", "g_appletalk_bridging = 1", "g_appletalk_diagnostics = 1"]
        ram = battery_ram()
        lines += [f"bram3[{at:02x}] = {ram[at:at + 16].hex(' ')}" for at in range(0, 256, 16)]
        self.dir.joinpath("config.txt").write_text("\n".join(lines) + "\n")
        self.env = {**os.environ, "DISPLAY": DISPLAY}
        self.spawn(["Xvfb", DISPLAY, "-screen", "0", "704x462x24", "-noreset", "-nolisten", "tcp"], folder / "xvfb.log")
        wait_until("Xvfb", lambda: self.x("xdotool", "getdisplaygeometry").returncode == 0, 15)
        self.spawn(["stdbuf", "-oL", str(emulator / "gsportx"), "-audio", "0"], self.log_path)
        wait_until("the emulator window", lambda: self.x("xdotool", "search", "--name", "GSport", "windowmove", "0", "0", "windowfocus").returncode == 0, 30)

    def spawn(self, argv: List[str], out: Path) -> None:
        with out.open("wb") as file:
            self.processes.append(subprocess.Popen(argv, stdout=file, stderr=subprocess.STDOUT, env=self.env, cwd=self.dir))

    def x(self, *argv: str) -> subprocess.CompletedProcess:
        return subprocess.run(argv, env=self.env, capture_output=True)

    def key(self, name: str) -> None:
        self.x("xdotool", "key", "--delay", "120", name)
        time.sleep(0.4)

    def screenshot(self, name: str) -> Path:
        self.count += 1
        path = self.shots / f"{self.dir.parent.name}-{self.count:02d}-{name}.png"
        self.x("import", "-window", "root", "-strip", "-colors", "16", f"png8:{path}")
        return path

    def stop(self) -> None:
        for process in reversed(self.processes):
            process.kill()
            process.wait()

    def at_logon(self) -> bool:
        """Whether the first server in the log-on window's list is highlighted in white."""
        path = self.shots / "now.png"
        self.x("import", "-window", "root", str(path))
        red = self.x("convert", str(path), "-crop", "240x10+230+162", "-channel", "R", "-separate", "-format", "%[fx:mean]", "info:").stdout
        path.unlink(missing_ok=True)
        return float(red or 0) > 0.6

    def type(self, text: str) -> None:
        for letter in text:
            self.key({" ": "space", "/": "slash", ".": "period"}.get(letter, letter))
        self.key("Return")


def start_and_save(aft: str, folder: Path, shots: Path, user: str) -> None:
    """Start the IIgs from the network as `user`, or as a guest, and use the server from ProDOS BASIC."""
    folder.mkdir(parents=True)
    with tarfile.open(apple_file(BOOT_FILES)) as tar:
        tar.extractall(folder, filter="data")
    volume = folder / "a2files"
    if user:
        # A registered user's startup settings are in a folder with the user's name.
        shutil.copytree(volume / "USERS" / "<ANY USER>", volume / "USERS" / user)
    router = server = gs = None
    with Network("afta2") as network:
        try:
            # GSport's LocalTalk bridge learns its network number from a router.
            router = Server("router", [aft, "router", "start", "--port", network.add_host_port("rt") + ":100-100:Here"], folder / "router.log")
            router.wait_for("Router active", 30)
            server_argv = [
                aft, "--log-level", "debug", "netboot", "serve", "--apple2", "--boot-dir", str(folder / "boot"),
                "--a2-volume-dir", str(volume), "--interface", network.add_host_port("nb"),
            ]
            server_env = None
            if user:
                server_argv += ["--no-a2-guest", "--a2-afp-user", user]
                server_env = {"AFTERTALK_APPLE2_PASSWORD": PASSWORD}
            server = Server("NetBoot server", server_argv, folder / "server.log", env=server_env)
            server.wait_for("Press Ctrl+C", 40)
            gs = AppleIIgs(folder, shots, network.add_host_port("gs"))
            server.wait_for("ProDOS16 Boot Blocks (1 blk", 60)
            server.wait_for("Started ProDOS16 Image", 60)
            wait_until("the log-on window", gs.at_logon, 120, 2)
            gs.screenshot("servers")
            gs.key("Return")
            time.sleep(3)
            if user:
                gs.key("Return")
                time.sleep(2)
                gs.type(user)
                for letter in PASSWORD:
                    gs.key(letter)
            else:
                gs.key("Down")
            gs.screenshot("login")
            gs.key("Return")
            server.wait_for("logged in as " + ("a registered user" if user else "guest"), 30)
            server.wait_for("path='BASIC.SYSTEM'", 60)
            time.sleep(12)
            gs.screenshot("basic")

            gs.type("10 print 6502")
            if not user:
                # Guests can only read. Everybody on the network is one.
                gs.type("save first")
                time.sleep(15)
                gs.type("catalog")
                time.sleep(6)
                gs.screenshot("catalog")
                if volume.joinpath("FIRST").exists():
                    raise LiveMacError("A guest saved a program on the server")
                log("PASSED: a guest started ProDOS and could not save on the server")
                return
            for command, file in (("save first", "FIRST"), ("new", None), ("load first", None), ("save second", "SECOND")):
                gs.type(command)
                if file:
                    wait_until(f"{file} on the server", lambda: volume.joinpath(file).exists() and volume.joinpath(file).stat().st_size, 30)
                time.sleep(4)
            gs.type("catalog")
            time.sleep(6)
            gs.screenshot("catalog")
            first, second = (volume.joinpath(name).read_bytes() for name in ("FIRST", "SECOND"))
            if b"6502" not in first or first != second:
                raise LiveMacError(f"The BASIC program changed on its way through the server: {first.hex()} and {second.hex()}")
            log(f"PASSED: {user} started ProDOS and saved, loaded and saved a program again")
        except BaseException:
            if gs:
                gs.screenshot("failure")
                print("\n".join(line for line in gs.log_path.read_text(errors="replace").splitlines() if "ENQ" not in line)[-3000:])
            if server:
                print(server.text()[-6000:])
            raise
        finally:
            if gs:
                gs.stop()
            for process in (server, router):
                if process:
                    process.stop()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--aft", type=Path, required=True)
    parser.add_argument("--print-screenshots", action="store_true", help="also write screenshots to stdout as base64")
    args = parser.parse_args()
    if os.geteuid() != 0:
        parser.error("needs root for the virtual network")
    folder, shots = ROOT / "work" / "apple2", ROOT / "shots" / "apple2"
    for path in (folder, shots):
        shutil.rmtree(path, ignore_errors=True)
    shots.mkdir(parents=True)
    try:
        for user in ("", USER):
            start_and_save(str(args.aft.resolve()), folder / (user or "guest"), shots, user)
    finally:
        if args.print_screenshots:
            print_screenshots(sorted(shots.glob("*.png")))
    return 0


if __name__ == "__main__":
    sys.exit(main())
