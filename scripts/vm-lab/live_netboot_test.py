#!/usr/bin/env python3
"""End-to-end test: an emulated Power Macintosh starts from `aft netboot serve` with no disk of its own.

A real Mac's Open Firmware asks for a start-up server over BOOTP, downloads "Mac OS ROM" over TFTP
and starts it. QEMU's firmware has no network driver, so this script does those two steps with real
packets, and a small CD hands the server's answer and the downloaded file to the Mac. From there on
it is Apple's code: the network disk driver in "Mac OS ROM" logs in to the server's AFP volume and
starts Mac OS from the shared disk image, writing to its own shadow image.

    sudo python3 scripts/vm-lab/live_netboot_test.py --aft .build/debug/aft
"""

from __future__ import annotations

import argparse
import hashlib
import re
import shutil
import socket
import struct
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Dict, List
from urllib.parse import quote

sys.path.insert(0, str(Path(__file__).resolve().parent))

from live_mac import HFSDisk, LiveMacError, Network, Server, fetch_asset, load_machine, log, print_screenshots, run, wait_until  # noqa: E402

ROOT = Path("/var/cache/aft-live")
SERVER, TESTER, CLIENT = "172.29.84.1", "172.29.84.2", "172.29.84.201"
MAC = bytes.fromhex("080007123492")
NAMESPACE = "aftnetboot"
# Built from https://gitlab.com/qemu-project/QemuMacDrivers. Debian and Ubuntu leave it out of their QEMU
# packages, and Mac OS 9 shows nothing without it.
VIDEO_DRIVER = ROOT / "assets" / "qemu" / "qemu_vga.ndrv"
VIDEO_DRIVER_URL = "https://raw.githubusercontent.com/qemu/qemu/v8.2.2/pc-bios/qemu_vga.ndrv"
VIDEO_DRIVER_SHA256 = "d8697354bde8a7ac9e6fe3a5fbca03698de623e95433a59c248e8e09b882c6b8"
LOGO_BLUE = "3366CC"
READ, WRITE = "AFP command 0x1B (Read)", "AFP command 0x21 (Write)"


def sha256(path: Path) -> str:
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def fetch_video_driver() -> None:
    if not VIDEO_DRIVER.exists():
        VIDEO_DRIVER.parent.mkdir(parents=True, exist_ok=True)
        run(["curl", "-sSfL", "-o", str(VIDEO_DRIVER), VIDEO_DRIVER_URL])
    if sha256(VIDEO_DRIVER) != VIDEO_DRIVER_SHA256:
        raise LiveMacError(f"{VIDEO_DRIVER} is not the expected file")


def checksum(data: bytes) -> int:
    total = sum(struct.unpack(f">{len(data) // 2}H", data))
    while total > 0xFFFF:
        total = (total & 0xFFFF) + (total >> 16)
    return ~total & 0xFFFF


def bootp_frame(transaction: int) -> bytes:
    """A broadcast BOOTP request (RFC 951) with the vendor class of Apple's NetBoot 1.0 firmware."""
    packet = struct.pack(">BBBBIHH16s16s", 1, 1, 6, 0, transaction, 0, 0, bytes(16), MAC) + bytes(192)
    packet += bytes([99, 130, 83, 99, 60, 5]) + b"macnc" + b"\xff"
    packet = packet.ljust(300, b"\0")
    udp = struct.pack(">HHHH", 68, 67, 8 + len(packet), 0) + packet
    header = struct.pack(">BBHHHBBH4s4s", 0x45, 0, 20 + len(udp), 1, 0, 64, 17, 0, bytes(4), b"\xff" * 4)
    header = header[:10] + struct.pack(">H", checksum(header)) + header[12:]
    return b"\xff" * 6 + MAC + b"\x08\x00" + header + udp


def ask_for_server(interface: str) -> bytes:
    """Broadcast a BOOTP request on the wire and return the server's reply packet."""
    with socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x0800)) as wire:
        wire.bind((interface, 0))
        wire.settimeout(1)
        for attempt in range(1, 11):
            wire.send(bootp_frame(attempt))
            deadline = time.monotonic() + 2
            while time.monotonic() < deadline:
                try:
                    frame = wire.recv(2048)
                except TimeoutError:
                    break
                udp = 14 + (frame[14] & 15) * 4
                if frame[23] == 17 and frame[udp:udp + 4] == struct.pack(">HH", 67, 68):
                    length = struct.unpack_from(">H", frame, udp + 4)[0]
                    return frame[udp + 8:udp + length]
    raise LiveMacError("No BOOTP reply")


def boot_files(reply: bytes, rom: bytes) -> Dict[str, bytes]:
    """The CD's contents: Forth that does what Open Firmware does after a network boot."""
    # The ROM file starts with a Forth script in a kind of XML, which the firmware unescapes and runs.
    script = rom[rom.index(b"<BOOT-SCRIPT>") + len(b"<BOOT-SCRIPT>"):rom.index(b"</BOOT-SCRIPT>")]
    for escaped, plain in ((b"&lt;", b"<"), (b"&gt;", b">"), (b"&amp;", b"&")):
        script = script.replace(escaped, plain)
    rows = [f'" "({reply[at:at + 24].hex()})" encode-bytes{" encode+" if at else ""}' for at in range(0, len(reply), 24)]
    start = "\n".join([
        '" /chosen" find-device', *rows, '" bootp-response" property',
        '" /pci@f2000000/ethernet@f" encode-string " bootpath" property', "device-end",
        "0 value file", f"d# {len(script) + 4096} alloc-mem value script",
        ': read-file ( address name name-length -- length ) open-dev to file " load" file $call-method file close-dev ;',
        # Compiled first, because loading the ROM overwrites this text.
        ': start-rom script " cd:,\\SCRIPT" read-file drop load-base " cd:,\\ROM" read-file file-size !',
        f"  script d# {len(script)} eval ;",
        "start-rom", "",
    ])
    return {"BOOT.FTH": start.encode(), "SCRIPT": script, "ROM": rom}


def write_zero_checksums(port: str, inside: List[str]) -> None:
    """Send a TCP checksum of zero as 0x0000, not 0xFFFF.

    Linux writes 0xFFFF when it has to add the checksum itself. The two mean the same (RFC 1624, section 3),
    but the network start-up code in "Mac OS ROM" takes 0xFFFF for an error. The server then repeats the
    same packet for ever, about once in 65,000 packets.
    """
    run([*inside, "ethtool", "-K", port, "tx", "off"], stdout=subprocess.DEVNULL)  # Checksums are final on the wire
    run(["nft", "-f", "-"], text=True, input=f"""
        table netdev {NAMESPACE}
        delete table netdev {NAMESPACE}
        table netdev {NAMESPACE} {{
            chain ingress {{
                type filter hook ingress device "{port}p" priority 0
                tcp checksum 0xffff tcp checksum set 0
            }}
        }}""")


class PowerMac:
    def __init__(self, folder: Path, shots: Path, bridge: str, cd: Path):
        hook = folder / "plug-in"
        hook.write_text(f'#!/bin/sh\nip link set "$1" master {bridge} up\n')
        hook.chmod(0o755)
        self.monitor, self.shots = folder / "monitor", shots
        self.log = (folder / "qemu.log").open("wb")
        self.process = subprocess.Popen([
            "qemu-system-ppc", "-L", str(VIDEO_DRIVER.parent), "-L", "/usr/share/qemu", "-L", "/usr/share/seabios",
            "-M", "mac99,via=pmu", "-m", "256", "-g", "800x600x32", "-display", "none",
            "-cdrom", str(cd), "-prom-env", "auto-boot?=true",
            "-prom-env", 'boot-command=" load cd:,\\BOOT.FTH" eval load-base load-size eval',
            "-netdev", f"tap,id=net,ifname=aftnbmac,script={hook},downscript=no",
            "-device", f"sungem,netdev=net,mac={MAC.hex(':')}",
            "-monitor", f"unix:{self.monitor},server=on,wait=off", "-serial", f"file:{folder / 'serial.log'}",
        ], stdout=self.log, stderr=subprocess.STDOUT)
        wait_until("QEMU", self.monitor.exists, 20)

    def stop(self) -> None:
        self.process.kill()
        self.process.wait()
        self.log.close()
        self.monitor.unlink(missing_ok=True)

    def command(self, text: str) -> None:
        with socket.socket(socket.AF_UNIX) as link:
            link.connect(str(self.monitor))
            link.recv(4096)
            link.sendall(text.encode() + b"\n")
            time.sleep(0.5)

    def shows_mac_os(self) -> bool:
        """Whether the blue half of the face on the Mac OS 9 start-up picture is on the screen."""
        raw = self.shots / "now.ppm"
        self.command(f"screendump {raw}")
        colours = run(["convert", str(raw), "-format", "%c", "histogram:info:-"], capture_output=True, text=True).stdout
        raw.unlink()
        return any(int(count) > 1000 for count in re.findall(r"(\d+): .*#%s" % LOGO_BLUE, colours))

    def screenshot(self, name: str) -> Path:
        path = self.shots / f"power-mac-{len(list(self.shots.glob('*.png'))) + 1:02d}-{name}.png"
        raw = path.with_suffix(".ppm")
        self.command(f"screendump {raw}")
        run(["convert", str(raw), "-colors", "64", f"png8:{path}"])
        raw.unlink()
        return path


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--aft", type=Path, required=True)
    parser.add_argument("--print-screenshots", action="store_true")
    args = parser.parse_args()
    threading.current_thread().name = "netboot"

    folder, shots = ROOT / "work" / "netboot", ROOT / "shots" / "netboot"
    for path in (folder, shots):
        shutil.rmtree(path, ignore_errors=True)
        path.mkdir(parents=True)
    images, cd = folder / "images", folder / "cd"
    images.mkdir()
    cd.mkdir()
    fetch_video_driver()
    machine = load_machine("mac-os-9.0.4")
    disk = images / "NetBoot HD.img"
    shutil.copyfile(fetch_asset(machine["assetBaseUrl"], machine["assets"]["disk"], ROOT / "assets"), disk)
    with HFSDisk(disk) as volume:
        images.joinpath("Mac OS ROM").write_bytes(volume.read_file(":System Folder:Mac OS ROM")[0])
    original = sha256(disk)
    for leftover in ("transfer.bin", ".hcwd"):
        images.joinpath(leftover).unlink(missing_ok=True)

    subprocess.run(["ip", "netns", "del", NAMESPACE], stderr=subprocess.DEVNULL)
    server = mac = None
    with Network("aftnb") as network:
        try:
            # The server gets its own network namespace, like a computer with one network card.
            port, tester = network.add_host_port("sv"), network.add_host_port("ts")
            run(["ip", "netns", "add", NAMESPACE])
            run(["ip", "link", "set", port, "netns", NAMESPACE])
            inside = ["ip", "netns", "exec", NAMESPACE]
            run([*inside, "ip", "addr", "add", f"{SERVER}/24", "dev", port])
            run([*inside, "ip", "link", "set", port, "up"])
            run([*inside, "ip", "link", "set", "lo", "up"])
            run([*inside, "ip", "route", "add", "default", "via", TESTER])
            write_zero_checksums(port, inside)
            run(["ip", "addr", "add", f"{TESTER}/24", "dev", tester])
            # Docker, where installed, drops IP packets between the ports of other bridges.
            run(["iptables", "-I", "FORWARD", "-i", network.bridge, "-j", "ACCEPT"])

            server = Server("NetBoot server", [
                *inside, str(args.aft.resolve()), "--log-level", "debug", "netboot", "serve", "--images-dir", str(images),
                "--server-ip", SERVER, "--enable-netboot1", "--reservation", f"{MAC.hex(':')}={CLIENT}",
            ], folder / "server.log")
            wait_until("the server", lambda: server.assert_alive() or subprocess.run(
                [*inside, "sh", "-c", "ss -lun | grep -q :67 && ss -ltn | grep -q :548"]).returncode == 0, 30)
            reply = ask_for_server(tester)
            file = reply[108:236].rstrip(b"\0").decode()
            log(f"BOOTP reply: address {socket.inet_ntoa(reply[16:20])}, file '{file}', {len(reply)} bytes")
            rom = subprocess.run(["curl", "-sSf", "--noproxy", SERVER, f"tftp://{SERVER}/{quote(file)}"], check=True, capture_output=True).stdout
            if rom != images.joinpath("Mac OS ROM").read_bytes():
                raise LiveMacError("The ROM changed on its way over TFTP")
            log(f"Downloaded {len(rom)} bytes over TFTP")

            for name, data in boot_files(reply, rom).items():
                cd.joinpath(name).write_bytes(data)
            run(["genisoimage", "-quiet", "-hfs", "-part", "-r", "-V", "Start", "-o", str(folder / "cd.iso"), str(cd)], stderr=subprocess.DEVNULL)
            for attempt in range(1, 4):
                mac = PowerMac(folder, shots, network.bridge, folder / "cd.iso")
                try:
                    wait_until("the Mac to connect to the server", lambda: "DSI session 1 opened" in server.text(), 60)
                    break
                except LiveMacError:
                    # On a busy computer, QEMU's firmware sometimes returns to its prompt without starting the ROM.
                    mac.screenshot("firmware")
                    if attempt == 3:
                        raise
                    log("The firmware did not start the ROM; trying again")
                    mac.stop()
            wait_until("the Mac OS 9 start-up picture", mac.shows_mac_os, 240, 5)
            mac.screenshot("welcome")
            time.sleep(75)
            mac.screenshot("starting")
            wait_until("the desktop to replace it", lambda: not mac.shows_mac_os(), 300, 5)
            time.sleep(5)
            mac.screenshot("desktop")
            text = server.text()
            log(f"The Mac read the shared disk {text.count(READ)} times and wrote to its own copy {text.count(WRITE)} times")
            if WRITE not in text or "Session 1 ended" in text:
                raise LiveMacError("The Mac lost its connection to the server")
            if sha256(disk) != original:
                raise LiveMacError("The Mac changed the disk image that all Macs share")
        except BaseException:
            if mac:
                mac.screenshot("failure")
            if server:
                print(server.text()[-6000:])
            if args.print_screenshots:
                print_screenshots(sorted(shots.glob("*.png")))
            raise
        finally:
            if mac:
                mac.stop()
            for name in ("qemu.log", "serial.log"):
                if folder.joinpath(name).exists():
                    print(name, folder.joinpath(name).read_text(errors="replace")[-3000:])
            if server:
                server.stop()
            subprocess.run(["iptables", "-D", "FORWARD", "-i", network.bridge, "-j", "ACCEPT"], stderr=subprocess.DEVNULL)
            subprocess.run(["nft", "delete", "table", "netdev", NAMESPACE], stderr=subprocess.DEVNULL)
            subprocess.run(["ip", "netns", "del", NAMESPACE], stderr=subprocess.DEVNULL)
    log("PASSED")
    if args.print_screenshots:
        print_screenshots(sorted(shots.glob("*.png")))
    return 0


if __name__ == "__main__":
    sys.exit(main())
