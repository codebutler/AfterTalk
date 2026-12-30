"""Drives real emulated Classic Macs on a private Ethernet segment (Linux, root).

Each guest is an unmodified Basilisk II process with its own virtual X display.
Guests and the real `aft` servers are ports on one Linux bridge, so every byte
crosses a real network interface:

    BasiliskII --tun/tap--+
                          +-- bridge --veth-- aft afp serve
    BasiliskII --tun/tap--+          \\-veth-- aft print serve

Nothing here interprets AppleTalk. Tests judge results from files on disk.
"""

from __future__ import annotations

import base64
import hashlib
import json
import os
import shutil
import signal
import subprocess
import time
import urllib.request
from pathlib import Path
from typing import Callable, Dict, List, Optional, Sequence, Tuple

REPO_ROOT = Path(__file__).resolve().parents[2]
MACHINES_JSON = REPO_ROOT / "scripts" / "wasm" / "demo" / "machines.json"

# Rows covered by the menu bar, whose blinking clock would defeat stability checks.
MENU_BAR_ROWS = 20


class LiveMacError(RuntimeError):
    """A guest or server did not do what the test needed."""


def log(message: str) -> None:
    print(f"[{time.strftime('%H:%M:%S')}] {message}", flush=True)


def run(argv: Sequence[str], **kwargs) -> subprocess.CompletedProcess:
    return subprocess.run(list(argv), check=True, **kwargs)


def wait_until(what: str, check: Callable[[], object], timeout: float, interval: float = 0.5):
    """Return the first truthy `check()` result, or raise after `timeout` seconds."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        result = check()
        if result:
            return result
        time.sleep(interval)
    raise LiveMacError(f"Timed out after {timeout:.0f}s waiting for {what}")


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def load_machine(machine_id: str) -> dict:
    """Return the web demo's definition of a machine, plus its asset base URL."""
    doc = json.loads(MACHINES_JSON.read_text(encoding="utf-8"))
    for machine in doc["machines"]:
        if machine["id"] == machine_id:
            return {**machine, "assetBaseUrl": doc["defaultAssetBaseUrl"]}
    raise LiveMacError(f"No machine '{machine_id}' in {MACHINES_JSON}")


def fetch_asset(base_url: str, relative: str, cache_dir: Path) -> Path:
    """Download one ROM or disk image into the cache unless it is already there."""
    target = cache_dir / relative
    if target.is_file():
        return target
    target.parent.mkdir(parents=True, exist_ok=True)
    partial = target.with_name(target.name + ".partial")
    # The storage host answers 403 to urllib's default User-Agent.
    request = urllib.request.Request(base_url + relative, headers={"User-Agent": "curl/8"})
    with urllib.request.urlopen(request, timeout=120) as response, partial.open("wb") as out:
        shutil.copyfileobj(response, out)
    partial.rename(target)
    log(f"Downloaded {relative} ({target.stat().st_size} bytes, sha256 {sha256(target)})")
    return target


class Network:
    """One Ethernet segment: a Linux bridge with a port per station."""

    def __init__(self, bridge: str = "aftbr0"):
        self.bridge = bridge
        self._veths: List[str] = []

    def __enter__(self) -> "Network":
        subprocess.run(["ip", "link", "del", self.bridge], stderr=subprocess.DEVNULL)
        # Snooping would drop AppleTalk's multicast frames, which no host "joins" via IGMP.
        run(["ip", "link", "add", self.bridge, "type", "bridge", "stp_state", "0", "mcast_snooping", "0"])
        run(["ip", "link", "set", self.bridge, "up"])
        return self

    def __exit__(self, *_exc) -> None:
        for name in self._veths:
            subprocess.run(["ip", "link", "del", name], stderr=subprocess.DEVNULL)
        subprocess.run(["ip", "link", "del", self.bridge], stderr=subprocess.DEVNULL)

    def add_host_port(self, name: str) -> str:
        """Create a veth pair with one end on the bridge; return the host-side interface."""
        peer = f"{name}p"
        subprocess.run(["ip", "link", "del", name], stderr=subprocess.DEVNULL)
        run(["ip", "link", "add", name, "type", "veth", "peer", "name", peer])
        run(["ip", "link", "set", peer, "master", self.bridge, "up"])
        run(["ip", "link", "set", name, "up"])
        self._veths.append(name)
        return name


class Server:
    """A real `aft` process whose output goes to a log file."""

    def __init__(self, name: str, argv: Sequence[str], log_path: Path):
        self.name = name
        self.log_path = log_path
        self._log = log_path.open("wb")
        log(f"Starting {name}: {' '.join(argv)}")
        self.process = subprocess.Popen(list(argv), stdout=self._log, stderr=subprocess.STDOUT)

    def text(self) -> str:
        return self.log_path.read_text(encoding="utf-8", errors="replace")

    def size(self) -> int:
        return self.log_path.stat().st_size

    def wait_for(self, needle: str, timeout: float, since: int = 0) -> None:
        def seen() -> bool:
            self.assert_alive()
            return needle in self.log_path.read_bytes()[since:].decode("utf-8", errors="replace")

        wait_until(f"{self.name} to log '{needle}'", seen, timeout)

    def assert_alive(self) -> None:
        code = self.process.poll()
        if code is not None:
            tail = "\n".join(self.text().splitlines()[-40:])
            raise LiveMacError(f"{self.name} exited with status {code}:\n{tail}")

    def stop(self) -> None:
        if self.process.poll() is None:
            self.process.send_signal(signal.SIGTERM)
            try:
                self.process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()
        self._log.close()


class Mac:
    """One Basilisk II guest: its own disk copy, X display and bridge port."""

    def __init__(self, machine_id: str, network: Network, work_dir: Path, cache_dir: Path, shots_dir: Path, display: int):
        self.machine = load_machine(machine_id)
        self.id = machine_id
        self.network = network
        self.dir = work_dir / machine_id
        self.shots_dir = shots_dir
        self.display = f":{display}"
        self.width = self.machine["screenWidth"]
        self.height = self.machine["screenHeight"]
        self.disk = self.dir / "disk.dsk"
        self._cache = cache_dir
        self._processes: List[subprocess.Popen] = []
        self._shot = 0
        self._env = {**os.environ, "DISPLAY": self.display, "SDL_VIDEODRIVER": "x11", "SDL_AUDIODRIVER": "dummy"}

    # Setup

    def prepare(self) -> None:
        """Copy the pristine disk and write the emulator's configuration."""
        shutil.rmtree(self.dir, ignore_errors=True)
        self.dir.mkdir(parents=True)
        self.shots_dir.mkdir(parents=True, exist_ok=True)
        base, assets = self.machine["assetBaseUrl"], self.machine["assets"]
        rom = fetch_asset(base, assets["rom"], self._cache)
        shutil.copyfile(fetch_asset(base, assets["disk"], self._cache), self.disk)

        # Basilisk II names its own tap device, so this hook plugs it into the bridge.
        hook = self.dir / "plug-in"
        hook.write_text(
            "#!/bin/sh\n"
            f'[ "$2" = up ] || exit 0\necho "$1" > {self.dir}/tap\n'
            f'ip link set "$1" master {self.network.bridge} up\n'
        )
        hook.chmod(0o755)

        prefs = [
            f"rom {rom}",
            f"disk {self.disk}",
            f"screen win/{self.width}/{self.height}",
            f"ramsize {self.machine['ramBytes']}",
            f"modelid {self.machine.get('modelid', 14)}",
            f"cpu {self.machine.get('cpu', 4)}",
            "fpu true",
            "ether tun",
            f"etherconfig {hook}",
            "frameskip 1",
            "nocdrom true",
            "nosound true",
            "nogui true",
            "keyboardtype 5",
            "swap_opt_cmd true",
            "idlewait true",
        ]
        self.dir.joinpath("prefs").write_text("\n".join(prefs) + "\n")

    def boot(self) -> None:
        log(f"{self.id}: booting")
        self._spawn(["Xvfb", self.display, "-screen", "0", f"{self.width}x{self.height}x24", "-ac", "-noreset"], "xvfb")
        wait_until("Xvfb", lambda: self._x(["xdotool", "getdisplaygeometry"], check=False).returncode == 0, 15)
        self._spawn(["BasiliskII", "--config", str(self.dir / "prefs")], "emulator")
        window = wait_until(
            "the emulator window",
            lambda: self._x(["xdotool", "search", "--name", "Basilisk"], check=False).stdout.split(),
            30,
        )[-1].decode()
        # There is no window manager, so place and focus the window directly.
        self._x(["xdotool", "windowmove", window, "0", "0"])
        self._x(["xdotool", "windowfocus", window])

    def _spawn(self, argv: Sequence[str], name: str) -> None:
        env = {**self._env, "HOME": str(self.dir)}
        with self.dir.joinpath(f"{name}.log").open("wb") as out:
            self._processes.append(subprocess.Popen(list(argv), stdout=out, stderr=subprocess.STDOUT, env=env))

    def stop(self) -> None:
        """Power the guest off without shutting it down."""
        for process in reversed(self._processes):
            if process.poll() is None:
                process.kill()
            process.wait()
        self._processes.clear()

    # Network cable

    def set_cable(self, connected: bool) -> None:
        tap = self.dir.joinpath("tap").read_text().strip()
        run(["ip", "link", "set", tap, *(["master", self.network.bridge] if connected else ["nomaster"])])
        log(f"{self.id}: network cable {'connected' if connected else 'unplugged'}")

    # Input

    def _x(self, argv: Sequence[str], check: bool = True) -> subprocess.CompletedProcess:
        return subprocess.run(list(argv), check=check, env=self._env, capture_output=True)

    def move(self, x: int, y: int) -> None:
        self._x(["xdotool", "mousemove", str(x), str(y)])
        time.sleep(0.15)

    def click(self, x: int, y: int, count: int = 1) -> None:
        self.move(x, y)
        for _ in range(count):
            self._x(["xdotool", "mousedown", "1"])
            time.sleep(0.08)
            self._x(["xdotool", "mouseup", "1"])
            time.sleep(0.08)

    def drag(self, start: Tuple[int, int], end: Tuple[int, int], steps: int = 12) -> None:
        """Press at `start`, travel to `end`, release. Also opens and picks from menus."""
        self.move(*start)
        self._x(["xdotool", "mousedown", "1"])
        time.sleep(0.4)
        for step in range(1, steps + 1):
            x = start[0] + (end[0] - start[0]) * step // steps
            y = start[1] + (end[1] - start[1]) * step // steps
            self._x(["xdotool", "mousemove", str(x), str(y)])
            time.sleep(0.05)
        time.sleep(0.4)
        self._x(["xdotool", "mouseup", "1"])
        time.sleep(0.2)

    def key(self, *keys: str) -> None:
        """Press keys in turn, e.g. `key("Return")` or `key("alt+o")` (alt is Command)."""
        for name in keys:
            self._x(["xdotool", "key", "--delay", "80", name])
            time.sleep(0.15)

    def type(self, text: str) -> None:
        self._x(["xdotool", "type", "--delay", "90", text])
        time.sleep(0.2)

    # Screen

    def pixels(self) -> bytes:
        """The screen below the menu bar as raw RGB rows."""
        raw = self._x(["import", "-window", "root", "-depth", "8", "rgb:-"]).stdout
        return raw[self.width * 3 * MENU_BAR_ROWS:]

    def wait_stable(self, quiet: float = 2.0, timeout: float = 60) -> None:
        """Wait until the screen has not changed for `quiet` seconds."""
        deadline = time.monotonic() + timeout
        last, since = self.pixels(), time.monotonic()
        while time.monotonic() - since < quiet:
            if time.monotonic() > deadline:
                raise LiveMacError(f"{self.id}: screen still changing after {timeout:.0f}s")
            time.sleep(0.25)
            now = self.pixels()
            if now != last:
                last, since = now, time.monotonic()

    def screenshot(self, name: str) -> Path:
        self._shot += 1
        path = self.shots_dir / f"{self.id}-{self._shot:02d}-{name}.png"
        self._x(["import", "-window", "root", "-strip", "-colors", "64", f"png8:{path}"])
        log(f"{self.id}: screenshot {path.name}")
        return path


def print_screenshots(paths: Sequence[Path]) -> None:
    """Write screenshots to the job log as base64, for readers who can't fetch artifacts."""
    for path in paths:
        print(f"@@SHOT {path.name} {base64.b64encode(path.read_bytes()).decode()}", flush=True)
