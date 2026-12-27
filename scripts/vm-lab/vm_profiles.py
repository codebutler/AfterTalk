"""VM profiles, ~/macemu auto-discovery, manifest management, and QEMU argv builders."""

from __future__ import annotations

import json
import os
import shutil
import sys
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Dict, List, Optional, Tuple


@dataclass(frozen=True)
class VMProfile:
    """Static profile describing a Classic Mac, Mac OS X PPC, or Apple IIgs guest VM."""

    id: str
    label: str
    phase: int
    arch: str
    qemu_binary: str
    machine: str
    memory_mb: int
    nic: str
    mac: str
    vnc_display: int
    computer_name: str
    needs_rom: bool
    needs_pram: bool
    display_geometry: str
    macemu_subdir: str
    disk_candidates: Tuple[str, ...]
    pram_candidates: Tuple[str, ...] = ()
    rom_candidates: Tuple[str, ...] = ()
    declrom_filename: Optional[str] = None
    snapshot_name: str = "ready"
    zone_segment: str = "zone-a"
    supports_serial_arap: bool = True
    default_user: str = "testuser"
    # Classic Mac OS Sharing Setup / Users & Groups enforces an 8-character password limit.
    default_password: str = "afttest1"
    default_volume: str = "Macintosh HD"
    emulator: str = "qemu"
    emulator_candidates: Tuple[str, ...] = ()
    transport: str = "ethernet"
    setup_summary: str = ""

    @property
    def vnc_port(self) -> int:
        return 5900 + self.vnc_display

    @property
    def is_qemu(self) -> bool:
        return self.emulator == "qemu"


LTOUDP_MULTICAST_GROUP = "239.192.76.84"
LTOUDP_PORT = 1954


PROFILES: Dict[str, VMProfile] = {
    "sys608": VMProfile(
        id="sys608",
        label="System 6.0.8",
        phase=3,
        arch="m68k",
        qemu_binary="snow",
        machine="mac-se30",
        memory_mb=8,
        nic="ltoudp",
        mac="08:00:07:12:34:68",
        vnc_display=16,
        computer_name="AfterTalk-608",
        needs_rom=True,
        needs_pram=False,
        display_geometry="512x342x1",
        macemu_subdir="sys608",
        disk_candidates=("System6.0.8.hda", "System6.0.8.dsk", "System6.0.8.img", "disk.hda", "disk.dsk", "disk.img"),
        rom_candidates=("MacSE30.ROM", "MacSE.ROM", "MacPlus.ROM", "vMac.ROM", "mac.rom"),
        zone_segment="zone-a",
        supports_serial_arap=False,
        emulator="snow",
        emulator_candidates=("snow", "snowemu", "minivmac"),
        transport="ltoudp",
        setup_summary=(
            "Place user-supplied Mac Plus/SE/SE30 ROM + System 6.0.8 disk (.hda/.dsk) in "
            "~/AfterTalkTestVMs/sys608/ and install Snow (github.com/twvd/snow) or Mini vMac with LToUDP."
        ),
    ),
    "sys755": VMProfile(
        id="sys755",
        label="System 7.5.5",
        phase=1,
        arch="m68k",
        qemu_binary="qemu-system-m68k",
        machine="q800",
        memory_mb=64,
        nic="dp83932",
        mac="08:00:07:12:34:75",
        vnc_display=10,
        computer_name="AfterTalk-755",
        needs_rom=True,
        needs_pram=True,
        display_geometry="800x600x24",
        macemu_subdir="macos755",
        disk_candidates=("MacOS7.5.5.img", "disk.qcow2", "disk.img"),
        pram_candidates=("pram-color.img", "pram-32bit.img", "pram.img"),
        rom_candidates=("quadra.rom", "q800.rom"),
        declrom_filename="declrom",
        zone_segment="zone-a",
        supports_serial_arap=True,
    ),
    "sys761": VMProfile(
        id="sys761",
        label="System 7.6.1",
        phase=1,
        arch="m68k",
        qemu_binary="qemu-system-m68k",
        machine="q800",
        memory_mb=64,
        nic="dp83932",
        mac="08:00:07:12:34:76",
        vnc_display=11,
        computer_name="AfterTalk-761",
        needs_rom=True,
        needs_pram=True,
        display_geometry="800x600x24",
        macemu_subdir="macos761",
        disk_candidates=("MacOS7.6.1.hda", "disk.qcow2", "disk.img"),
        pram_candidates=("pram-color.img", "pram-24bit.img", "pram.img"),
        rom_candidates=("quadra.rom", "q800.rom"),
        declrom_filename="declrom",
        zone_segment="zone-a",
        supports_serial_arap=True,
    ),
    "macos81": VMProfile(
        id="macos81",
        label="Mac OS 8.1",
        phase=1,
        arch="m68k",
        qemu_binary="qemu-system-m68k",
        machine="q800",
        memory_mb=64,
        nic="dp83932",
        mac="08:00:07:12:34:81",
        vnc_display=12,
        computer_name="AfterTalk-81",
        needs_rom=True,
        needs_pram=True,
        # QEMU q800 macfb maps 640x480/800x600 to Multiscan VGA (sRsrc 0xcb/0xeb),
        # which Mac OS 8.1 Display Manager resets at startup to 640x480 1-bit B&W.
        # 1152x870x8 selects Apple 21" Color Display (sRsrc 0xcf), matching
        # pram-color.img (0x48..0x4d = 83 cf cf 00 09 00) and booting in full color.
        display_geometry="1152x870x8",
        macemu_subdir="macos81",
        disk_candidates=("MacOS8.1.img", "disk.qcow2", "disk.img"),
        pram_candidates=("pram-color.img", "pram-24bit.img", "pram.img"),
        rom_candidates=("quadra.rom", "q800.rom"),
        declrom_filename="declrom",
        zone_segment="zone-b",
        supports_serial_arap=True,
    ),
    "macos922": VMProfile(
        id="macos922",
        label="Mac OS 9.2.2",
        phase=2,
        arch="ppc",
        qemu_binary="qemu-system-ppc",
        machine="mac99,via=pmu",
        memory_mb=512,
        nic="sungem",
        mac="08:00:07:12:34:92",
        vnc_display=14,
        computer_name="AfterTalk-922",
        needs_rom=False,
        needs_pram=False,
        display_geometry="1024x768x32",
        macemu_subdir="macos922",
        disk_candidates=("MacOS9.2.2.img", "disk.qcow2", "disk.img"),
        zone_segment="zone-b",
        supports_serial_arap=True,
        default_password="afttest1",
    ),
    "macosx104": VMProfile(
        id="macosx104",
        label="Mac OS X 10.4 Tiger",
        phase=3,
        arch="ppc",
        qemu_binary="qemu-system-ppc",
        machine="mac99,via=pmu",
        memory_mb=512,
        nic="sungem",
        mac="08:00:07:12:34:a4",
        vnc_display=15,
        computer_name="AfterTalk-104",
        needs_rom=False,
        needs_pram=False,
        display_geometry="1024x768x32",
        macemu_subdir="macosx104",
        disk_candidates=("MacOSX10.4.qcow2", "MacOSX10.4.img", "tiger.qcow2", "disk.qcow2", "disk.img"),
        zone_segment="zone-b",
        supports_serial_arap=False,
        default_password="afttest1",
        emulator="qemu",
        emulator_candidates=("qemu-system-ppc",),
        transport="ethernet",
        setup_summary=(
            "Install Mac OS X 10.4 Tiger PPC from your Tiger retail ISO into "
            "~/AfterTalkTestVMs/macosx104/disk.qcow2 via qemu-system-ppc -M mac99,via=pmu."
        ),
    ),
    "a2gs": VMProfile(
        id="a2gs",
        label="Apple IIgs (GS/OS 6.0.1)",
        phase=3,
        arch="65816",
        qemu_binary="gsport",
        machine="rom03-ltoudp",
        memory_mb=8,
        nic="ltoudp",
        mac="08:00:07:12:34:a2",
        vnc_display=17,
        computer_name="AfterTalk-IIgs",
        needs_rom=True,
        needs_pram=False,
        display_geometry="640x200x4",
        macemu_subdir="a2gs",
        disk_candidates=("GSOS6.0.1.2mg", "GSOS6.0.1.hdv", "GSOS6.0.1.po", "disk.2mg", "disk.hdv", "disk.img"),
        rom_candidates=("ROM3", "ROM03", "ROM.03", "apple2gs.rom", "ROM1", "ROM01"),
        zone_segment="zone-a",
        supports_serial_arap=False,
        default_volume="GSOS",
        emulator="gsport",
        emulator_candidates=("gsport", "kegs"),
        transport="ltoudp",
        setup_summary=(
            "Place user-supplied Apple IIgs ROM03/ROM01 + GS/OS 6.0.1 disk (.2mg/.hdv) in "
            "~/AfterTalkTestVMs/a2gs/ and install GSport or KEGS with Slot 7 LocalTalk over UDP."
        ),
    ),
}

VM_ALIASES: Dict[str, str] = {
    "608": "sys608",
    "6.0.8": "sys608",
    "system6": "sys608",
    "system608": "sys608",
    "macos608": "sys608",
    "macos755": "sys755",
    "755": "sys755",
    "macos761": "sys761",
    "761": "sys761",
    "81": "macos81",
    "922": "macos922",
    "tiger": "macosx104",
    "104": "macosx104",
    "10.4": "macosx104",
    "osx104": "macosx104",
    "iigs": "a2gs",
    "gsos": "a2gs",
    "gsos601": "a2gs",
    "apple2gs": "a2gs",
}

PHASE1_VMS: Tuple[str, ...] = ("sys755", "sys761", "macos81")
PHASE2_VMS: Tuple[str, ...] = ("macos922",)
PHASE3_VMS: Tuple[str, ...] = ("sys608", "macosx104", "a2gs")
QEMU_VMS: Tuple[str, ...] = ("sys755", "sys761", "macos81", "macos922", "macosx104")
LTOUDP_VMS: Tuple[str, ...] = ("sys608", "a2gs")
ALL_VMS: Tuple[str, ...] = tuple(PROFILES.keys())

HOMEBREW_QEMU_SHARE = Path("/opt/homebrew/share/qemu")
DEFAULT_SOCKET_VMNET_CLIENT = Path("/opt/homebrew/opt/socket_vmnet/bin/socket_vmnet_client")
DEFAULT_SOCKET_VMNET_PATH = Path("/opt/homebrew/var/run/socket_vmnet")


def default_socket_vmnet_client() -> Path:
    """Return the socket_vmnet_client wrapper binary path (env or Homebrew auto-detect)."""
    override = os.environ.get("AFTERTALK_SOCKET_VMNET_CLIENT")
    if override:
        return Path(override).expanduser()
    for candidate in (
        DEFAULT_SOCKET_VMNET_CLIENT,
        Path("/usr/local/opt/socket_vmnet/bin/socket_vmnet_client"),
    ):
        if candidate.is_file():
            return candidate
    found = shutil.which("socket_vmnet_client")
    if found:
        return Path(found)
    return DEFAULT_SOCKET_VMNET_CLIENT


def default_socket_vmnet_path() -> Path:
    """Return the socket_vmnet Unix socket path (env or Homebrew auto-detect)."""
    override = os.environ.get("AFTERTALK_SOCKET_VMNET_PATH")
    if override:
        return Path(override).expanduser()
    for candidate in (
        DEFAULT_SOCKET_VMNET_PATH,
        Path("/usr/local/var/run/socket_vmnet"),
    ):
        if candidate.exists():
            return candidate
    return DEFAULT_SOCKET_VMNET_PATH


def wrap_socket_vmnet_argv(
    qemu_argv: List[str],
    *,
    socket_vmnet_client: Optional[Path] = None,
    socket_vmnet_path: Optional[Path] = None,
) -> List[str]:
    """Wrap a QEMU argv with `socket_vmnet_client <socket> <qemu...>` (passes fd=3)."""
    client = socket_vmnet_client or default_socket_vmnet_client()
    sock = socket_vmnet_path or default_socket_vmnet_path()
    return [str(client), str(sock), *qemu_argv]


def default_vm_dir() -> Path:
    """Return the local directory storing VM lab manifest & optional golden images."""
    raw = os.environ.get("AFTERTALK_VM_DIR", "~/AfterTalkTestVMs")
    return Path(raw).expanduser()


def default_macemu_dir() -> Path:
    """Return the local ~/macemu directory used for auto-discovering m68k/PPC VMs."""
    raw = os.environ.get("AFTERTALK_MACEMU_DIR", "~/macemu")
    return Path(raw).expanduser()


def default_runtime_dir(vm_dir: Optional[Path] = None) -> Path:
    """Return the directory for throwaway CoW overlays, copied PRAM, QMP sockets, and PIDs."""
    override = os.environ.get("AFTERTALK_VM_RUNTIME_DIR")
    if override:
        return Path(override).expanduser()
    base = vm_dir if vm_dir is not None else default_vm_dir()
    return base / ".runtime"


def get_profile(vm_id: str) -> VMProfile:
    canonical = VM_ALIASES.get(vm_id.lower(), vm_id.lower())
    if canonical not in PROFILES:
        valid = ", ".join(ALL_VMS)
        raise ValueError(f"Unknown VM profile '{vm_id}'. Valid profiles: {valid}")
    return PROFILES[canonical]


def parse_vm_list(raw: Optional[str], default: Tuple[str, ...] = PHASE1_VMS) -> List[str]:
    """Parse a comma-separated VM list or preset ('phase1', 'phase2', 'phase3', 'qemu', 'ltoudp', 'all')."""
    if not raw:
        return list(default)
    tokens = [tok.strip().lower() for tok in raw.split(",") if tok.strip()]
    result: List[str] = []
    for tok in tokens:
        if tok == "all":
            expanded = list(ALL_VMS)
        elif tok == "phase1":
            expanded = list(PHASE1_VMS)
        elif tok == "phase2":
            expanded = list(PHASE2_VMS)
        elif tok == "phase3":
            expanded = list(PHASE3_VMS)
        elif tok == "qemu":
            expanded = list(QEMU_VMS)
        elif tok == "ltoudp":
            expanded = list(LTOUDP_VMS)
        else:
            expanded = [get_profile(tok).id]
        for vm_id in expanded:
            if vm_id not in result:
                result.append(vm_id)
    return result


def _first_existing(search_dirs: List[Path], names: Tuple[str, ...]) -> Optional[Path]:
    for directory in search_dirs:
        if not directory.is_dir():
            continue
        for name in names:
            cand = directory / name
            if cand.is_file():
                return cand
    return None


def _is_populated_pram(path: Path) -> bool:
    """Return True if a PRAM file exists, is non-empty, and has at least one non-zero byte."""
    try:
        data = path.read_bytes()
    except OSError:
        return False
    return bool(data) and any(byte != 0 for byte in data)


def _first_populated_pram(search_dirs: List[Path], names: Tuple[str, ...]) -> Optional[Path]:
    """Return the first existing PRAM candidate with non-zero bytes, skipping all-zero files.

    Falls back to the first existing PRAM file only if every existing candidate is all zeroes.
    """
    first_existing: Optional[Path] = None
    for directory in search_dirs:
        if not directory.is_dir():
            continue
        for name in names:
            cand = directory / name
            if not cand.is_file():
                continue
            if first_existing is None:
                first_existing = cand
            if _is_populated_pram(cand):
                return cand
    return first_existing


def discover_vm_assets(
    profile: VMProfile,
    vm_dir: Path,
    macemu_dir: Optional[Path] = None,
) -> Dict[str, Optional[str]]:
    """Auto-discover golden disk, ROM, PRAM, ClassicVirtIO declrom, and shared dir.

    Checks $AFTERTALK_VM_DIR/<vm_id> first, then falls back to ~/macemu/<macemu_subdir>
    (never mutating any discovered files).
    """
    mdir = macemu_dir if macemu_dir is not None else default_macemu_dir()
    vm_subdir = vm_dir / profile.id
    macemu_subdir = mdir / profile.macemu_subdir
    search_dirs = [vm_subdir, macemu_subdir]

    disk = _first_existing(search_dirs, profile.disk_candidates)
    default_disk = vm_subdir / (profile.disk_candidates[0] if not profile.is_qemu else "disk.qcow2")
    source = "missing"
    if disk is not None:
        source = "vm_dir" if disk.parent == vm_subdir else "macemu"

    rom: Optional[Path] = None
    if profile.needs_rom:
        rom = _first_existing(search_dirs, profile.rom_candidates) or (vm_subdir / profile.rom_candidates[0])

    pram: Optional[Path] = None
    if profile.needs_pram:
        pram = _first_populated_pram(search_dirs, profile.pram_candidates) or (vm_subdir / profile.pram_candidates[0])

    declrom: Optional[Path] = None
    if profile.declrom_filename:
        declrom = _first_existing(search_dirs, (profile.declrom_filename,))

    shared_dir: Optional[Path] = None
    for d in search_dirs:
        cand = d / "shared"
        if cand.is_dir():
            shared_dir = cand
            break

    return {
        "source": source,
        "disk": str(disk or default_disk),
        "rom": str(rom) if rom is not None else None,
        "pram": str(pram) if pram is not None else None,
        "declrom": str(declrom) if declrom is not None else None,
        "sharedDir": str(shared_dir) if shared_dir is not None else None,
    }


def build_manifest(vm_dir: Path, macemu_dir: Optional[Path] = None) -> Dict[str, object]:
    """Construct the manifest dictionary for all configured VM profiles with auto-discovery."""
    mdir = macemu_dir if macemu_dir is not None else default_macemu_dir()
    vms_section: Dict[str, object] = {}
    for vm_id, profile in PROFILES.items():
        discovered = discover_vm_assets(profile, vm_dir, macemu_dir=mdir)
        entry: Dict[str, object] = {
            "id": profile.id,
            "label": profile.label,
            "phase": profile.phase,
            "arch": profile.arch,
            "emulator": profile.emulator,
            "transport": profile.transport,
            "qemuBinary": profile.qemu_binary,
            "machine": profile.machine,
            "memoryMB": profile.memory_mb,
            "nic": profile.nic,
            "mac": profile.mac,
            "vncDisplay": profile.vnc_display,
            "vncPort": profile.vnc_port,
            "computerName": profile.computer_name,
            "snapshotName": profile.snapshot_name,
            "zoneSegment": profile.zone_segment,
            "source": discovered["source"],
            "disk": discovered["disk"],
            "credentials": {
                "user": profile.default_user,
                "password": profile.default_password,
                "volume": profile.default_volume,
            },
        }
        if profile.setup_summary:
            entry["setupSummary"] = profile.setup_summary
        if profile.needs_rom:
            entry["rom"] = discovered["rom"]
        if profile.needs_pram:
            entry["pram"] = discovered["pram"]
        if discovered["declrom"]:
            entry["declrom"] = discovered["declrom"]
        if discovered["sharedDir"]:
            entry["sharedDir"] = discovered["sharedDir"]
        vms_section[vm_id] = entry

    return {
        "schemaVersion": 1,
        "vmDir": str(vm_dir),
        "macemuDir": str(mdir),
        "netbootDir": str(vm_dir / "netboot"),
        "vms": vms_section,
    }


def init_vm_dir(
    vm_dir: Path,
    macemu_dir: Optional[Path] = None,
) -> Tuple[Path, Dict[str, Dict[str, object]]]:
    """Create VM directory layout and manifest.json without mutating existing golden images."""
    vm_dir.mkdir(parents=True, exist_ok=True)
    for vm_id in ALL_VMS:
        (vm_dir / vm_id).mkdir(parents=True, exist_ok=True)
    (vm_dir / "netboot").mkdir(parents=True, exist_ok=True)

    manifest_path = vm_dir / "manifest.json"
    manifest = build_manifest(vm_dir, macemu_dir=macemu_dir)
    if manifest_path.exists():
        try:
            existing = json.loads(manifest_path.read_text(encoding="utf-8"))
            existing_vms = existing.get("vms", {}) if isinstance(existing, dict) else {}
            merged_vms = dict(manifest["vms"])
            for vm_id, custom in existing_vms.items():
                if vm_id in merged_vms and isinstance(custom, dict):
                    merged = dict(merged_vms[vm_id])
                    # Only keep custom paths that still exist on disk; never overwrite freshly discovered 'source'
                    for key, val in custom.items():
                        if key == "source":
                            continue
                        if key == "pram":
                            custom_path = Path(str(val)) if val else None
                            discovered_path = Path(str(merged["pram"])) if merged.get("pram") else None
                            if custom_path and custom_path.is_file():
                                prof = PROFILES[vm_id]
                                should_upgrade = False
                                if discovered_path and _is_populated_pram(discovered_path):
                                    if not _is_populated_pram(custom_path):
                                        should_upgrade = True
                                    elif (
                                        custom_path.parent == discovered_path.parent
                                        and custom_path.name in prof.pram_candidates
                                        and discovered_path.name in prof.pram_candidates
                                        and prof.pram_candidates.index(discovered_path.name)
                                        < prof.pram_candidates.index(custom_path.name)
                                    ):
                                        should_upgrade = True
                                if not should_upgrade:
                                    merged[key] = val
                        elif key in ("disk", "rom", "declrom", "sharedDir"):
                            if val and Path(str(val)).exists():
                                merged[key] = val
                        else:
                            merged[key] = val
                    merged_vms[vm_id] = merged
            manifest["vms"] = merged_vms
        except (OSError, json.JSONDecodeError):
            pass

    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

    readiness: Dict[str, Dict[str, object]] = {}
    for vm_id, profile in PROFILES.items():
        vm_entry = manifest["vms"][vm_id]
        disk_ok = bool(vm_entry.get("disk")) and Path(vm_entry["disk"]).is_file()
        rom_ok = True if not profile.needs_rom else (bool(vm_entry.get("rom")) and Path(vm_entry["rom"]).is_file())
        pram_ok = True if not profile.needs_pram else (bool(vm_entry.get("pram")) and Path(vm_entry["pram"]).is_file())
        declrom_ok = bool(vm_entry.get("declrom")) and Path(vm_entry["declrom"]).is_file()
        readiness[vm_id] = {
            "disk": disk_ok,
            "rom": rom_ok,
            "pram": pram_ok,
            "declrom": declrom_ok,
            "source": vm_entry.get("source", "missing"),
            "ready": disk_ok and rom_ok,
        }
    return manifest_path, readiness


def load_manifest(vm_dir: Path, macemu_dir: Optional[Path] = None) -> Dict[str, object]:
    """Load manifest.json from vm_dir, falling back to auto-discovered manifest in memory."""
    manifest_path = vm_dir / "manifest.json"
    if manifest_path.is_file():
        return json.loads(manifest_path.read_text(encoding="utf-8"))
    return build_manifest(vm_dir, macemu_dir=macemu_dir)


def detect_backing_format(base_disk: Path) -> str:
    """Infer QEMU backing disk format from file extension."""
    suffix = base_disk.suffix.lower()
    if suffix in (".qcow2", ".qcow"):
        return "qcow2"
    return "raw"


def qcow2_has_snapshot(disk_path: Path, snapshot_name: str) -> bool:
    """Return True if a qcow2 image's own snapshot table contains `snapshot_name`.

    Note: QEMU `-loadvm` only searches the active top-level image's snapshot table,
    never its backing file, so throwaway `-b` CoW overlays do not inherit snapshots.
    """
    if not snapshot_name or not disk_path.is_file():
        return False
    if detect_backing_format(disk_path) != "qcow2":
        return False
    import subprocess

    proc = subprocess.run(
        ["qemu-img", "info", "--output=json", str(disk_path)],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        return False
    try:
        info = json.loads(proc.stdout)
    except json.JSONDecodeError:
        return False
    for snap in info.get("snapshots", []) or []:
        if isinstance(snap, dict) and snap.get("name") == snapshot_name:
            return True
    return False


def build_overlay_argv(base_disk: Path, overlay_disk: Path, backing_format: Optional[str] = None) -> List[str]:
    """Build qemu-img command to create a throwaway CoW overlay backed by an immutable base disk."""
    fmt = backing_format or detect_backing_format(base_disk)
    return [
        "qemu-img",
        "create",
        "-f",
        "qcow2",
        "-b",
        str(base_disk),
        "-F",
        fmt,
        str(overlay_disk),
    ]


def needs_sudo_for_network(
    *,
    topology: str = "shared",
    user_net: bool = False,
    rootless_l2: bool = False,
    socket_vmnet: bool = False,
    host_platform: Optional[str] = None,
) -> bool:
    """Return True when vmnet-shared on macOS requires root privileges."""
    if user_net or rootless_l2 or socket_vmnet or topology in ("rootless-l2", "socket-vmnet"):
        return False
    plat = (host_platform or sys.platform).lower()
    return plat.startswith("darwin") and topology == "shared"


def _attach_nic_for_netdev(profile: VMProfile, netdev: str) -> List[str]:
    """Attach the profile's NIC to `netdev` (id=net0) using q800 onboard vs PCI syntax."""
    # Onboard q800 SONIC (`dp83932`) attaches via `-net nic,...,netdev=net0`, whereas
    # PCI NICs (`sungem` on `mac99`) attach via `-device <nic>,netdev=net0,mac=...`.
    if profile.nic == "dp83932":
        return [
            "-netdev",
            netdev,
            "-net",
            f"nic,model={profile.nic},macaddr={profile.mac},netdev=net0",
        ]
    return [
        "-netdev",
        netdev,
        "-device",
        f"{profile.nic},netdev=net0,mac={profile.mac}",
    ]


def build_netdev_args(
    profile: VMProfile,
    topology: str,
    *,
    user_net: bool = False,
    user_net_guestfwds: Optional[List[str]] = None,
    rootless_l2: bool = False,
    socket_vmnet: bool = False,
    socket_vmnet_fd: int = 3,
    l2_local_port: Optional[int] = None,
    l2_hub_port: Optional[int] = None,
    l2_host: str = "127.0.0.1",
    host_platform: Optional[str] = None,
) -> List[str]:
    """Build QEMU networking arguments for vmnet-shared, socket_vmnet, multi-zone, and rootless L2."""
    if topology not in ("shared", "multi-zone", "rootless-l2", "socket-vmnet"):
        raise ValueError(
            f"Unsupported topology '{topology}'. Expected 'shared', 'multi-zone', 'rootless-l2', or 'socket-vmnet'."
        )

    if user_net:
        if user_net_guestfwds:
            fwd_parts = ",".join(f"guestfwd={spec}" for spec in user_net_guestfwds)
            return _attach_nic_for_netdev(profile, f"user,id=net0,{fwd_parts}")
        return ["-nic", f"user,model={profile.nic},mac={profile.mac}"]

    if socket_vmnet or topology == "socket-vmnet":
        # `socket_vmnet_client <socket> qemu-system-...` passes a connected Unix stream
        # socketpair on fd=3 speaking QEMU's 4-byte length-prefixed L2 Ethernet protocol
        # directly to the host `socket_vmnet` daemon (zero sudo, native vmnet bridge/DHCP).
        return _attach_nic_for_netdev(profile, f"socket,id=net0,fd={socket_vmnet_fd}")

    if rootless_l2 or topology == "rootless-l2":
        if l2_local_port is None or l2_hub_port is None:
            raise ValueError("Rootless L2 networking requires both l2_local_port and l2_hub_port.")
        # QEMU 9/10/11+ built-in `-netdev dgram` sends raw 14-byte-header Ethernet L2 frames
        # over unprivileged localhost UDP (zero framing overhead, zero sudo, zero /dev/bpf).
        netdev = (
            f"dgram,id=net0,"
            f"local.type=inet,local.host={l2_host},local.port={l2_local_port},"
            f"remote.type=inet,remote.host={l2_host},remote.port={l2_hub_port}"
        )
        return _attach_nic_for_netdev(profile, netdev)

    plat = (host_platform or sys.platform).lower()
    is_darwin = plat.startswith("darwin")

    if topology == "shared":
        if is_darwin:
            # Matches ~/macemu/macos*/boot.sh directly
            return ["-nic", f"vmnet-shared,model={profile.nic},mac={profile.mac}"]
        return [
            "-netdev",
            f"tap,id=net0,ifname=tap-{profile.id},script=no,downscript=no",
            "-device",
            f"{profile.nic},netdev=net0,mac={profile.mac}",
        ]

    # Multi-zone places zone-a VMs and zone-b VMs on isolated L2 broadcast domains
    # so `aft router` can bridge them across separate AppleTalk zones.
    if is_darwin:
        mcast = "230.0.0.1:1234" if profile.zone_segment == "zone-a" else "230.0.0.2:1235"
        netdev = f"socket,id=net0,mcast={mcast}"
    else:
        prefix = "tapa" if profile.zone_segment == "zone-a" else "tapb"
        netdev = f"tap,id=net0,ifname={prefix}-{profile.id},script=no,downscript=no"

    return [
        "-netdev",
        netdev,
        "-device",
        f"{profile.nic},netdev=net0,mac={profile.mac}",
    ]


def build_qemu_argv(
    profile: VMProfile,
    *,
    overlay_disk: Optional[Path],
    qmp_socket: Path,
    pid_file: Path,
    base_disk: Optional[Path] = None,
    topology: str = "shared",
    user_net: bool = False,
    user_net_guestfwds: Optional[List[str]] = None,
    rootless_l2: bool = False,
    socket_vmnet: bool = False,
    socket_vmnet_fd: int = 3,
    l2_local_port: Optional[int] = None,
    l2_hub_port: Optional[int] = None,
    l2_host: str = "127.0.0.1",
    rom_path: Optional[Path] = None,
    pram_copy: Optional[Path] = None,
    declrom_path: Optional[Path] = None,
    shared_dir: Optional[Path] = None,
    cold_boot: bool = False,
    has_overlay_snapshot: Optional[bool] = None,
    headed: bool = False,
    enable_serial_pty: bool = True,
    host_platform: Optional[str] = None,
    extra_iso: Optional[Path] = None,
    qemu_share_dir: Optional[Path] = None,
    netboot: bool = False,
    netboot_iso: Optional[Path] = None,
    netboot_boot_cmd: Optional[str] = None,
    prom_envs: Optional[List[str]] = None,
) -> List[str]:
    """Construct the exact QEMU argv for launching a Classic Mac VM safely from a CoW overlay (or diskless NetBoot)."""
    plat = (host_platform or sys.platform).lower()
    is_darwin = plat.startswith("darwin")

    if netboot and profile.arch != "ppc":
        raise ValueError(
            f"Classic Mac NetBoot 2.0 (--netboot) requires a New World PowerPC mac99 profile, not '{profile.id}' ({profile.arch})."
        )
    if not netboot and overlay_disk is None:
        raise ValueError(f"VM profile '{profile.id}' requires an overlay_disk unless netboot=True.")

    argv: List[str] = [profile.qemu_binary]

    share = qemu_share_dir if qemu_share_dir is not None else (HOMEBREW_QEMU_SHARE if is_darwin and HOMEBREW_QEMU_SHARE.is_dir() else None)
    if share is not None:
        argv.extend(["-L", str(share)])

    if profile.arch == "m68k":
        machine_arg = f"{profile.machine},audiodev=audio0"
    else:
        machine_arg = profile.machine
    argv.extend([
        "-name",
        f"{profile.label} (QEMU {profile.machine.split(',')[0]})",
        "-M",
        machine_arg,
        "-accel",
        "tcg,tb-size=256",
    ])

    # Mute all headless VMs explicitly so QEMU never falls back to CoreAudio/host speakers.
    if headed and is_darwin:
        if profile.arch == "m68k":
            argv.extend(["-audiodev", "coreaudio,id=audio0"])
    else:
        if profile.arch == "m68k":
            argv.extend(["-audiodev", "none,id=audio0"])
        else:
            argv.extend(["-audio", "none"])

    argv.extend([
        "-m",
        str(profile.memory_mb),
        "-g",
        profile.display_geometry,
    ])

    if profile.needs_rom:
        if rom_path is None:
            raise ValueError(f"VM profile '{profile.id}' requires a ROM file (-bios)")
        argv.extend(["-bios", str(rom_path)])

    if profile.needs_pram:
        if pram_copy is None:
            raise ValueError(f"VM profile '{profile.id}' requires a copied PRAM image")
        argv.extend(["-drive", f"file={pram_copy},format=raw,if=mtd"])

    if profile.arch == "m68k":
        argv.extend([
            "-device",
            "scsi-hd,scsi-id=0,drive=hd0",
            "-drive",
            f"file={overlay_disk},media=disk,format=qcow2,if=none,id=hd0,cache=writeback",
        ])
        if extra_iso is not None:
            argv.extend([
                "-device",
                "scsi-cd,scsi-id=3,drive=cd0",
                "-drive",
                f"file={extra_iso},media=cdrom,format=raw,readonly=on,if=none,id=cd0",
            ])
        # ClassicVirtIO NuBus devices (matches ~/macemu/macos*/boot.sh):
        # enables absolute QMP mouse coordinates (virtio-tablet) and host<->guest 9p Shared folder.
        if declrom_path is not None:
            argv.extend([
                "-device",
                f"nubus-virtio-mmio,romfile={declrom_path}",
                "-device",
                "virtio-tablet-device",
            ])
            if shared_dir is not None:
                argv.extend([
                    "-device",
                    "virtio-9p-device,fsdev=qemu-m68k-share,mount_tag=Shared",
                    "-fsdev",
                    f"local,id=qemu-m68k-share,security_model=none,path={shared_dir}",
                ])
    else:
        # Put HD on ATA Bus 0 (index=0) and optional CD-ROM on ATAPI Bus 1 (index=2)
        # so Classic Mac OS 9 ATA bus resets never collide with ATAPI reads.
        # Do NOT attach usb-tablet for Classic Mac PPC: mac99,via=pmu already provides
        # USB keyboard + USB mouse, and Classic Mac OS 9 lacks a USB tablet driver.
        if netboot:
            # Diskless Classic Mac NetBoot 2.0 mode: NO local hard disk attached.
            # Supports either direct Open Firmware `boot enet:0` (`-boot n`) or a tiny
            # read-only CHRP bootstrapper ISO (`--netboot-iso`) that executes TFTP-fetched
            # `Mac OS ROM` with real `/chosen/dhcp-response` & `/chosen/bsdp-response`.
            boot_iso = netboot_iso or extra_iso
            if boot_iso is not None:
                argv.extend([
                    "-boot",
                    "d",
                    "-drive",
                    f"file={boot_iso},format=raw,media=cdrom,readonly=on,index=2",
                ])
            else:
                argv.extend([
                    "-boot",
                    "n",
                    "-prom-env",
                    "auto-boot?=true",
                    "-prom-env",
                    f"boot-command={netboot_boot_cmd or 'boot enet:0'}",
                ])
            if boot_iso is not None and netboot_boot_cmd:
                argv.extend(["-prom-env", f"boot-command={netboot_boot_cmd}"])
        else:
            argv.extend([
                "-boot",
                "c",
                "-drive",
                f"file={overlay_disk},format=qcow2,media=disk,index=0",
            ])
            if extra_iso is not None:
                argv.extend([
                    "-drive",
                    f"file={extra_iso},format=raw,media=cdrom,readonly=on,index=2",
                ])

    if prom_envs:
        for env_expr in prom_envs:
            argv.extend(["-prom-env", env_expr])

    argv.extend(
        build_netdev_args(
            profile,
            topology=topology,
            user_net=user_net,
            user_net_guestfwds=user_net_guestfwds,
            rootless_l2=rootless_l2,
            socket_vmnet=socket_vmnet,
            socket_vmnet_fd=socket_vmnet_fd,
            l2_local_port=l2_local_port,
            l2_hub_port=l2_hub_port,
            l2_host=l2_host,
            host_platform=host_platform,
        )
    )

    # Display: headed cocoa (matching boot.sh) or headless VNC
    if headed and is_darwin:
        argv.extend(["-display", "cocoa,swap-opt-cmd=on"])
    else:
        argv.extend([
            "-display",
            "none",
            "-vnc",
            f"127.0.0.1:{profile.vnc_display},to=99",
        ])

    # QMP control socket + PID file
    argv.extend([
        "-qmp",
        f"unix:{qmp_socket},server=on,wait=off",
        "-pidfile",
        str(pid_file),
    ])

    # Virtual serial PTY for ARAP dial-in testing (discoverable via QMP query-chardev)
    if enable_serial_pty and profile.supports_serial_arap:
        argv.extend([
            "-chardev",
            "pty,id=serial0",
            "-serial",
            "chardev:serial0",
        ])

    # Fast-resume snapshot only applies when the active overlay qcow2 itself contains
    # `profile.snapshot_name` (fresh `-b` CoW overlays never inherit backing-file snapshots).
    if not netboot and overlay_disk is not None:
        backing_is_qcow2 = base_disk is None or detect_backing_format(base_disk) == "qcow2"
        overlay_can_loadvm = (
            has_overlay_snapshot
            if has_overlay_snapshot is not None
            else (backing_is_qcow2 and qcow2_has_snapshot(overlay_disk, profile.snapshot_name))
        )
        if not cold_boot and profile.snapshot_name and overlay_can_loadvm:
            argv.extend(["-loadvm", profile.snapshot_name])

    return argv


def resolve_emulator_binary(profile: VMProfile, vm_dir: Optional[Path] = None) -> str:
    """Resolve the first installed emulator binary for a profile, falling back to its primary binary name."""
    candidates = profile.emulator_candidates or (profile.qemu_binary,)
    for cand in candidates:
        found = shutil.which(cand)
        if found:
            return found
    if profile.id == "sys608":
        vdir = vm_dir or default_vm_dir()
        for app_bin in (
            vdir / "bin" / "Snow.app" / "Contents" / "MacOS" / "Snow",
            Path("/Applications/Snow.app/Contents/MacOS/Snow"),
        ):
            if app_bin.is_file():
                return str(app_bin)
    return candidates[0]


def infer_snow_model(rom_path: Path) -> str:
    """Infer Snow v1.6.0 machine model identifier from a classic 68k ROM filename."""
    lower = rom_path.name.lower()
    if "se30" in lower or "se_30" in lower or "se-30" in lower:
        return "Se30"
    if "plus" in lower:
        return "Plus"
    if "classic" in lower:
        return "Classic"
    return "SeFdhd"


def build_snow_workspace(
    rom_path: Path,
    runtime_disk: Path,
    *,
    model: Optional[str] = None,
) -> str:
    """Generate a throwaway Snow v1.6.0 .snoww JSON workspace with SCSI ID 0 + LocalTalk over UDP."""
    ws = {
        "rom_path": str(rom_path),
        "model": model or infer_snow_model(rom_path),
        "scsi_targets": [
            {"Disk": str(runtime_disk)},
            "None",
            "None",
            "None",
            "None",
            "None",
            "None",
        ],
        "serial_bridges": [None, "LocalTalk"],
    }
    return json.dumps(ws, indent=2) + "\n"


def build_disk_clone_argv(
    base_disk: Path,
    runtime_disk: Path,
    *,
    host_platform: Optional[str] = None,
) -> List[str]:
    """Build an atomic CoW clone command for non-QEMU raw/dsk/2mg disks so golden images stay immutable."""
    plat = (host_platform or sys.platform).lower()
    if plat.startswith("darwin"):
        # APFS copy-on-write clone (zero extra blocks until mutated).
        return ["cp", "-c", str(base_disk), str(runtime_disk)]
    return ["cp", "--reflink=auto", str(base_disk), str(runtime_disk)]


def build_gsport_config(
    rom_path: Path,
    runtime_disk: Path,
    *,
    ltoudp_group: str = LTOUDP_MULTICAST_GROUP,
    ltoudp_port: int = LTOUDP_PORT,
) -> str:
    """Generate a throwaway GSport / KEGS config.txt mounting the cloned GS/OS disk with LToUDP enabled."""
    return "\n".join([
        "# Auto-generated throwaway GSport / KEGS config by AfterTalk aft-vm-lab",
        "# Golden ROM and disk images are never modified.",
        f"g_cfg_rom_path = {rom_path}",
        f"s7d1 = {runtime_disk}",
        "g_limit_speed = 2",
        "g_mem_size_exp = 0x800000",
        "g_ethernet = 1",
        "g_ethernet_interface = 0",
        "g_appletalk_bridging = 1",
        f"# LocalTalk over UDP multicast endpoint: {ltoudp_group}:{ltoudp_port}",
        "",
    ])


def build_emulator_argv(
    profile: VMProfile,
    *,
    runtime_disk: Path,
    rom_path: Optional[Path] = None,
    config_path: Optional[Path] = None,
    headed: bool = False,
    emulator_bin: Optional[str] = None,
) -> List[str]:
    """Construct launch argv for non-QEMU vintage LToUDP emulators (Snow / Mini vMac, GSport / KEGS)."""
    if profile.is_qemu:
        raise ValueError(f"VM profile '{profile.id}' uses QEMU; call build_qemu_argv() instead.")
    if profile.needs_rom and rom_path is None:
        raise ValueError(f"VM profile '{profile.id}' requires a user-supplied ROM file.")

    binary = emulator_bin or resolve_emulator_binary(profile)
    bin_name = Path(binary).name.lower()

    if profile.id == "sys608":
        if "vmac" in bin_name:
            # Mini vMac accepts disk image path(s) directly and reads vMac.ROM from cwd/bundle.
            return [binary, str(runtime_disk)]
        # Snow Macintosh emulator v1.6.0+ (github.com/twvd/snow) with LToUDP LocalTalk bridge on SCC port B.
        if config_path is None:
            raise ValueError("System 6.0.8 (sys608) Snow launch requires a generated runtime .snoww workspace path.")
        return [binary, "--serial-bridge-b", "localtalk", str(config_path)]

    if profile.id == "a2gs":
        if config_path is None:
            raise ValueError("Apple IIgs (a2gs) launch requires a generated runtime config_path.")
        argv = [binary, "-config", str(config_path)]
        if not headed:
            argv.append("-nogui")
        return argv

    raise ValueError(f"Unsupported non-QEMU emulator profile '{profile.id}' ({profile.emulator}).")


def provisioning_recipe(vm_id: str, vm_dir: Optional[Path] = None) -> Dict[str, object]:
    """Return structured one-command provisioning instructions for a VM profile."""
    profile = get_profile(vm_id)
    vdir = vm_dir or default_vm_dir()
    target_dir = vdir / profile.id

    if profile.id == "sys608":
        return {
            "id": profile.id,
            "label": profile.label,
            "emulator": "Snow (github.com/twvd/snow) or Mini vMac (LocalTalk over UDP)",
            "transport": f"LToUDP ({LTOUDP_MULTICAST_GROUP}:{LTOUDP_PORT})",
            "requiredFiles": [
                f"{target_dir}/MacSE30.ROM (or MacSE.ROM / MacPlus.ROM / vMac.ROM)",
                f"{target_dir}/System6.0.8.hda (or System6.0.8.dsk with AppleShare 2.0 installed)",
            ],
            "steps": [
                f"mkdir -p {target_dir}",
                "# Install Snow emulator (Rust/Cargo) or Mini vMac with LocalTalk-over-UDP enabled:",
                "cargo install snowemu  # or download release binary from https://github.com/twvd/snow/releases",
                f"# Copy your user-supplied ROM and System 6.0.8 disk into {target_dir}/ (NEVER commit to git)",
                "./scripts/vm-lab/aft-vm-lab init",
                "./scripts/vm-lab/aft-vm-lab up --vms sys608",
                "aft afp serve --ltoudp --name 'AfterTalk-608' --volume /tmp/share:Share",
            ],
            "notes": (
                "Targets AFP 1.1 (#200), AppleShare 2.0, legacy Desktop file, AppleShare Workstation Boot, "
                "NBP, AEP, PAP, and TimeLord over zero-sudo LToUDP (239.192.76.84:1954)."
            ),
        }

    if profile.id == "macosx104":
        return {
            "id": profile.id,
            "label": profile.label,
            "emulator": "QEMU (qemu-system-ppc -M mac99,via=pmu)",
            "transport": "EtherTalk + TCP/IP (socket_vmnet / rootless-l2 / user-net)",
            "requiredFiles": [
                f"{target_dir}/disk.qcow2 (installed from user-supplied Mac OS X 10.4 Tiger PPC retail ISO)",
            ],
            "steps": [
                f"mkdir -p {target_dir}",
                f"qemu-img create -f qcow2 {target_dir}/disk.qcow2 8G",
                (
                    "qemu-system-ppc -L /opt/homebrew/share/qemu -M mac99,via=pmu -m 512 -g 1024x768x32 "
                    f"-boot d -drive file={target_dir}/disk.qcow2,format=qcow2,media=disk,index=0 "
                    "-drive file=/path/to/MacOSX_10.4_Tiger_PPC.iso,format=raw,media=cdrom,readonly=on,index=2 "
                    "-netdev user,id=net0 -device sungem,netdev=net0,mac=08:00:07:12:34:a4"
                ),
                "# Inside Tiger: create user 'testuser' (password 'afttest1'), enable Personal File Sharing, Remote Apple Events, & Apple Remote Desktop",
                "./scripts/vm-lab/aft-vm-lab init",
                "./scripts/vm-lab/aft-vm-lab up --vms macosx104 --socket-vmnet",
            ],
            "notes": (
                "Targets AFP 3.1/3.2 (#201) + DHX2 + UTF-8 long filenames + >2 GB 64-bit Ext ops, "
                "Bonjour (_afpovertcp._tcp), ARD 1.x/2.x, Mac OS X eppc://, LPR, Retro Proxy, and MacIP/Router."
            ),
        }

    if profile.id == "a2gs":
        return {
            "id": profile.id,
            "label": profile.label,
            "emulator": "GSport or KEGS (Slot 7 LocalTalk over UDP)",
            "transport": f"LToUDP ({LTOUDP_MULTICAST_GROUP}:{LTOUDP_PORT})",
            "requiredFiles": [
                f"{target_dir}/ROM3 (Apple IIgs ROM03 or ROM01)",
                f"{target_dir}/GSOS6.0.1.2mg (or .hdv/.po with AppleShare IIgs FST & Slot 7 AppleTalk enabled)",
            ],
            "steps": [
                f"mkdir -p {target_dir}",
                "# Build or install GSport / KEGS with AppleTalk LToUDP bridge enabled:",
                "#   https://david-schmidt.github.io/gsport/  (or KEGS)",
                f"# Copy your user-supplied ROM3 and GS/OS 6.0.1 image into {target_dir}/ (NEVER commit to git)",
                "./scripts/vm-lab/aft-vm-lab init",
                "./scripts/vm-lab/aft-vm-lab up --vms a2gs",
                "aft afp serve --ltoudp --name 'AfterTalk-IIgs' --volume /tmp/share:Share",
            ],
            "notes": (
                "Stretch target for AFP 1.1 + 6-byte ProDOS Info ($0F/$0200, #200), AppleShare IIgs client, "
                "LocalTalk over UDP, NBP, PAP, and TimeLord."
            ),
        }

    return {
        "id": profile.id,
        "label": profile.label,
        "emulator": f"QEMU ({profile.qemu_binary} -M {profile.machine})",
        "transport": "EtherTalk + TCP/IP (socket_vmnet / rootless-l2 / vmnet-shared)",
        "requiredFiles": [
            f"{target_dir}/disk.qcow2 (or auto-discovered under ~/macemu/{profile.macemu_subdir}/)",
        ],
        "steps": [
            "./scripts/vm-lab/aft-vm-lab init",
            f"./scripts/vm-lab/aft-vm-lab up --vms {profile.id} --socket-vmnet",
        ],
        "notes": f"See docs/testing/VM_LAB_SETUP.md for full {profile.label} golden-image setup.",
    }


def profile_to_dict(profile: VMProfile) -> Dict[str, object]:
    data = asdict(profile)
    data["vnc_port"] = profile.vnc_port
    data["is_qemu"] = profile.is_qemu
    return data
