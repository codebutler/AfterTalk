#!/usr/bin/env python3
"""End-to-end tests: real emulated Classic Macs against real `aft` servers.

Every test boots its own Mac from a pristine disk on its own network, works the
way a person would (Chooser, Finder, Print), and checks files on disk.

    sudo python3 scripts/vm-lab/live_tests.py --aft .build/debug/aft [test ...]
"""

from __future__ import annotations

import argparse
import concurrent.futures
import contextlib
import json
import os
import random
import shutil
import socket
import struct
import subprocess
import sys
import threading
import time
import traceback
from dataclasses import dataclass, replace
from pathlib import Path
from typing import Callable, Dict, Iterator, List, Optional, Sequence, Tuple

sys.path.insert(0, str(Path(__file__).resolve().parent))

import live_chat_app  # noqa: E402
from live_mac import (  # noqa: E402
    REPO_ROOT,
    HFSDisk,
    LiveMacError,
    Mac,
    Network,
    Server,
    appledouble_resource,
    fetch_asset,
    load_machine,
    log,
    macbinary,
    print_screenshots,
    run,
    wait_until,
)

SERVER_NAME = "AfterTalk"
VOLUME_NAME = "AfterTalk Shared"
PRINTER_NAME = "AfterTalk LaserWriter"

# Peer identities found by trial so that both friends advertise AppleTalk network 62256
# (`NodeIdentity.defaultVirtualNetwork` hashes the peer ID) and one of them needs an alias.
FRIENDS = {
    "Bob": "92ac965f4d3b53b2ae2ba54cbaeb9587ed1465c9d0c9387b796442f739abc44a",
    "Carol": "d4116e5d04d6e12b97b26f7e5053db8f7099410948781ad431722f6a476fb8a5",
}

# The tests run as root, so their files stay out of /tmp, where any user could plant some first.
ROOT = Path("/var/cache/aft-live")

Point = Tuple[int, int]


@dataclass(frozen=True)
class Desktop:
    """Where things are on one Mac's 640x480 screen."""

    machine: str
    ready_pixel: Point  # Yellow once Stickies, the last startup item, has drawn its note
    chooser_item: Point  # Chooser in the Apple menu
    control_panels_item: Optional[Point]  # Control Panels in the Apple menu, on Macs that can open one by name
    chooser_open_pixel: Point  # White once the Chooser has drawn its window
    chooser_moved: Tuple[Point, Point]  # Title bar drag that brings the whole window on screen
    chooser_moved_pixel: Point  # Also white in the Chooser, once moved
    chooser_close: Point
    generic_ppd: Optional[Point]  # Generic in the dialog that follows Create, on Macs that have it
    appleshare: Point
    laserwriter: Point
    first_choice: Tuple[int, int, int, int]  # First row of the Chooser's list
    first_zone: Point  # First row of the Chooser's zone list, shown once there is a router
    friend_volumes: Tuple[Point, Point]  # Two mounted volumes, with nothing else added to the desktop
    special_menu: Point
    shut_down_item: Point
    hard_disk: Point
    upload: Point  # "Upload Me" on the desktop
    info_window: Tuple[int, int, int, int]  # Inside of the first Get Info window
    info_locked: Point
    trash: Point
    guest: Point  # Guest and Registered User in the login dialog
    registered_user: Point
    server_ip_button: Optional[Point]  # Server IP Address in the Chooser, on Macs that have it
    shared_volume: Point  # The mounted volume, with "Upload Me" also on the desktop


SYSTEM_755 = Desktop(
    machine="system-7.5.5",
    ready_pixel=(200, 190),
    chooser_item=(48, 106),
    control_panels_item=None,
    chooser_open_pixel=(400, 250),
    chooser_moved=((0, 0), (0, 0)),
    chooser_moved_pixel=(400, 250),
    chooser_close=(100, 70),
    generic_ppd=None,
    appleshare=(150, 104),
    laserwriter=(245, 222),
    first_choice=(332, 105, 520, 115),
    first_zone=(120, 237),
    friend_volumes=((599, 148), (599, 200)),
    special_menu=(231, 10),
    shut_down_item=(231, 140),
    hard_disk=(597, 50),
    upload=(597, 100),
    info_window=(10, 45, 248, 305),
    info_locked=(22, 293),
    trash=(603, 150),
    guest=(206, 130),
    registered_user=(206, 148),
    server_ip_button=None,
    shared_volume=(598, 196),
)

MAC_OS_81 = Desktop(
    machine="mac-os-8.1",
    ready_pixel=(200, 210),
    chooser_item=(48, 122),
    control_panels_item=(48, 158),
    chooser_open_pixel=(420, 400),
    chooser_moved=((574, 162), (274, 112)),
    chooser_moved_pixel=(150, 350),
    chooser_close=(48, 112),
    generic_ppd=(394, 260),
    appleshare=(104, 154),
    laserwriter=(201, 211),
    first_choice=(292, 152, 420, 162),
    first_zone=(75, 284),
    friend_volumes=((591, 168), (591, 232)),
    special_menu=(181, 10),
    shut_down_item=(181, 103),
    hard_disk=(588, 50),
    upload=(587, 108),
    info_window=(12, 45, 300, 365),
    info_locked=(27, 351),
    trash=(603, 452),
    guest=(161, 225),
    registered_user=(161, 243),
    server_ip_button=(345, 352),
    shared_volume=(592, 232),
)

MAC_OS_904 = replace(
    MAC_OS_81,
    machine="mac-os-9.0.4",
    ready_pixel=(130, 45),
    control_panels_item=(48, 104),
    chooser_item=(48, 86),
    chooser_open_pixel=(514, 225),
    chooser_moved=((398, 96), (398, 96)),
    chooser_moved_pixel=(514, 225),
    chooser_close=(172, 96),
    appleshare=(229, 144),
    first_choice=(418, 138, 600, 150),
    first_zone=(201, 268),
    hard_disk=(592, 55),
    upload=(588, 110),
    shared_volume=(592, 170),
    shut_down_item=(181, 119),
)

APPLE_MENU = (18, 10)
# Places in the TCP/IP and PPP control panels of Mac OS 8.1
TCP_CONNECT_VIA, TCP_VIA_PPP, TCP_VIA_MACIP = (255, 62), (255, 86), (255, 38)
PPP_GUEST, PPP_CONNECT = (348, 117), (415, 361)
# Places in Remote Access 3.1.3 on Mac OS 9.0.4, and in its installer on Mac OS 8.1
ARAP_OPTIONS, ARAP_PROTOCOL_TAB = (315, 345), (301, 80)
ARAP_PROTOCOL, ARAP_PROTOCOL_ARAP = (230, 114), (230, 135)
ARAP_GUEST, ARAP_CONNECT = (342, 95), (406, 345)
INSTALLER_AGREE = (507, 389)
EMPTY_DESKTOP = (400, 400)
ZONE_ROW_HEIGHT = 16
STICKY_YELLOW = (255, 255, 153)
PASSWORD = "secret7"
WHITE = (255, 255, 255)


def payload(seed: int, size: int) -> bytes:
    """Repeatable incompressible bytes, covering every byte value."""
    return random.Random(seed).randbytes(size)


class Lab:
    """Everything one test uses: a network, the servers and a Mac."""

    def __init__(self, name: str, desktop: Desktop, index: int, aft: Path, root: Path, cache: Path, shots: Path):
        self.name, self.root, self.cache = name, root, cache
        self.aft = aft
        self.index = index
        self.at = desktop
        self.dir = root / name
        shutil.rmtree(self.dir, ignore_errors=True)
        self.share = self.dir / "share"
        self.prints = self.dir / "prints"
        self.share.mkdir(parents=True)
        self.prints.mkdir()
        self.network = Network(f"aft{index}")
        self.shots = shots / name
        self.cache = cache
        self.mac = Mac(desktop.machine, self.network, self.dir, cache, self.shots, 70 + index)
        self.more_macs: List[Mac] = []
        self.relay_port = 7700 + index
        self.servers: List[Server] = []

    def __enter__(self) -> "Lab":
        self.network.__enter__()
        self.mac.prepare()
        return self

    def __exit__(self, *_exc) -> None:
        for mac in self.macs:
            mac.stop()
        for server in self.servers:
            server.stop()
        self.network.__exit__()
        for mac in self.macs:
            mac.disk.unlink(missing_ok=True)  # Together the disks nearly fill a GitHub runner

    @property
    def macs(self) -> List[Mac]:
        return [self.mac, *self.more_macs]

    def add_mac(self, name: str, desktop: Desktop, network: Optional[Network] = None) -> Mac:
        """Put one more Mac on the network, or on another one."""
        display = 170 + self.index + 40 * len(self.more_macs)
        mac = Mac(desktop.machine, network or self.network, self.dir / name, self.cache, self.shots.with_name(f"{self.name}-{name}"), display)
        self.more_macs.append(mac)
        mac.prepare()
        return mac

    def start_file_server(self, network: Optional[Network] = None) -> Server:
        server = Server("file server", [
            str(self.aft), "--log-level", "debug", "afp", "serve", "--name", SERVER_NAME,
            "--volume", f"{self.share}:{VOLUME_NAME}", "--interface", (network or self.network).add_host_port("fs"),
            "--guest-write",  # The Macs log in as guests, who can otherwise only read
        ], self.dir / "file-server.log", {
            # AfterTalk's own data inside the shared folder, as when a whole home folder is shared.
            "XDG_DATA_HOME": str(self.share / "Settings"),
        })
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

    def start_relay(self) -> str:
        """Start a Nostr relay on this computer, where peers find each other. Returns its address."""
        relay_url = f"ws://127.0.0.1:{self.relay_port}"
        relay_module = REPO_ROOT / "scripts" / "wasm" / "demo" / "test-nostr-relay.mjs"
        relay = Server("relay", [
            "node", "--input-type=module", "-e",
            f"import {{ startLocalNostrRelay }} from '{relay_module.as_uri()}';"
            f"await startLocalNostrRelay({{ port: {self.relay_port}, host: '127.0.0.1' }}); console.log('listening');",
        ], self.dir / "relay.log")
        self.servers.append(relay)
        relay.wait_for("listening", 15)
        return relay_url

    def peer_id(self, seed: str) -> str:
        """The Peer ID of the `aft p2p run --seed-hex` identity with this seed."""
        output = subprocess.run([str(self.aft), "p2p", "id", "--seed-hex", seed], capture_output=True, text=True, check=True, timeout=30).stdout
        return next(line.split(":", 1)[1].strip() for line in output.splitlines() if line.startswith("Peer ID (hex):"))

    def start_peers(self) -> Dict[str, Server]:
        """Bridge the Mac's network to two friends who connect at the same moment."""
        relay_url = self.start_relay()

        def start(name: str, *options: str) -> Server:
            peer = Server(name, [
                str(self.aft), "--log-level", "debug", "p2p", "run", "--relay", relay_url, "--no-stun",
                "--status-json", "--name", f"{name}'s Mac", *options,  # The name is the zone as well
            ], self.dir / f"{name.lower()}.log")
            self.servers.append(peer)
            return peer

        # Alice lets only her friends into her network, as `--bridge-lan` never goes with approving everyone.
        approved = [option for seed in FRIENDS.values() for option in ("--auto-approve-peer", self.peer_id(seed))]
        alice = start("Alice", "--seed-hex", "a1" * 32, "--interface", self.network.add_host_port("p2p"), "--bridge-lan", *approved)
        alice.wait_for('"event":"ready"', 30)
        ready = next(line for line in alice.text().splitlines() if '"event":"ready"' in line)
        code = json.loads(ready)["peerCode"]
        friends = {}
        for name, seed in FRIENDS.items():
            folder = self.dir / name
            folder.mkdir(exist_ok=True)
            friends[name] = start(name, "--seed-hex", seed, "--no-auto-lan-bridge", "--no-lobby", "--share", f"{name} Files={folder}", "--trust", code)
        for name in FRIENDS:
            alice.wait_for(f'"displayName":"{name}\'s Mac","event":"peer_connected"', 60)
        return friends

    def start_router(self, name: str, network: Network, port: str, local: int, peer: int) -> Server:
        """Route one network to another router over a UDP tunnel on this computer."""
        server = Server(name, [
            str(self.aft), "--log-level", "debug", "router", "start", "--port", f"{network.add_host_port('rt')}:{port}",
            "--aurp-peer", f"127.0.0.1:{peer}", "--aurp-local-port", str(local), "--status-interval", "5",
        ], self.dir / f"{name.replace(' ', '-')}.log")
        self.servers.append(server)
        server.wait_for("Router active", 30)
        return server

    def start_localtalk(self, router_port: str, *server_options: str) -> Tuple[Server, Server]:
        """Route the Mac's network to a LocalTalk link that has the file server on it."""
        router = Server("router", [
            str(self.aft), "--log-level", "debug", "router", "start", "--status-interval", "5",
            "--port", f"{self.network.add_host_port('rt')}:100-105:Here", "--port", f"{router_port}:300:LocalTalk",
        ], self.dir / "router.log")
        self.servers.append(router)
        router.wait_for("Router active", 30)
        server = Server("file server", [
            str(self.aft), "--log-level", "debug", "afp", "serve", "--name", SERVER_NAME,
            "--volume", f"{self.share}:{VOLUME_NAME}", "--guest-write", *server_options,
        ], self.dir / "file-server.log", {"XDG_DATA_HOME": str(self.share / "Settings")})
        self.servers.append(server)
        server.wait_for("ready - listening", 30)
        return router, server

    def start_tashtalk_cable(self, *paths: Path) -> Server:
        script = Path(__file__).with_name("tashtalk_cable.py")
        cable = Server("LocalTalk cable", ["python3", "-u", str(script), *map(str, paths)], self.dir / "cable.log")
        self.servers.append(cable)
        cable.wait_for("ready", 180)  # The first start builds the firmware and the simulator
        return cable

    def start_macip(self) -> Server:
        server = Server("MacIP gateway", [
            str(self.aft), "--log-level", "debug", "macip", "start", "--interface", self.network.add_host_port("ip"),
            "--dns", "127.0.0.1", "--host-port", str(5480 + self.index),
        ], self.dir / "macip.log")
        self.servers.append(server)
        server.wait_for("Press Ctrl+C", 30)
        return server

    def start_dial_in(self, *options: str) -> Server:
        """Join the Mac's modem port to the dial-in server with a pair of terminal devices."""
        near, far = self.dir / "modem-mac", self.dir / "modem-server"
        self.mac.modem = near
        cable = Server("serial cable", ["socat", f"pty,raw,echo=0,link={near}", f"pty,raw,echo=0,link={far}"], self.dir / "cable.log")
        self.servers.append(cable)
        wait_until("the serial cable", lambda: near.exists() and far.exists(), 10)
        server = Server("dial-in server", [
            str(self.aft), "--log-level", "debug", "talk", "dialin", "--serial", str(far), "--guest",
            "--ppp-dns", "127.0.0.1", "--host-port", str(5480 + self.index), *options,
        ], self.dir / "dial-in.log")
        self.servers.append(server)
        server.wait_for("Auth Policy", 30)
        return server

    def start_ip_file_server(self, port: int, host: str = "127.0.0.1", prefix: Sequence[str] = ()) -> Server:
        server = Server("file server", [
            *prefix, str(self.aft), "--log-level", "debug", "afp", "serve", "--tcp-only", "--tcp-host", host, "--tcp-port", str(port),
            "--no-bonjour", "--no-slp", "--name", SERVER_NAME, "--volume", f"{self.share}:{VOLUME_NAME}", "--guest-write",
        ], self.dir / "file-server.log")
        self.servers.append(server)
        server.wait_for("ready - listening", 30)
        return server

    # What a person does on the Mac

    def open_control_panel(self, name: str) -> None:
        """Open a control panel by typing the start of its name."""
        self.mac.choose_menu(APPLE_MENU, self.at.control_panels_item, "control-panels")
        self.mac.wait_stable(3)
        self.mac.type(name)
        time.sleep(2)
        self.mac.key("alt+o")
        time.sleep(8)  # A panel with a blinking caret never looks stable
        self.mac.screenshot(f"panel-{name.lower()}")

    def boot(self) -> None:
        boot_to_desktop(self.mac, self.at)

    def chooser_in_place(self) -> bool:
        return self.mac.shows(*self.at.chooser_moved_pixel, WHITE)

    def open_chooser(self) -> None:
        mac, at = self.mac, self.at
        mac.choose_menu(APPLE_MENU, at.chooser_item, "apple-menu")
        # The Chooser reopens where it was last left, so it may not need moving.
        wait_until("the Chooser", lambda: mac.shows(*at.chooser_open_pixel, WHITE) or self.chooser_in_place(), 30)
        mac.wait_stable(1)
        if not self.chooser_in_place():
            mac.drag(*at.chooser_moved, onto_icon=False)
            wait_until("the Chooser to move", self.chooser_in_place, 30)
            mac.wait_stable(1)

    def close_chooser(self) -> None:
        self.mac.click(*self.at.chooser_close)
        self.mac.wait_stable()
        if self.chooser_in_place():
            self.mac.screenshot("chooser-alert")
            self.mac.key("Return")  # "You have changed your current printer"
        wait_until("the Chooser to close", lambda: not self.chooser_in_place(), 30)
        self.mac.wait_stable()

    def pick_first_choice(self) -> None:
        left, top, right, bottom = self.at.first_choice
        x, y = (left + right) // 2, (top + bottom) // 2

        def brightness() -> int:
            return sum(self.mac.region(left, top, right, bottom))

        self.mac.move(x, y)
        time.sleep(0.5)
        before = brightness()
        for _ in range(3):
            self.mac.click(x, y)
            time.sleep(2)
            if brightness() < before * 0.95:
                return
        # The Chooser misses a click while it still adds servers to the list.
        raise LiveMacError("The Chooser did not select the first item in its list")

    def mount(self, server: Server, volume: str = VOLUME_NAME, zone_row: Optional[int] = None, *,
              user: Optional[str] = None, asks_for_name: bool = False) -> None:
        """Mount `volume` from the Chooser, as a guest or as `user`.

        `asks_for_name` tells that the server has users, so that the login dialog starts with a name field.
        """
        mac, start = self.mac, server.size()
        self.open_chooser()
        mac.click(*self.at.appleshare)
        if zone_row is not None:
            mac.wait_stable()
            x, y = self.at.first_zone
            mac.click(x, y + zone_row * ZONE_ROW_HEIGHT)
            mac.wait_stable(3)
        mac.wait_ink(*self.at.first_choice)
        mac.screenshot("server-in-chooser")
        self.pick_first_choice()
        if asks_for_name:
            mac.key("Return")
            time.sleep(6)  # The dialog's blinking caret never lets the screen settle
        else:
            mac.act(lambda: mac.key("Return"))
        self.log_in(server, volume, start, user)

    def mount_by_address(self, server: Server, address: str) -> None:
        mac, start = self.mac, server.size()
        self.open_chooser()
        mac.click(*self.at.appleshare)
        mac.wait_stable(3)
        mac.click(*self.at.server_ip_button)
        time.sleep(3)  # The dialog's blinking caret never lets the screen settle
        mac.type(address)
        mac.screenshot("address")
        mac.act(lambda: mac.key("Return"))
        mac.wait_stable(5)
        self.log_in(server, VOLUME_NAME, start)

    def log_in(self, server: Server, volume: str, start: int, user: Optional[str] = None) -> None:
        """Log in as a guest, or as `user` with ``PASSWORD``."""
        mac = self.mac
        if user:
            mac.screenshot("login-choice")
            x, y = self.at.registered_user
            mac.click(x, y)
            time.sleep(2)
            mac.click(x + 130, y + 26, count=2)  # The name field, which has a caret
            mac.key("alt+a")
            mac.type(user)
            mac.key("Tab")
            mac.type(PASSWORD)
            time.sleep(1)
        else:
            mac.click(*self.at.guest)
            time.sleep(1)
        mac.screenshot("login")
        mac.act(lambda: mac.key("Return"))
        mac.screenshot("volume-list")
        mac.act(lambda: mac.key("Return"))
        server.wait_for(f"OpenVol: '{volume}'", 30, since=start)
        self.close_chooser()
        mac.screenshot("mounted")

    def shut_down(self) -> None:
        """Shut down from the Finder so the guest writes its disk cache out."""
        self.mac.click(400, 400)
        self.mac.choose_menu(self.at.special_menu, self.at.shut_down_item, "special-menu")
        self.mac.wait_power_off()


def boot_to_desktop(mac: Mac, at: Desktop, timeout: float = 90, answer_alerts: bool = False) -> None:
    """Start the Mac and wait until it is ready. `answer_alerts` presses Return until then."""
    mac.boot()

    def is_ready() -> bool:
        if mac.shows(*at.ready_pixel, STICKY_YELLOW):
            return True
        if answer_alerts:
            mac.key("Return")
            time.sleep(2)
        return False

    wait_until("the desktop", is_ready, timeout)
    mac.wait_stable(3)
    mac.screenshot("desktop")


def expect(condition: bool, message: str) -> None:
    if not condition:
        raise LiveMacError(message)


def differing(first: bytes, second: bytes) -> int:
    return sum(a != b for a, b in zip(first, second))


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
    photo = payload(6, 30_000)
    lab.share.joinpath("Photos").mkdir()
    lab.share.joinpath("Photos", "One.jpg").write_bytes(photo)
    lab.share.joinpath("Album").symlink_to("Photos")
    data, resource = payload(2, 500_003), payload(3, 40_001)
    with HFSDisk(lab.mac.disk) as disk:
        disk.add_file(":Desktop Folder:", "Upload Me", data, resource)

    server = lab.start_file_server()
    lab.boot()
    lab.mount(server)

    log("Copying the shared volume to the Mac's hard disk")
    lab.mac.act(lambda: lab.mac.drag(lab.at.shared_volume, lab.at.hard_disk), 120)
    lab.mac.wait_stable(6, 120)  # A progress bar can pause for a second or two
    lab.mac.screenshot("downloaded")

    log("Copying a file from the Mac to the shared volume")
    uploaded, sidecar = lab.share / "Upload Me", lab.share / "._Upload Me"
    lab.mac.act(lambda: lab.mac.drag(lab.at.upload, lab.at.shared_volume), 120)
    lab.mac.wait_stable(6, 120)
    lab.mac.screenshot("uploaded")
    log(f"Share now holds: {sorted((p.name, p.stat().st_size) for p in lab.share.iterdir())}")
    expect(uploaded.is_file(), "The Mac's file never reached the server")
    expect_same("Uploaded data fork", uploaded.read_bytes(), data)
    expect_same("Uploaded resource fork", appledouble_resource(sidecar.read_bytes()), resource)

    lab.mac.act(lambda: lab.mac.click(*lab.at.hard_disk, count=2))
    lab.mac.type("AfterT")  # Selects the copied folder by name
    lab.mac.act(lambda: lab.mac.key("alt+o"))
    lab.mac.screenshot("copied-folder")
    lab.mac.type("Album")
    lab.mac.act(lambda: lab.mac.key("alt+o"))
    lab.mac.screenshot("copied-linked-folder")

    lab.shut_down()
    with HFSDisk(lab.mac.disk) as disk:
        print(disk.listing(f":{VOLUME_NAME}:"))
        for name, wanted in {**served, "Photos:One.jpg": photo, "Album:One.jpg": photo}.items():
            expect_same(f"Downloaded {name}", disk.read_file(f":{VOLUME_NAME}:{name}")[0], wanted)
        # The Mac copied the folders around AfterTalk's data, but never saw the data.
        stores = lab.share / "Settings" / "aftertalk" / "shared-folders"
        expect(any(stores.glob("*.db")), "The server kept no file IDs")
        copied = disk.listing(f":{VOLUME_NAME}:Settings:aftertalk:")
        expect("shared-folders" not in copied, f"AfterTalk's own data reached the Mac:\n{copied}")
    server.assert_alive()


def test_print(lab: Lab) -> None:
    """Pick the printer in the Chooser and print the Stickies note with LaserWriter 8."""
    server = lab.start_printer()
    lab.boot()
    mac = lab.mac
    lab.open_chooser()
    mac.click(*lab.at.laserwriter)
    mac.wait_ink(*lab.at.first_choice)
    mac.wait_stable()
    lab.pick_first_choice()
    mac.wait_stable()
    mac.screenshot("printer-in-chooser")
    if lab.at.generic_ppd:
        mac.act(lambda: mac.key("Return"))  # Create
        mac.wait_stable(5)
        mac.act(lambda: mac.click(*lab.at.generic_ppd))
        mac.wait_stable(5)
        mac.screenshot("printer-created")
    lab.close_chooser()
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
    expect('mount "AfterTalk Shared"' in text, "The printed page does not contain the note's text")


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

    mac.drag(lab.at.upload, lab.at.shared_volume)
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
    mac.drag(lab.at.upload, lab.at.shared_volume)
    # The question whether to replace the file covers part of the Stickies note.
    wait_until("the Finder to ask about replacing", lambda: not mac.shows(200, 180, STICKY_YELLOW), 60)
    mac.wait_stable(1)
    mac.screenshot("replace-partial-file")
    mac.key("Return")
    wait_until("the second upload to finish", lambda: upload.exists() and upload.read_bytes() == data, 90, 1)
    mac.wait_stable()
    mac.screenshot("uploaded-again")
    expect_same("Untouched file", lab.share.joinpath("Keep.bin").read_bytes(), payload(4, 200_000))


def test_friends(lab: Lab) -> None:
    """Copy files from two friends who connected at once and share a network number."""
    files = {name: payload(seed, 300_001) for seed, name in enumerate(FRIENDS, start=6)}
    for name, data in files.items():
        lab.dir.joinpath(name).mkdir()
        lab.dir.joinpath(name, f"From {name}").write_bytes(data)
    friends = lab.start_peers()
    lab.boot()
    for row, name in enumerate(FRIENDS, start=1):  # Row 0 is Alice, the Mac's own zone
        lab.mount(friends[name], f"{name} Files", row)

    for name, icon in zip(FRIENDS, lab.at.friend_volumes):
        log(f"Copying {name}'s files to the Mac's hard disk")
        start = friends[name].size()
        lab.mac.act(lambda: lab.mac.drag(icon, lab.at.hard_disk), 120)
        friends[name].wait_for("CloseFork", 60, since=start)
        # Mac OS 8.1 redraws a shared volume's icon every few seconds, so don't ask for longer.
        lab.mac.wait_stable(3, 120)
        lab.mac.screenshot(f"copied-{name.lower()}")

    lab.shut_down()
    with HFSDisk(lab.mac.disk) as disk:
        for name, wanted in files.items():
            expect_same(f"{name}'s file", disk.read_file(f":{name} Files:From {name}")[0], wanted)
    for friend in friends.values():
        friend.assert_alive()


def test_tunnel(lab: Lab) -> None:
    """Copy files to and from a server in another network, through two routers and a tunnel, which also carries attacks."""
    add_files(lab)
    near, far = 7800 + 2 * lab.index, 7801 + 2 * lab.index
    with Network(f"{lab.network.prefix}r") as remote:
        router = lab.start_router("near router", lab.network, "100-105:Here", near, far)
        lab.start_router("far router", remote, "200-205:There", far, near)
        server = lab.start_file_server(remote)
        try:
            lab.boot()
            lab.mount(server, zone_row=1)
            attack_through_tunnel(lab, remote, router)
            copy_both_ways(lab)
        finally:
            server.stop()  # It holds a port of the remote network


def ddp_frame(target: bytes, destination: Tuple[int, int, int], kind: int, payload: bytes) -> bytes:
    """A long-header DDP datagram from 200.77, socket 200, in an EtherTalk Phase 2 frame."""
    network, node, port = destination
    ddp = struct.pack(">HHHHBBBBB", 13 + len(payload), 0, network, 200, node, 77, port, 200, kind) + payload
    body = bytes.fromhex("aaaa03080007809b") + ddp
    return (target + bytes.fromhex("02aabbccddee") + struct.pack(">H", len(body)) + body).ljust(60, b"\0")


def attack_through_tunnel(lab: Lab, remote: Network, router: Server) -> None:
    """Send the Mac broken and hostile packets from the other network. None may reach its cable, but an echo must."""
    far_router = bytes.fromhex(Path(f"/sys/class/net/{remote.prefix}rt/address").read_text().strip().replace(":", ""))
    sender = remote.add_host_port("ev")
    every_protocol = socket.htons(3)  # ETH_P_ALL also sees what goes out to the Mac
    with socket.socket(socket.AF_PACKET, socket.SOCK_RAW, every_protocol) as cable, \
            socket.socket(socket.AF_PACKET, socket.SOCK_RAW) as attacker:
        cable.bind(((lab.mac.dir / "tap").read_text().strip(), 0))
        cable.settimeout(1)
        attacker.bind((sender, 0))

        def watch(seconds: float, until: Callable[[bool, bytes], object]):
            """Pass each DDP datagram on the Mac's cable, and whether it goes to the Mac, to `until`."""
            deadline = time.monotonic() + seconds
            while time.monotonic() < deadline:
                try:
                    frame, where = cable.recvfrom(2048)
                except TimeoutError:
                    continue
                if frame[14:22] == bytes.fromhex("aaaa03080007809b"):
                    found = until(where[2] == socket.PACKET_OUTGOING, frame[22:])
                    if found:
                        return found
            return None

        def own_address(to_mac: bool, ddp: bytes):
            network, node = struct.unpack_from(">H", ddp, 6)[0], ddp[9]
            return (network, node) if not to_mac and 100 <= network <= 105 else None

        mac = watch(90, own_address)
        if mac is None:
            raise LiveMacError("The Mac sent nothing, so its address is unknown")
        name = b"\x01=\x01=\x01*"
        ip = bytes([192, 168, 199, 2])

        def ipv4(fragment: int, source: bytes, protocol: int, data: bytes) -> bytes:
            return struct.pack(">BBHHHBBH4s4s", 0x45, 0, 20 + len(data), 1, fragment, 60, protocol, 0, source, ip) + data

        attacks = {
            "Malformed name lookup": (2, 2, struct.pack(">BBHBBBB", 0x21, 1, 200, 77, 200, 0, 200) + b"A" * 60),
            "Forged sender": (2, 2, struct.pack(">BBHBBB", 0x21, 1, *mac, 2, 0) + name),
            "Zone change from outside": (6, 6, bytes([7, 0]) + bytes(8) + b"\xff" + b"A" * 40),
            "Routing change from outside": (1, 1, struct.pack(">HBB", 200, 8, 77) + bytes([0, 200, 0x80, 0, 205, 0x82])),
            "Malformed ATP packet": (200, 3, bytes([0x90, 200]) + bytes(6)),
            "Ping of death": (72, 22, ipv4(0x1FFF, bytes([10, 0, 0, 9]), 1, bytes(400))),
            "Sender same as receiver": (72, 22, ipv4(0, ip, 6, bytes(12) + b"\x50\x02" + bytes(6))),
        }
        log(f"Attacking the Mac, {mac[0]}.{mac[1]}, through the tunnel: {', '.join(attacks)}")
        for _ in range(5):
            for port, kind, payload_bytes in attacks.values():
                attacker.send(ddp_frame(far_router, (*mac, port), kind, payload_bytes))
        for reason in attacks:
            router.wait_for(f": {reason}, from 200.77 to {mac[0]}.{mac[1]}.", 20)

        # Sent last over the same path, so the attacks would have come first.
        arrived: List[bytes] = []

        def echo_reply(to_mac: bool, ddp: bytes) -> bool:
            if to_mac and struct.unpack_from(">H", ddp, 6)[0] == 200 and ddp[9] == 77:
                arrived.append(ddp)
            return not to_mac and ddp[12] == 4 and ddp[13:18] == b"\x02PING"

        for _ in range(5):
            attacker.send(ddp_frame(far_router, (*mac, 4), 4, b"\x01PING"))
            if watch(5, echo_reply):
                break
        else:
            raise LiveMacError("The Mac did not answer an echo through the tunnel")
        bad = [ddp.hex() for ddp in arrived if ddp[12:18] != b"\x04\x01PING"]
        if bad:
            raise LiveMacError(f"Attacks reached the Mac: {bad}")
        log(f"The Mac answered the echo. All {len(attacks)} kinds of attack were blocked.")


def test_two_networks(lab: Lab) -> None:
    """Serve a guest and a user with a password on two separate networks, without naming either."""
    namespace, user = f"aftns{lab.index}", "casey"
    far = Lab(f"{lab.name}-far", MAC_OS_81, lab.index + 40, lab.aft, lab.root, lab.cache, lab.shots.parent)
    far.share = lab.share
    lab.more_macs.append(far.mac)  # For the screenshot after a failure
    with far:
        for each in (lab, far):
            add_files(each)
        # The server uses all networks that it can see, so it may see only these two.
        subprocess.run(["ip", "netns", "del", namespace], stderr=subprocess.DEVNULL)
        run(["ip", "netns", "add", namespace])
        try:
            run(["ip", "-n", namespace, "link", "set", "lo", "up"])
            for number, network in enumerate((lab.network, far.network), 1):
                run(["ip", "link", "set", network.add_host_port("fs"), "netns", namespace, "name", f"eth{number}"])
                run(["ip", "-n", namespace, "link", "set", f"eth{number}", "up"])
            server = Server("file server", [
                "ip", "netns", "exec", namespace, str(lab.aft), "--log-level", "debug", "afp", "serve", "--name", SERVER_NAME,
                "--volume", f"{lab.share}:{VOLUME_NAME}", "--guest-write", "--auth-user", user,
            ], lab.dir / "file-server.log", {"XDG_DATA_HOME": str(lab.dir / "data"), "AFTERTALK_SERVER_PASSWORD": PASSWORD})
            lab.servers.append(server)
            for number in (1, 2):
                server.wait_for(f"[network] On eth{number}", 30)
            with concurrent.futures.ThreadPoolExecutor() as pool:
                list(pool.map(Lab.boot, (lab, far)))
            lab.mount(server, asks_for_name=True)
            copy_both_ways(lab)
            for name in ("Upload Me", "._Upload Me"):
                lab.share.joinpath(name).unlink()
            far.mount(server, user=user, asks_for_name=True)
            copy_both_ways(far)
            expect("logged in as a registered user" in server.text(), "Nobody logged in with the password")
        finally:
            for server in lab.servers:
                server.stop()
            run(["ip", "netns", "del", namespace])


def test_ltoudp(lab: Lab) -> None:
    """Copy files to and from a server on LocalTalk over UDP, reached through a router."""
    add_files(lab)
    port = 19540 + lab.index
    _, server = lab.start_localtalk(f"ltoudp@239.192.76.84:{port}", "--ltoudp-group", f"239.192.76.84:{port}")
    lab.boot()
    lab.mount(server, zone_row=1)
    copy_both_ways(lab)


def test_tashtalk(lab: Lab) -> None:
    """The same with TashTalk adapters, which are unplugged and plugged in again first."""
    add_files(lab)
    near, far = lab.dir / "adapter-router", lab.dir / "adapter-server"
    cable = lab.start_tashtalk_cable(near, far)
    router, server = lab.start_localtalk(f"tashtalk@{near}", "--transport", "tashtalk", "--serial-device", str(far))
    lab.boot()
    log("Unplugging both adapters for a few seconds")
    cable.stop()
    for program in (router, server):
        program.wait_for("waiting for it to return", 30)
    time.sleep(3)
    lab.start_tashtalk_cable(near, far)
    for program in (router, server):
        program.wait_for("is connected again", 30)
    lab.mount(server, zone_row=1)
    # The line runs at LocalTalk's speed, so the 512 KB the Finder copies between two progress updates take 26 seconds.
    copy_both_ways(lab, quiet=45)


# Part of the Finder's progress window while it copies: left, top, right, bottom.
COPY_WINDOW = (200, 100, 440, 170)
SERVED, DATA, RESOURCE = payload(8, 700_001), payload(9, 500_003), payload(10, 40_001)


def add_files(lab: Lab) -> None:
    lab.share.joinpath("Payload.bin").write_bytes(SERVED)
    with HFSDisk(lab.mac.disk) as disk:
        disk.add_file(":Desktop Folder:", "Upload Me", DATA, RESOURCE)


def copy_both_ways(lab: Lab, quiet: float = 8) -> None:
    """Copy the mounted volume to the Mac and a file from the Mac to it, then compare every byte.

    A copy counts as finished when the screen has not changed for `quiet` seconds and the Finder's progress window
    is gone. On a slow line that window can stand still for longer than that in the middle of a copy.
    """
    mac = lab.mac

    def copy(source: Point, target: Point, shot: str) -> None:
        mac.wait_stable()  # The Mac may still be drawing where the progress window will be, such as the text of a note
        before = mac.region(*COPY_WINDOW)
        mac.act(lambda: mac.drag(source, target), 120)
        mac.wait_stable(quiet, 240)
        wait_until("the Finder's copy window to close", lambda: mac.region(*COPY_WINDOW) == before, 240, 0.5)
        mac.screenshot(shot)

    log("Copying the shared volume to the Mac's hard disk")
    copy(lab.at.shared_volume, lab.at.hard_disk, "downloaded")
    copy(lab.at.upload, lab.at.shared_volume, "uploaded")
    expect_same("Uploaded data fork", (lab.share / "Upload Me").read_bytes(), DATA)
    expect_same("Uploaded resource fork", appledouble_resource((lab.share / "._Upload Me").read_bytes()), RESOURCE)
    lab.shut_down()
    with HFSDisk(mac.disk) as disk:
        expect_same("Downloaded file", disk.read_file(f":{VOLUME_NAME}:Payload.bin")[0], SERVED)


def info_window(lab: Lab, shot: str) -> bytes:
    """Open Get Info for "Upload Me" in the open shared volume and return its pixels."""
    mac = lab.mac
    mac.type("upload")  # Selects it by name, because the order of the icons varies
    time.sleep(2)
    mac.key("alt+i")
    mac.move(*EMPTY_DESKTOP)
    time.sleep(6)  # The caret in the comments never lets the screen settle
    mac.screenshot(shot)
    return mac.region(*lab.at.info_window)


def test_server_killed(lab: Lab) -> None:
    """A file's comment and lock are still there after the server is killed and started again."""
    with HFSDisk(lab.mac.disk) as disk:
        disk.add_file(":Desktop Folder:", "Upload Me", payload(11, 50_000), payload(12, 5_000))
    server = lab.start_file_server()
    lab.boot()
    lab.mount(server)
    mac = lab.mac
    mac.act(lambda: mac.drag(lab.at.upload, lab.at.shared_volume), 120)
    mac.wait_stable(6, 120)
    mac.act(lambda: mac.click(*lab.at.shared_volume, count=2))
    mac.wait_stable(3)
    plain = info_window(lab, "info-plain")
    mac.type("Keep this comment")
    mac.key("alt+w")
    mac.wait_stable()
    info_window(lab, "info-comment")
    mac.click(*lab.at.info_locked)  # Afterwards, because System 7.5.5 saves no comment for a locked file
    time.sleep(2)
    mac.key("alt+w")
    mac.wait_stable()
    before = info_window(lab, "info-before")
    expect(differing(plain, before) > 200, "The comment and lock did not show up in Get Info")
    for _ in range(2):
        mac.key("alt+w")
        mac.wait_stable()
    server.wait_for("AFP command 0x38", 10)  # FPAddComment
    time.sleep(8)  # The server saves details a few seconds after a change

    server.process.kill()
    server.process.wait()
    server = lab.start_file_server()
    log("Killed and restarted the file server")
    # The Mac notices after two minutes without an answer.
    for _ in range(9):
        time.sleep(15)
        mac.screenshot("after-kill")
        mac.key("Return")
    mac.wait_stable()
    mac.drag(lab.at.shared_volume, lab.at.trash)  # System 7.5.5 keeps the dead volume
    mac.wait_stable(3)
    mac.screenshot("dead-volume-gone")
    lab.mount(server)
    mac.act(lambda: mac.click(*lab.at.shared_volume, count=2))
    mac.wait_stable(3)
    after = info_window(lab, "info-after")
    log(f"{differing(before, after)} bytes of the Get Info window differ")
    expect(differing(before, after) < 60, "Get Info changed after the server was killed")


def test_macip(lab: Lab) -> None:
    """Copy files over TCP/IP carried inside AppleTalk by the MacIP gateway."""
    with nearly_full_disk(lab):
        add_files(lab)
        lab.start_macip()
        server = lab.start_ip_file_server(5480 + lab.index)
        lab.boot()
        configure_macip(lab)
        lab.mount_by_address(server, f"192.168.199.1:{5480 + lab.index}")
        copy_both_ways(lab)


def test_macip_direct(lab: Lab) -> None:
    """Give the Mac an address of a network from its own DHCP server, and copy files with another computer there."""
    gateway, lan = (f"aft{name}{lab.index}" for name in ("gw", "lan"))
    inside = {name: ["ip", "netns", "exec", name] for name in (gateway, lan)}
    leases = lab.dir / "leases"
    for name in (gateway, lan):
        subprocess.run(["ip", "netns", "del", name], stderr=subprocess.DEVNULL)
        run(["ip", "netns", "add", name])
        run(["ip", "-n", name, "link", "set", "lo", "up"])
    try:
        run(["ip", "-n", gateway, "link", "add", "eth0", "type", "veth", "peer", "name", "eth0", "netns", lan])
        for name, address in ((gateway, "10.77.0.2/24"), (lan, "10.77.0.1/24")):
            run(["ip", "-n", name, "address", "add", address, "dev", "eth0"])
            run(["ip", "-n", name, "link", "set", "eth0", "up"])
        run(["ip", "-n", gateway, "route", "add", "default", "via", "10.77.0.1"])
        run(["ip", "link", "set", lab.network.add_host_port("ip"), "netns", gateway, "name", "appletalk"])
        run(["ip", "-n", gateway, "link", "set", "appletalk", "up"])

        with nearly_full_disk(lab):
            add_files(lab)
            dhcp = Server("DHCP server", [
                *inside[lan], "dnsmasq", "--conf-file=/dev/null", "--no-daemon", "--user=root", "--port=0", "--log-dhcp",
                "--interface=eth0", "--bind-interfaces", "--dhcp-range=10.77.0.100,10.77.0.150,10m", "--pid-file=",
                f"--dhcp-leasefile={leases}",
            ], lab.dir / "dhcp.log")
            lab.servers.append(dhcp)
            macip = Server("MacIP gateway", [
                *inside[gateway], str(lab.aft), "--log-level", "debug", "macip", "start", "--interface", "appletalk", "--direct",
            ], lab.dir / "macip.log")
            lab.servers.append(macip)
            macip.wait_for("Press Ctrl+C", 30)
            server = lab.start_ip_file_server(548, "10.77.0.1", inside[lan])
            lab.boot()
            configure_macip(lab)
            lab.mount_by_address(server, "10.77.0.1")
            address = leases.read_text().split()[2]
            log(f"The Mac has {address}")
            # The other way, which address translation does not allow.
            run([*inside[lan], "ping", "-c", "3", "-W", "5", address])
            copy_both_ways(lab)  # Shuts the Mac down at the end
            for other in lab.servers:
                other.stop()
    finally:
        for name in (gateway, lan):
            run(["ip", "netns", "del", name])


@contextlib.contextmanager
def nearly_full_disk(lab: Lab) -> Iterator[None]:
    """Share a folder on a disk with less than 2 GB free, and far more used than the Mac has room for.

    The Finder takes the used space it is told for the size of the shared files, and refuses to copy them when
    they would not fit. A disk of its own also keeps the other tests from changing the free space.
    """
    image, disk = lab.dir / "server-disk.img", lab.dir / "server-disk"
    disk.mkdir()
    run(["truncate", "-s", "2G", str(image)])
    run(["mkfs.ext4", "-q", "-m", "0", str(image)])
    run(["mount", "-o", "loop", str(image), str(disk)])
    try:
        run(["fallocate", "-l", "600M", str(disk / "filler")])
        lab.share = disk / "share"
        lab.share.mkdir()
        yield
    finally:
        run(["umount", "--lazy", str(disk)])  # The file server still has it open


def close_panel(lab: Lab, name: str) -> None:
    """Quit a control panel and save its settings, which it always asks about here."""
    lab.mac.key("alt+q")
    time.sleep(6)
    lab.mac.screenshot(f"{name}-save")
    lab.mac.key("Return")
    time.sleep(5)
    lab.mac.screenshot(f"{name}-saved")


def configure_macip(lab: Lab) -> None:
    """Choose AppleTalk (MacIP) as the connection. It is already shown, but the disk has no saved settings and
    the Mac then uses no TCP/IP at all, so switch to PPP and back to give the panel something to save."""
    lab.open_control_panel("TCP")
    for item in (TCP_VIA_PPP, TCP_VIA_MACIP):
        lab.mac.choose_menu(TCP_CONNECT_VIA, item, "tcp-popup")
        time.sleep(3)
    close_panel(lab, "tcp")


def test_dial(lab: Lab) -> None:
    """Dial in with PPP over a serial cable and copy files over the connection."""
    add_files(lab)
    modem = lab.start_dial_in()
    server = lab.start_ip_file_server(5480 + lab.index)
    lab.boot()
    dial(lab, modem)
    lab.mount_by_address(server, f"192.168.200.1:{5480 + lab.index}")
    copy_both_ways(lab)


def dial(lab: Lab, modem: Server) -> None:
    """Dial in as a guest with the first modem in the list. The server answers AT commands itself."""
    mac = lab.mac
    lab.open_control_panel("Modem")
    close_panel(lab, "modem")

    lab.open_control_panel("TCP")
    mac.choose_menu(TCP_CONNECT_VIA, TCP_VIA_PPP, "tcp-popup")
    time.sleep(3)
    close_panel(lab, "tcp")

    lab.open_control_panel("PPP")
    mac.click(*PPP_GUEST)
    time.sleep(2)
    mac.type("5551234")
    mac.screenshot("ppp-number")
    mac.click(*PPP_CONNECT)
    modem.wait_for("[Connected] Guest (PPP) addr=192.168.200.10", 60)
    time.sleep(5)
    mac.screenshot("ppp-connected")
    close_panel(lab, "ppp")
    mac.key("alt+w")
    mac.wait_stable()


# Network Assistant 4.0's client installer. The Mac OS 8.1 disk already has client 3.6.1, set up with
# the password that `aft ana` uses unless told otherwise.
ASSISTANT_IMAGE = "ana/ANA4_Client.raw.img"
ASSISTANT_SHA256 = "9a3fc39d120c081bdbd083c6b017be27d61da3ae77c33383c97ccb4c799e6d7c"
ASSISTANT_PARTS = ":Software Installers:Network Assistant Client:Network Assistant Parts:"
ASSISTANT_CLIENT = "Network Assistant Startup"
ASSISTANT_HOST = "Quadra 650 (OS 8.1)"


def install_assistant_4(lab: Lab) -> None:
    """Replace the Mac's Network Assistant client with version 4.0.3 before it starts."""
    base = load_machine(lab.at.machine)["assetBaseUrl"]
    image = lab.dir / "assistant.img"
    shutil.copyfile(fetch_asset(base, ASSISTANT_IMAGE, lab.cache, ASSISTANT_SHA256), image)
    client = lab.dir / "client.bin"
    with HFSDisk(image) as disk:
        disk.save_macbinary(ASSISTANT_PARTS + ASSISTANT_CLIENT, client)
    with HFSDisk(lab.mac.disk) as disk:
        disk.replace_file(":System Folder:Extensions:", ASSISTANT_CLIENT, client)


def run_assistant(lab: Lab) -> None:
    lab.boot()
    mac, port = lab.mac, lab.network.add_host_port("an")

    def ana(command: str, *args: str, ok: bool = True) -> str:
        argv = [str(lab.aft), "ana", command, "--interface", port, *args]
        result = subprocess.run(argv, capture_output=True, text=True, timeout=90)
        output = result.stdout + result.stderr
        log(f"aft ana {command}: exit {result.returncode}\n{output[-1500:]}")
        if (result.returncode == 0) != ok:
            raise LiveMacError(f"aft ana {command} should have {'worked' if ok else 'failed'}")
        return output

    def shot_of(path: Path) -> bytes:
        """A picture file as RGB rows, without the rows that `Mac.pixels` leaves out."""
        rgb = subprocess.run(["convert", str(path), "-depth", "8", "rgb:-"], capture_output=True, check=True).stdout
        return rgb[len(rgb) - len(mac.pixels()):]

    def looks_like(picture: bytes, tolerance: int) -> bool:
        """Whether nearly the whole screen matches. The rest allows for a cursor and rounded corners."""
        screen = mac.pixels()
        sample = range(0, len(screen), 97)
        same = sum(abs(screen[i] - picture[i]) <= tolerance for i in sample)
        return same > 0.98 * len(sample)

    if ASSISTANT_HOST not in ana("list"):
        raise LiveMacError("The Mac is missing from the list")
    info = ana("info", ASSISTANT_HOST)
    for fact in ("68040", "32 MB", "Mac OS 8.1", "640x480 (32-bit)", "Volumes:        Macintosh HD, Unix"):
        if fact not in info:
            raise LiveMacError(f"Computer Info lacks {fact!r}")

    picture = lab.dir / "observed.png"
    ana("observe", ASSISTANT_HOST, "--out", str(picture), "--duration", "2")
    mac.wait_stable(1)
    if not looks_like(shot_of(picture), 12):
        raise LiveMacError("The observed picture differs from the Mac's screen")

    # The window shows the sender on its first line and the message below the time.
    ana("message", ASSISTANT_HOST, "Save your work")
    mac.wait_ink(158, 150, 300, 160)
    mac.wait_stable(1)
    mac.screenshot("message")
    # Another message waits for the one on screen.
    ana("message", ASSISTANT_HOST, "Then log out")
    for name in ("second-message", "messages-gone"):
        mac.act(lambda: mac.key("Return"))
        mac.screenshot(name)

    ana("lock", ASSISTANT_HOST, "--message", "Eyes up front")
    wait_until("the lock screen", lambda: not mac.shows(*lab.at.ready_pixel, STICKY_YELLOW), 20)
    mac.screenshot("locked")
    ana("unlock", ASSISTANT_HOST)
    wait_until("the desktop to return", lambda: mac.shows(*lab.at.ready_pixel, STICKY_YELLOW), 20)

    def redrawn(before: bytes) -> bool:
        """Whether a window has opened. Selecting an icon changes far less of the screen."""
        after = mac.pixels()
        sample = range(0, len(after), 97)
        return sum(after[i] != before[i] for i in sample) > 0.05 * len(sample)

    before = mac.pixels()
    ana("input", ASSISTANT_HOST, "--action", "double-click", "--x", str(lab.at.hard_disk[0]), "--y", str(lab.at.hard_disk[1]))
    wait_until("the hard disk's window", lambda: redrawn(before), 20)
    mac.wait_stable(1)
    mac.screenshot("double-click")

    before = mac.pixels()
    if "No such application" not in ana("launch", ASSISTANT_HOST, "No Such App", ok=False):
        raise LiveMacError("Opening a missing application should say so")
    ana("launch", ASSISTANT_HOST, "SimpleText")
    wait_until("SimpleText's window", lambda: redrawn(before), 30)
    # The screen never rests while the insertion point blinks.
    time.sleep(3)
    ana("input", ASSISTANT_HOST, "--action", "type", "--text", "Typed by aft")
    ana("input", ASSISTANT_HOST, "--action", "key", "--key", "s", "--modifiers", "command")
    time.sleep(3)
    ana("input", ASSISTANT_HOST, "--action", "type", "--text", "Note")
    mac.screenshot("save")
    mac.key("Return")
    time.sleep(3)
    mac.screenshot("saved")

    data, resource = payload(21, 70_001), payload(22, 30_001)
    package = lab.dir / "Sent.bin"
    package.write_bytes(macbinary("Sent", data, resource))
    ana("copy", ASSISTANT_HOST, str(package), "--dest", "desktop")

    slide = lab.dir / "slide.png"
    subprocess.run(["convert", "-size", f"{mac.width}x{mac.height}", "gradient:red-blue", str(slide)], check=True)
    share = Server("share screen", [
        str(lab.aft), "ana", "share-screen", ASSISTANT_HOST, "--interface", port, "--image", str(slide), "--duration", "25",
    ], lab.dir / "share-screen.log")
    lab.servers.append(share)
    # Classic clients get 16-bit colour, so neighbouring shades merge.
    expected = shot_of(slide)
    wait_until("the shared picture", lambda: looks_like(expected, 12), 40)
    mac.screenshot("shared")
    share.stop()
    wait_until("the shared picture to go", lambda: not looks_like(expected, 12), 60)

    ana("shutdown", ASSISTANT_HOST)
    mac.wait_power_off()
    with HFSDisk(mac.disk) as disk:
        note = disk.find(":", "Note")
        if note is None or disk.read_file(note)[0] != b"Typed by aft":
            raise LiveMacError(f"The typed note is wrong or missing: {note}")
        got_data, got_resource = disk.read_file(":Desktop Folder:Sent")
        # Bytes 16 to 255 of a resource fork belong to the system and the application
        # (*Inside Macintosh: More Macintosh Toolbox*, Ch. 1), and the Mac fills in some of them.
        if got_data != data or got_resource[:16] + got_resource[256:] != resource[:16] + resource[256:]:
            raise LiveMacError("The copied file differs")


def test_assistant(lab: Lab) -> None:
    """Manage a Mac that has Network Assistant client 3.6.1"""
    run_assistant(lab)


def test_assistant_4(lab: Lab) -> None:
    """Manage a Mac that has Network Assistant client 4.0.3"""
    install_assistant_4(lab)
    run_assistant(lab)


# Apple Remote Access 3.1.3. Its installer accepts Mac OS 8.1, where the client then cannot start because it
# needs a PowerPC, and refuses Mac OS 9, where the client runs.
REMOTE_ACCESS = "arap/ARA_Client_Only_3.1.3.smi_.bin"
REMOTE_ACCESS_FILES = {
    ":System Folder:Extensions:": ("OpenTpt Modem", "OpenTpt Remote Access", "OpenTpt Serial Arbitrator", "Remote Only"),
    ":System Folder:Control Panels:": ("DialAssist", "Modem", "Remote Access"),
}


def test_arap(lab: Lab) -> None:
    """Dial in with Apple Remote Access (ARAP 2.0) and copy files to and from a server behind the dial-in server."""
    add_files(lab)
    with Lab(f"{lab.name}-installer", MAC_OS_81, lab.index + 100, lab.aft, lab.root, lab.cache, lab.shots) as helper:
        install_remote_access(helper, lab.mac.disk)
    # The Mac's own network has no server and no zones, so whatever it finds came over the phone line.
    with Network(f"{lab.network.prefix}r") as remote:
        modem = lab.start_dial_in("--bridge-port", f"{remote.add_host_port('ar')}:200-205:There")
        server = lab.start_file_server(remote)
        try:
            lab.boot()
            dial_arap(lab, modem)
            lab.mount(server, zone_row=1)
            copy_both_ways(lab)
        finally:
            server.stop()  # Both hold a port of the remote network
            modem.stop()


def install_remote_access(lab: Lab, target: Path) -> None:
    """Run Apple's installer and copy the files that it installs to another Mac's disk."""
    mac = lab.mac
    with HFSDisk(mac.disk) as disk:
        disk.add_macbinary(":Desktop Folder:", mac.fetch(REMOTE_ACCESS))
    lab.boot()
    mac.click(*EMPTY_DESKTOP)
    mac.type("ara")
    time.sleep(2)
    mac.key("alt+o")  # A disk image that mounts itself
    time.sleep(10)
    mac.key("alt+o")
    time.sleep(4)
    mac.type("install")
    time.sleep(2)
    mac.key("alt+o")
    time.sleep(9)
    mac.screenshot("welcome")
    mac.key("Return")
    time.sleep(6)
    mac.screenshot("licence")
    mac.click(*INSTALLER_AGREE)
    for step in ("install", "quit-other-applications"):
        time.sleep(8)
        mac.screenshot(step)
        mac.key("Return")
    time.sleep(24)
    mac.wait_stable(5, timeout=180)  # The installer animates the cursor for as long as it works
    mac.screenshot("installed")
    mac.stop()
    with HFSDisk(mac.disk) as source:
        files = []
        for folder, names in REMOTE_ACCESS_FILES.items():
            for name in names:
                files.append((folder, lab.dir / f"{name}.bin"))
                source.save_macbinary(folder + name, files[-1][1])
    with HFSDisk(target) as disk:
        for folder, file in files:
            disk.add_macbinary(folder, file)


def dial_arap(lab: Lab, modem: Server) -> None:
    """Dial in as a guest with the first modem in the list. The server answers AT commands itself."""
    mac = lab.mac
    lab.open_control_panel("Modem")
    mac.key("Return")  # "The previous selection for port could not be found"
    time.sleep(2)
    close_panel(lab, "modem")

    lab.open_control_panel("Remote")
    mac.click(*ARAP_OPTIONS)
    time.sleep(4)
    mac.click(*ARAP_PROTOCOL_TAB)
    time.sleep(2)
    mac.choose_menu(ARAP_PROTOCOL, ARAP_PROTOCOL_ARAP, "protocol-popup")  # "Automatic" starts with PPP
    time.sleep(2)
    mac.screenshot("protocol")
    mac.key("Return")
    time.sleep(3)
    mac.click(*ARAP_GUEST)
    time.sleep(1)
    mac.type("5551234")
    mac.screenshot("arap-number")
    mac.click(*ARAP_CONNECT)
    modem.wait_for("[Connected] Guest (ARAP 2.0)", 60)
    time.sleep(5)
    mac.screenshot("arap-connected")
    close_panel(lab, "arap")  # The connection stays, but the panel's clock would never let the screen settle
    mac.key("alt+w")
    mac.wait_stable()


CHAT_RELEASE = "https://github.com/kalleboo/GlobalTalk-Chat/releases/download/release-1.2/"
CHAT_SHA256 = "cad56434e043b237aeaf42ba13f3ce69bdaf3aeae7a32178b3c8ac37158e7f0d"
CHAT_ROOM = "Test Room"


def fetch_chat_app(lab: Lab) -> Path:
    """Download the released GlobalTalk Chat and unpack it with `aft`. Returns a MacBinary file."""
    archive = fetch_asset(CHAT_RELEASE, "GlobalTalk-Chat-1.2.sit", lab.cache, CHAT_SHA256)
    unpacked = lab.dir / "chat-app"
    unpacked.mkdir()
    done = subprocess.run([str(lab.aft), "mac", "decode", str(archive), "--output-dir", str(unpacked)], capture_output=True, text=True)
    log(f"Unpacked GlobalTalk Chat ({done.returncode}): {done.stdout}{done.stderr}")
    for file in sorted(path for path in unpacked.rglob("*") if path.is_file() and not path.name.startswith("._")):
        packed = lab.dir / "chat-app.bin"
        run([str(lab.aft), "mac", "encode", str(file), "--format", "macbinary", "--output", str(packed)])
        kind = packed.read_bytes()[65:73]
        log(f"{file.relative_to(unpacked)}: {kind!r}, {packed.stat().st_size} bytes")
        if kind.startswith(b"APPL"):
            return packed
    raise LiveMacError("No application in GlobalTalk Chat's archive")


def open_chat(mac: Mac) -> None:
    mac.click(*EMPTY_DESKTOP)
    mac.type("globaltalk")
    time.sleep(2)
    mac.key("alt+o")
    time.sleep(8)
    mac.screenshot("chat-opened")


def join_chat(mac: Mac, nickname: str) -> None:
    """Open GlobalTalk Chat and join the first room in its list."""
    open_chat(mac)
    mac.key("alt+n")
    time.sleep(6)  # It looks for zones and rooms; the caret never lets the screen settle
    mac.screenshot("rooms")
    mac.click(*CHAT_FIRST_ROOM)
    mac.type(nickname)
    mac.screenshot("room-chosen")
    mac.key("Return")
    time.sleep(3)


# The Join Room dialog is centered on the screen, and its list starts 68 pixels below its top.
CHAT_FIRST_ROOM = (270, 180)
CHAT_TEXT_FIELD = (150, 295)


def host_chat(mac: Mac, name: str) -> None:
    """Open a room in GlobalTalk Chat itself. Hosting must be turned on first, for the next start."""
    open_chat(mac)
    mac.choose_menu((89, 10), (120, 156), "preferences")
    time.sleep(3)
    mac.click(93, 97)  # Enable hosting
    time.sleep(2)
    mac.key("Return")  # An alert says that it must be opened again
    time.sleep(1)
    mac.screenshot("hosting-on")
    mac.key("alt+w")
    time.sleep(1)
    mac.key("alt+q")
    time.sleep(4)
    open_chat(mac)
    mac.choose_menu((175, 10), (195, 28), "new-room")  # Host, New Room...
    time.sleep(3)
    mac.click(224, 114)  # Room name
    mac.key("alt+a")
    mac.type(name)
    mac.screenshot("room-named")
    mac.click(301, 145)  # Start
    time.sleep(6)
    mac.screenshot("room-hosted")


def test_chat(lab: Lab) -> None:
    """Three Macs and `aft` talk in one room with the real GlobalTalk Chat."""
    app = fetch_chat_app(lab)
    people = {"Ada": (lab.mac, SYSTEM_755), "Grace": (lab.add_mac("grace", SYSTEM_755), SYSTEM_755),
              "Alan": (lab.add_mac("alan", MAC_OS_81), MAC_OS_81)}
    for mac, _ in people.values():
        with HFSDisk(mac.disk) as disk:
            disk.add_macbinary(":Desktop Folder:", app)
    room = Server("chat room", [
        str(lab.aft), "--log-level", "debug", "chat", "serve", "--name", CHAT_ROOM, "--interface", lab.network.add_host_port("ch"),
    ], lab.dir / "chat-room.log")
    lab.servers.append(room)
    room.wait_for(f"Chat room '{CHAT_ROOM}' is open", 30)
    with concurrent.futures.ThreadPoolExecutor() as pool:
        list(pool.map(lambda name: boot_to_desktop(*people[name], timeout=180), ("Ada", "Alan")))
    # Grace's disk is a copy of Ada's, so both Macs have one name. The second to start says so in an alert
    # and waits. Starting them together left it to chance whether there was one.
    boot_to_desktop(*people["Grace"], timeout=180, answer_alerts=True)

    for name, (mac, _) in people.items():
        join_chat(mac, name)
        room.wait_for(f"{name} joined", 30)
        mac.screenshot("joined")
    for name, (mac, _) in people.items():
        mac.click(*CHAT_TEXT_FIELD)
        mac.type(f"Hello from {name}")
        mac.key("Return")
        room.wait_for(f"{name}: Hello from {name}", 30)
    client = lab.network.add_host_port("cc")
    run([str(lab.aft), "chat", "send", CHAT_ROOM, "Un caf\u00e9?", "--computer-name", "Terminal", "--interface", client])
    room.wait_for("Terminal: Un caf\u00e9?", 5)
    time.sleep(10)  # Each Mac asks for new messages every few seconds
    for mac, _ in people.values():
        mac.screenshot("conversation")

    lab.mac.key("alt+q")
    room.wait_for("Ada left", 30)
    people["Grace"][0].stop()  # A Mac that is switched off does not say goodbye
    room.wait_for("Grace left", 150)
    time.sleep(8)
    people["Alan"][0].screenshot("others-left")

    host_chat(lab.mac, "Mac Room")
    run([str(lab.aft), "chat", "send", "Mac Room", "Hello from aft", "--computer-name", "Terminal", "--interface", client])
    time.sleep(3)
    lab.mac.screenshot("aft-visited")


def test_lobby(lab: Lab) -> None:
    """Three Macs on the networks of two linked computers talk in the Lobby: two with the real GlobalTalk Chat, and
    Alan with our own AfterTalk Chat (classic/chat)."""
    app = fetch_chat_app(lab)
    own_app = lab.dir / "aftertalk-chat.bin"
    own_app.write_bytes(live_chat_app.named(live_chat_app.PROGRAM.read_bytes(), live_chat_app.NAME))
    with Network(f"{lab.network.prefix}r") as far:
        # The name, its Mac, the system and the computer that runs the Lobby there.
        people = {"Ada": (lab.mac, SYSTEM_755, "Anna"), "Grace": (lab.add_mac("grace", SYSTEM_755), SYSTEM_755, "Anna"),
                  "Alan": (lab.add_mac("alan", MAC_OS_81, far), MAC_OS_81, "Ben")}
        alan = people["Alan"][0]
        with_globaltalk = [(mac, system) for mac, system, _ in people.values() if mac is not alan]
        for mac, _ in with_globaltalk:
            with HFSDisk(mac.disk) as disk:
                disk.add_macbinary(":Desktop Folder:", app)
        live_chat_app.install(alan, own_app)
        relay_url = lab.start_relay()
        nodes: Dict[str, Server] = {}
        try:
            for name, seed, network in (("Anna", "a1" * 32, lab.network), ("Ben", "b2" * 32, far)):
                options = []
                if nodes:
                    ready = next(line for line in nodes["Anna"].text().splitlines() if '"event":"ready"' in line)
                    options = ["--trust", json.loads(ready)["peerCode"]]
                nodes[name] = Server(name, [
                    str(lab.aft), "--log-level", "debug", "p2p", "run", "--relay", relay_url, "--no-stun", "--auto-approve",
                    "--no-auto-lan-bridge", "--status-json", "--name", name, "--zone", name, "--seed-hex", seed,
                    "--interface", network.add_host_port("lo"), "--join-lobby", *options,
                ], lab.dir / f"{name.lower()}.log")
                nodes[name].wait_for('"event":"ready"', 30)
            nodes["Anna"].wait_for('"event":"peer_connected"', 60)
            alan.boot()
            with concurrent.futures.ThreadPoolExecutor() as pool:
                # The two with the same system have the same name, which one of them says in an alert.
                list(pool.map(lambda person: boot_to_desktop(person[0], person[1], timeout=180, answer_alerts=True), with_globaltalk))
            for name, (mac, _, _) in people.items():
                if mac is alan:
                    live_chat_app.enter_room(mac, name)
                else:
                    join_chat(mac, name)
                for node in nodes.values():  # Everyone is seen on both computers
                    wait_until(f"{name} in the Lobby", lambda: name in lobby_people(node), 30)
                mac.screenshot("joined")
            for name, (mac, _, here) in people.items():
                if mac is not alan:
                    mac.click(*CHAT_TEXT_FIELD)
                mac.type(f"Hello from {name}")
                mac.key("Return")
                for node in nodes.values():
                    node.wait_for(f'"name":"{name}","node":"{here}","text":"Hello from {name}"', 30)
            time.sleep(10)  # Each Mac asks for new messages every few seconds
            for mac, _, _ in people.values():
                mac.screenshot("conversation")
            alan.key("alt+q")
            wait_until("Alan to leave", lambda: "Alan" not in lobby_people(nodes["Anna"]), 30)
            time.sleep(8)
            lab.mac.screenshot("alan-left")
        finally:
            for node in nodes.values():  # They hold ports of both networks
                node.stop()


def lobby_people(node: Server) -> List[str]:
    """Who is in the Lobby now, as a computer last told."""
    told = [line for line in node.text().splitlines() if '"event":"lobby_people"' in line]
    return [person for place in json.loads(told[-1])["nodes"] for person in place["people"]] if told else []


# --shard deals these out in turn, so a test in the middle would change which ones share a machine. Add new ones at the end.
TESTS: Dict[str, Tuple[Callable[[Lab], None], Desktop]] = {
    "copy-7.5.5": (test_mount_and_copy, SYSTEM_755),
    "print-7.5.5": (test_print, SYSTEM_755),
    "disconnect-7.5.5": (test_disconnect_mid_write, SYSTEM_755),
    "friends-7.5.5": (test_friends, SYSTEM_755),
    "copy-8.1": (test_mount_and_copy, MAC_OS_81),
    "print-8.1": (test_print, MAC_OS_81),
    "disconnect-8.1": (test_disconnect_mid_write, MAC_OS_81),
    "friends-8.1": (test_friends, MAC_OS_81),
    "tunnel-7.5.5": (test_tunnel, SYSTEM_755),
    "tunnel-8.1": (test_tunnel, MAC_OS_81),
    "ltoudp-7.5.5": (test_ltoudp, SYSTEM_755),
    "tashtalk-8.1": (test_tashtalk, MAC_OS_81),
    "killed-8.1": (test_server_killed, MAC_OS_81),
    "killed-7.5.5": (test_server_killed, SYSTEM_755),
    "macip-8.1": (test_macip, MAC_OS_81),
    "macip-direct-8.1": (test_macip_direct, MAC_OS_81),
    "dial-8.1": (test_dial, MAC_OS_81),
    "assistant-8.1": (test_assistant, MAC_OS_81),
    "assistant4-8.1": (test_assistant_4, MAC_OS_81),
    "arap-9.0.4": (test_arap, MAC_OS_904),
    "networks-7.5.5": (test_two_networks, SYSTEM_755),
    "chat-7.5.5": (test_chat, SYSTEM_755),
    "lobby-7.5.5": (test_lobby, SYSTEM_755),
}
# Three Macs at once slow down the other tests, so these only run when they are named.
RUN_ALONE = {"chat-7.5.5", "lobby-7.5.5"}


def run_test(name: str, index: int, args: argparse.Namespace) -> bool:
    threading.current_thread().name = name
    started = time.monotonic()
    test, desktop = TESTS[name]
    lab = Lab(name, desktop, index, args.aft.resolve(), args.work, args.cache, args.shots)
    try:
        with lab:
            try:
                test(lab)
            except Exception:
                for mac in lab.macs:
                    try:
                        mac.screenshot("failure")
                        mac.log_activity()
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
    parser.add_argument("tests", nargs="*", metavar="test", help=f"tests to run (default: all but {', '.join(sorted(RUN_ALONE))}): {', '.join(TESTS)}")
    parser.add_argument("--aft", type=Path, required=True, help="the aft binary to test")
    parser.add_argument("--work", type=Path, default=ROOT / "work", help="scratch directory")
    parser.add_argument("--cache", type=Path, default=ROOT / "assets", help="downloaded ROMs and disk images")
    parser.add_argument("--shots", type=Path, default=ROOT / "shots", help="screenshot directory")
    parser.add_argument("--print-screenshots", action="store_true", help="also write screenshots to the log as base64")
    parser.add_argument("--shard", default="1/1", metavar="N/COUNT", help="run only the Nth of COUNT parts of the tests")
    args = parser.parse_args()
    shard, _, shards = args.shard.partition("/")
    if not (shard.isdecimal() and shards.isdecimal() and 1 <= int(shard) <= int(shards)):
        parser.error(f"--shard must look like 1/2, not '{args.shard}'")
    names = (args.tests or [name for name in TESTS if name not in RUN_ALONE])[int(shard) - 1 :: int(shards)]
    for name in names:
        if name not in TESTS:
            parser.error(f"unknown test '{name}'")
    if os.geteuid() != 0:
        parser.error("must run as root to create network interfaces")
    shutil.rmtree(args.shots, ignore_errors=True)

    # Macs share a processor well, but one that waits too long for its turn misses clicks.
    with concurrent.futures.ThreadPoolExecutor(max_workers=2 * (os.cpu_count() or 1)) as pool:
        futures = [pool.submit(run_test, name, index, args) for index, name in enumerate(names)]
        passed = [future.result() for future in futures]
    if args.print_screenshots:
        print_screenshots(sorted(args.shots.rglob("*.png")))
    for name, ok in zip(names, passed):
        print(f"{'PASS' if ok else 'FAIL'}  {name}: {(TESTS[name][0].__doc__ or '').strip()}")
    return 0 if all(passed) else 1


if __name__ == "__main__":
    sys.exit(main())
