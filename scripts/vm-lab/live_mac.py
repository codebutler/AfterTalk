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
import binascii
import hashlib
import json
import os
import secrets
import shutil
import signal
import struct
import subprocess
import threading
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
    # Tests run in parallel, each in a thread named after it.
    print(f"[{time.strftime('%H:%M:%S')} {threading.current_thread().name}] {message}", flush=True)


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


_fetch_lock = threading.Lock()


def fetch_asset(base_url: str, relative: str, cache_dir: Path, digest: Optional[str] = None) -> Path:
    """Download one ROM or disk image into the cache unless it is already there, and check its SHA-256."""
    with _fetch_lock:
        path = _fetch(base_url, relative, cache_dir)
    if digest and sha256(path) != digest:
        raise LiveMacError(f"{relative} has the wrong SHA-256: {sha256(path)}")
    return path


def _fetch(base_url: str, relative: str, cache_dir: Path) -> Path:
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


def appletalk_pram() -> bytes:
    """Parameter RAM with AppleTalk active on Ethernet, so no guest setup is needed.

    Everything but the two AppleTalk fields repeats Basilisk II's own defaults
    (`InitAll` in its `main.cpp`), which it applies only when the signature is missing.
    """
    pram = bytearray(256)
    pram[0x01] = 0x80  # Don't wait for SCSI devices at startup
    pram[0x08:0x0C] = bytes([0x13, 0x88, 0x00, 0xCC])
    pram[0x0C:0x10] = b"NuMc"  # Signature: contents are valid
    pram[0x10:0x20] = bytes([0xA8, 0, 0, 0x22, 0xCC, 0x0A, 0xCC, 0x0A, 0, 0, 0, 0, 0, 0x02, 0x63, 0])
    pram[0x13] = 0x21  # SPConfig: port B in use by AppleTalk
    pram[0x77] = 0x01  # Default OS: Mac OS
    # Network connection: 'adev' resource 10, EtherTalk Phase 2. Found by experiment.
    pram[0xE0:0xE4] = bytes([0x00, 0xF1, 0x00, 0x0A])
    return bytes(pram)


def x_authority(cookie: bytes) -> bytes:
    """An Xauthority file (libXau's Xauth(3) format) whose one cookie fits any display."""
    any_display = b"\xff\xff"  # FamilyWild
    fields = (b"", b"", b"MIT-MAGIC-COOKIE-1", cookie)  # Address, display number, name, data
    return any_display + b"".join(struct.pack(">H", len(field)) + field for field in fields)


def macbinary(name: str, data: bytes, resource: bytes) -> bytes:
    """Encode a file with both forks as MacBinary II."""
    encoded = name.encode("mac_roman")
    header = bytearray(128)
    header[1] = len(encoded)
    header[2:2 + len(encoded)] = encoded
    header[65:73] = b"BINAaftk"
    struct.pack_into(">II", header, 83, len(data), len(resource))
    header[122] = header[123] = 129
    struct.pack_into(">H", header, 124, binascii.crc_hqx(bytes(header[:124]), 0))
    return bytes(header) + b"".join(fork + bytes(-len(fork) % 128) for fork in (data, resource))


def macbinary_forks(blob: bytes) -> Tuple[bytes, bytes]:
    """Return the data and resource forks of a MacBinary file."""
    data_length, resource_length = struct.unpack_from(">II", blob, 83)
    resource_start = 128 + data_length + (-data_length % 128)
    return blob[128:128 + data_length], blob[resource_start:resource_start + resource_length]


def appledouble_resource(blob: bytes) -> bytes:
    """Return the resource fork (entry 2) of an AppleDouble file (RFC 1740, Appendix B)."""
    if blob[:4] != b"\x00\x05\x16\x07":
        raise LiveMacError(f"Not an AppleDouble file: it starts with {blob[:4].hex()}")
    for index in range(struct.unpack_from(">H", blob, 24)[0]):
        entry, offset, length = struct.unpack_from(">III", blob, 26 + 12 * index)
        if entry == 2:
            return blob[offset:offset + length]
    return b""


class HFSDisk:
    """Reads and writes a powered-off guest's disk image with hfsutils."""

    def __init__(self, image: Path):
        self.image = image
        # hfsutils keeps its current volume in $HOME/.hcwd, so give each disk its own.
        self._env = {**os.environ, "HOME": str(image.parent)}

    def __enter__(self) -> "HFSDisk":
        self._run("hmount", str(self.image))
        return self

    def __exit__(self, *_exc) -> None:
        self._run("humount")

    def _run(self, *argv: str) -> bytes:
        # Mac file names are MacRoman bytes on the command line.
        encoded = [arg.encode("mac_roman") for arg in argv]
        result = subprocess.run(encoded, env=self._env, capture_output=True)
        if result.returncode:
            raise LiveMacError(f"{' '.join(argv)}: {result.stderr.decode('mac_roman').strip()}")
        return result.stdout

    def add_file(self, folder: str, name: str, data: bytes, resource: bytes) -> None:
        local = self.image.parent / "transfer.bin"
        local.write_bytes(macbinary(name, data, resource))
        self.add_macbinary(folder, local)

    def add_macbinary(self, folder: str, local: Path) -> None:
        self._run("hcopy", "-m", str(local), folder)

    def save_macbinary(self, path: str, local: Path) -> None:
        self._run("hcopy", "-m", path, str(local))

    def read_file(self, path: str) -> Tuple[bytes, bytes]:
        local = self.image.parent / "transfer.bin"
        local.unlink(missing_ok=True)
        self.save_macbinary(path, local)
        return macbinary_forks(local.read_bytes())

    def find(self, folder: str, name: str) -> Optional[str]:
        """The path of the first file with a name in a folder or the folders inside it."""
        for item in self._run("hls", "-1aF", folder).decode("mac_roman").splitlines():
            if item.endswith(":"):
                found = self.find(folder + item, name)
                if found:
                    return found
            elif item.rstrip("*") == name:
                return folder + name
        return None

    def replace_file(self, folder: str, name: str, source: Path) -> None:
        """Put a MacBinary file in place of the one with the same name."""
        self._run("hdel", folder + name)
        self.add_macbinary(folder, source)

    def empty(self, folder: str) -> None:
        """Delete the files in a folder, but not the folders in it."""
        for item in self._run("hls", "-1aF", folder).decode("mac_roman").splitlines():
            if not item.endswith(":"):
                self._run("hdel", folder + item.rstrip("*"))

    def listing(self, folder: str) -> str:
        return self._run("hls", "-la", folder).decode("mac_roman")


class Network:
    """One Ethernet segment: a Linux bridge with a port per station."""

    def __init__(self, prefix: str = "aft0"):
        # Interface names are limited to 15 characters.
        self.prefix = prefix
        self.bridge = f"{prefix}br"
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
        name = self.prefix + name
        peer = f"{name}p"
        subprocess.run(["ip", "link", "del", name], stderr=subprocess.DEVNULL)
        run(["ip", "link", "add", name, "type", "veth", "peer", "name", peer])
        run(["ip", "link", "set", peer, "master", self.bridge, "up"])
        run(["ip", "link", "set", name, "up"])
        self._veths.append(name)
        return name


class Server:
    """A real `aft` process whose output goes to a log file."""

    def __init__(self, name: str, argv: Sequence[str], log_path: Path, env: Optional[Dict[str, str]] = None,
                 takes_input: bool = False):
        self.name = name
        self.log_path = log_path
        self._log = log_path.open("wb")
        log(f"Starting {name}: {' '.join(argv)}")
        self.process = subprocess.Popen(
            list(argv), stdin=subprocess.PIPE if takes_input else None, stdout=self._log, stderr=subprocess.STDOUT,
            env={**os.environ, **(env or {})})

    def type(self, line: str) -> None:
        self.process.stdin.write(line.encode() + b"\n")
        self.process.stdin.flush()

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
    """One Basilisk II or SheepShaver guest: its own disk copy, X display and bridge port."""

    def __init__(self, machine_id: str, network: Network, work_dir: Path, cache_dir: Path, shots_dir: Path, display: int):
        self.modem: Optional[Path] = None  # A terminal device to plug into the modem port
        self.machine = load_machine(machine_id)
        self.id = machine_id
        self.network = network
        self.dir = work_dir / machine_id
        self.shots_dir = shots_dir
        self.display = f":{display}"
        self.emulator = "SheepShaver" if self.machine["emulator"] == "sheepshaver" else "BasiliskII"
        self.width = self.machine["screenWidth"]
        self.height = self.machine["screenHeight"]
        self.disk = self.dir / "disk.dsk"
        self._cache = cache_dir
        self._processes: List[subprocess.Popen] = []
        self._shot = 0
        # Set before `prepare` to keep what the Mac plays, as raw samples.
        self.sound: Optional[Path] = None
        self._env = {**os.environ, "DISPLAY": self.display, "SDL_VIDEODRIVER": "x11", "SDL_AUDIODRIVER": "dummy",
                     "XAUTHORITY": str(self.dir / "xauthority")}

    # Setup

    def prepare(self) -> None:
        """Copy the pristine disk and write the emulator's configuration."""
        if self.sound is not None:
            self._env.update(SDL_AUDIODRIVER="disk", SDL_DISKAUDIOFILE=str(self.sound))
        shutil.rmtree(self.dir, ignore_errors=True)
        self.dir.mkdir(parents=True)
        self.shots_dir.mkdir(parents=True, exist_ok=True)
        assets = self.machine["assets"]
        rom = self.fetch(assets["rom"])
        shutil.copyfile(self.fetch(assets["disk"]), self.disk)

        # The emulator names its own tap device, so this hook plugs it into the bridge.
        hook = self.dir / "plug-in"
        hook.write_text(
            "#!/bin/sh\n"
            f'[ "$2" = up ] || exit 0\necho "$1" > {self.dir}/tap\n'
            f'ip link set "$1" master {self.network.bridge} up\n'
        )
        hook.chmod(0o755)
        if self.emulator == "SheepShaver":
            # Its file is a New World Mac's 8 KB of NVRAM, with the classic parameter RAM at 0x1300.
            nvram = bytearray(0x2000)
            nvram[0x1300:0x1400] = appletalk_pram()
            nvram[0x138A] = 0x25  # Its own default: the modern memory manager
            self.dir.joinpath(".sheepshaver_nvram").write_bytes(nvram)
        else:
            self.dir.joinpath(".basilisk_ii_xpram").write_bytes(appletalk_pram())

        prefs = [
            f"rom {rom}",
            f"disk {self.disk}",
            f"screen win/{self.width}/{self.height}",
            f"ramsize {self.machine['ramBytes']}",
            "ether tun",
            f"etherconfig {hook}",
            "frameskip 1",
            "nocdrom true",
            f"nosound {'true' if self.sound is None else 'false'}",
            "nogui true",
            "keyboardtype 5",
            "swap_opt_cmd true",
            "idlewait true",
        ]
        if self.emulator == "SheepShaver":
            # As in the browser demo: without a path, it would mount this computer's whole disk.
            prefs += ["extfs /nonexistent", "ignoresegv true", "jit false"]
        else:
            prefs += [f"modelid {self.machine.get('modelid', 14)}", f"cpu {self.machine.get('cpu', 4)}", "fpu true"]
        self.dir.joinpath("prefs").write_text("\n".join(prefs) + "\n")

    def fetch(self, asset: str) -> Path:
        return fetch_asset(self.machine["assetBaseUrl"], asset, self._cache)

    def boot(self) -> None:
        log(f"{self.id}: booting")
        if self.modem:
            with self.dir.joinpath("prefs").open("a") as prefs:
                prefs.write(f"seriala {self.modem}\n")
        self._start_display()
        self._spawn([self.emulator, "--config", str(self.dir / "prefs")], "emulator")
        # With no window manager, SDL takes the keyboard focus itself once its window is up.
        move = ["xdotool", "getwindowfocus", "windowmove", "0", "0"]
        wait_until("the emulator window", lambda: self._x(move, check=False).returncode == 0, 30)

    def _start_display(self) -> None:
        # Only processes that can read this cookie may use the display.
        authority = self.dir / "xauthority"
        authority.touch(mode=0o600)
        authority.write_bytes(x_authority(secrets.token_bytes(16)))
        self._spawn(["Xvfb", self.display, "-screen", "0", f"{self.width}x{self.height}x24", "-noreset",
                     "-auth", str(authority)], "xvfb")
        wait_until("Xvfb", lambda: self._x(["xdotool", "getdisplaygeometry"], check=False).returncode == 0, 15)

    def _spawn(self, argv: Sequence[str], name: str) -> None:
        env = {**self._env, "HOME": str(self.dir)}
        with self.dir.joinpath(f"{name}.log").open("wb") as out:
            self._processes.append(subprocess.Popen(list(argv), stdout=out, stderr=subprocess.STDOUT, env=env))

    def stop(self) -> None:
        """Power the guest off without shutting it down."""
        for process in reversed(self._processes):
            if process.poll() is None:
                process.kill()
            elif process.returncode:
                log(f"{self.id}: {process.args[0]} had ended with {process.returncode}")
            process.wait()
        self._processes.clear()

    # Network cable

    def set_cable(self, connected: bool) -> None:
        tap = self.dir.joinpath("tap").read_text().strip()
        run(["ip", "link", "set", tap, *(["master", self.network.bridge] if connected else ["nomaster"])])
        log(f"{self.id}: network cable {'connected' if connected else 'unplugged'}")

    def log_activity(self, seconds: float = 40) -> None:
        """Say what the Mac still does, to tell one that waits for an answer from one that is frozen.

        A Mac with a server tells it every 30 seconds that it is still there (Inside AppleTalk, chapter 11, "Session
        Maintenance"), so a working one sends something in this time. The emulator's threads show where a frozen one
        stands.
        """
        folder = Path("/sys/class/net", self.dir.joinpath("tap").read_text().strip(), "statistics")

        def frames() -> Tuple[int, int]:  # What the Mac sends is what its tap receives
            return int(folder.joinpath("rx_packets").read_text()), int(folder.joinpath("tx_packets").read_text())

        def threads() -> Dict[Path, Tuple[str, int]]:
            """Each thread's state and the processor time it has used, in hundredths of a second."""
            found = {}
            for process in self._processes:
                for task in Path("/proc", str(process.pid), "task").glob("*"):
                    # The name before the last ")" may hold spaces (proc_pid_stat(5)).
                    fields = task.joinpath("stat").read_text().rpartition(")")[2].split()
                    found[task] = (fields[0], int(fields[11]) + int(fields[12]))
            return found

        before, threads_before = frames(), threads()
        time.sleep(seconds)
        after = frames()
        log(f"{self.id}: {after[0] - before[0]} frames from and {after[1] - before[1]} to this Mac in {seconds:.0f}s")
        for task, (state, used) in threads().items():
            name, waits_in = (task.joinpath(file).read_text().strip() for file in ("comm", "wchan"))
            busy = used - threads_before.get(task, (state, 0))[1]
            log(f"{self.id}: thread {name} {state}, {busy / seconds:.0f}% busy, waits in {waits_in}")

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

    def _glide(self, start: Tuple[int, int], end: Tuple[int, int], steps: int = 12) -> None:
        for step in range(1, steps + 1):
            x = start[0] + (end[0] - start[0]) * step // steps
            y = start[1] + (end[1] - start[1]) * step // steps
            self._x(["xdotool", "mousemove", str(x), str(y)])
            time.sleep(0.05)
        time.sleep(0.4)

    def drag(self, start: Tuple[int, int], end: Tuple[int, int], onto_icon: bool = True) -> None:
        self.move(*start)
        x, y = start

        def brightness() -> float:
            icon = self.region(x - 20, y - 14, x + 20, y + 32)
            return sum(icon) / len(icon)

        before = brightness()
        self._x(["xdotool", "mousedown", "1"])
        # A busy Finder that sees the press late takes the whole drag for a click, so wait for
        # the icon to highlight, which darkens it by about 40%. Any other change does not count:
        # Mac OS 8.1 redraws shared volumes by itself. One that is already selected does not change.
        deadline = time.monotonic() + 3
        dark = 0
        while dark < 2 and time.monotonic() < deadline:
            time.sleep(0.1)
            dark = dark + 1 if brightness() < before * 0.8 else 0
        time.sleep(0.4)
        target = self._around_pointer(end)
        self._glide(start, end)
        if onto_icon:
            self._wait_for_dragged_icon(end, target)
        self._x(["xdotool", "mouseup", "1"])
        time.sleep(0.2)

    def _around_pointer(self, spot: Tuple[int, int]) -> List[bytes]:
        """The pixels of the icon at `spot`, without the 16 rows that a pointer there covers."""
        x, y = spot
        pixels = self.region(x - 20, y - 16, x + 20, y - 1) + self.region(x - 20, y + 17, x + 20, y + 32)
        return [pixels[i:i + 3] for i in range(0, len(pixels), 3)]

    def _wait_for_dragged_icon(self, end: Tuple[int, int], before: List[bytes]) -> None:
        """Wait until the Finder draws the dragged icon, or its highlight, over the icon at `end`.

        After the Finder highlights the icon it can stop for seconds to ask a server for news,
        most of all over a serial line. If the button is up again before it looks, it sees a click.
        """
        started = time.monotonic()
        while time.monotonic() - started < 15:
            now = self._around_pointer(end)
            changed = sum(a != b for a, b in zip(before, now)) / len(before)
            waited = time.monotonic() - started
            if changed > 0.08:
                log(f"{self.id}: dragged icon reached its target after {waited:.1f}s ({changed:.0%} changed)")
                return
            time.sleep(0.1)
        log(f"{self.id}: no sign of the dragged icon at its target, letting go anyway")

    def choose_menu(self, title: Tuple[int, int], item: Tuple[int, int], shot: str) -> None:
        """Pull down a menu and pick an item, taking a screenshot with the item highlighted."""
        self.move(*title)
        before = self.pixels()
        self._x(["xdotool", "mousedown", "1"])
        # The first menu after startup can take seconds to drop; letting go early cancels it.
        wait_until(f"{self.id} to pull down a menu", lambda: self.pixels() != before, 20, 0.1)
        time.sleep(0.3)
        self._glide(title, item)
        self.screenshot(shot)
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

    def region(self, left: int, top: int, right: int, bottom: int) -> bytes:
        """The pixels of a rectangle, as raw RGB rows."""
        pixels, row_size = self.pixels(), self.width * 3
        rows = range(top - MENU_BAR_ROWS, bottom - MENU_BAR_ROWS)
        return b"".join(pixels[row * row_size + left * 3:row * row_size + right * 3] for row in rows)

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

    def shows(self, x: int, y: int, colour: Tuple[int, int, int]) -> bool:
        """Whether the 4x4 block at (x,y) is one colour. A single pixel could be desktop pattern."""
        pixels = self.pixels()
        for row in range(y - MENU_BAR_ROWS, y - MENU_BAR_ROWS + 4):
            start = (row * self.width + x) * 3
            if any(abs(value - colour[i % 3]) > 40 for i, value in enumerate(pixels[start:start + 12])):
                return False
        return True

    def wait_ink(self, left: int, top: int, right: int, bottom: int, timeout: float = 30) -> None:
        """Wait until dark pixels appear in a region, such as a list's first row."""
        def dark() -> bool:
            pixels = self.pixels()
            for row in range(top - MENU_BAR_ROWS, bottom - MENU_BAR_ROWS):
                start = row * self.width * 3
                if min(pixels[start + left * 3:start + right * 3]) < 0x40:
                    return True
            return False

        wait_until(f"{self.id} to draw at ({left},{top})-({right},{bottom})", dark, timeout)

    def act(self, action: Callable[[], None], timeout: float = 30) -> None:
        """Do something that changes the screen, then wait for the change to finish."""
        before = self.pixels()
        action()
        wait_until(f"{self.id} to react", lambda: self.pixels() != before, timeout, 0.2)
        self.wait_stable(1.2, timeout + 30)

    def wait_power_off(self, timeout: float = 60) -> None:
        emulator = self._processes[-1]
        wait_until(f"{self.id} to power off", lambda: emulator.poll() is not None, timeout)

    def screenshot(self, name: str) -> Path:
        self._shot += 1
        path = self.shots_dir / f"{self.id}-{self._shot:02d}-{name}.png"
        self._x(["import", "-window", "root", "-strip", "-colors", "64", f"png8:{path}"])
        log(f"{self.id}: screenshot {path.name}")
        return path


def print_screenshots(paths: Sequence[Path]) -> None:
    """Write screenshots to the job log as base64, for readers who can't fetch artifacts."""
    for path in paths:
        print(f"@@SHOT {path.parent.name}/{path.name} {base64.b64encode(path.read_bytes()).decode()}", flush=True)
