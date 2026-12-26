"""VM profiles, manifest management, and QEMU argv builders for AfterTalk VM Lab."""

from __future__ import annotations

import json
import os
import sys
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Dict, List, Optional, Tuple


@dataclass(frozen=True)
class VMProfile:
    """Static profile describing a Classic Mac QEMU guest VM."""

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
    snapshot_name: str = "ready"
    zone_segment: str = "zone-a"
    supports_serial_arap: bool = True
    default_user: str = "testuser"
    default_password: str = "aftertalk"
    default_volume: str = "Macintosh HD"

    @property
    def vnc_port(self) -> int:
        return 5900 + self.vnc_display


PROFILES: Dict[str, VMProfile] = {
    "sys761": VMProfile(
        id="sys761",
        label="System 7.6.1",
        phase=1,
        arch="m68k",
        qemu_binary="qemu-system-m68k",
        machine="q800",
        memory_mb=128,
        nic="dp83932",
        mac="52:54:00:af:07:61",
        vnc_display=11,
        computer_name="AfterTalk-761",
        needs_rom=True,
        needs_pram=True,
        display_geometry="800x600x8",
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
        memory_mb=128,
        nic="dp83932",
        mac="52:54:00:af:08:10",
        vnc_display=12,
        computer_name="AfterTalk-81",
        needs_rom=True,
        needs_pram=True,
        display_geometry="800x600x8",
        zone_segment="zone-b",
        supports_serial_arap=True,
    ),
    "macos86": VMProfile(
        id="macos86",
        label="Mac OS 8.6",
        phase=2,
        arch="ppc",
        qemu_binary="qemu-system-ppc",
        machine="mac99,via=pmu",
        memory_mb=256,
        nic="sungem",
        mac="52:54:00:af:08:60",
        vnc_display=13,
        computer_name="AfterTalk-86",
        needs_rom=False,
        needs_pram=False,
        display_geometry="1024x768x32",
        zone_segment="zone-a",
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
        mac="52:54:00:af:09:22",
        vnc_display=14,
        computer_name="AfterTalk-922",
        needs_rom=False,
        needs_pram=False,
        display_geometry="1024x768x32",
        zone_segment="zone-b",
        supports_serial_arap=True,
    ),
}

PHASE1_VMS: Tuple[str, ...] = ("sys761", "macos81")
PHASE2_VMS: Tuple[str, ...] = ("macos86", "macos922")
ALL_VMS: Tuple[str, ...] = tuple(PROFILES.keys())


def default_vm_dir() -> Path:
    """Return the local directory storing immutable golden VM images."""
    raw = os.environ.get("AFTERTALK_VM_DIR", "~/AfterTalkTestVMs")
    return Path(raw).expanduser()


def default_runtime_dir(vm_dir: Optional[Path] = None) -> Path:
    """Return the directory for throwaway CoW overlays, QMP sockets, and PIDs."""
    override = os.environ.get("AFTERTALK_VM_RUNTIME_DIR")
    if override:
        return Path(override).expanduser()
    base = vm_dir if vm_dir is not None else default_vm_dir()
    return base / ".runtime"


def get_profile(vm_id: str) -> VMProfile:
    if vm_id not in PROFILES:
        valid = ", ".join(ALL_VMS)
        raise ValueError(f"Unknown VM profile '{vm_id}'. Valid profiles: {valid}")
    return PROFILES[vm_id]


def parse_vm_list(raw: Optional[str], default: Tuple[str, ...] = PHASE1_VMS) -> List[str]:
    """Parse a comma-separated VM list or preset ('phase1', 'phase2', 'all')."""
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
        else:
            get_profile(tok)
            expanded = [tok]
        for vm_id in expanded:
            if vm_id not in result:
                result.append(vm_id)
    return result


def build_manifest(vm_dir: Path) -> Dict[str, object]:
    """Construct the manifest dictionary for all configured VM profiles."""
    vms_section: Dict[str, object] = {}
    for vm_id, profile in PROFILES.items():
        subdir = vm_dir / vm_id
        entry: Dict[str, object] = {
            "id": profile.id,
            "label": profile.label,
            "phase": profile.phase,
            "arch": profile.arch,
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
            "disk": str(subdir / "disk.qcow2"),
            "credentials": {
                "user": profile.default_user,
                "password": profile.default_password,
                "volume": profile.default_volume,
            },
        }
        if profile.needs_rom:
            entry["rom"] = str(subdir / "q800.rom")
        if profile.needs_pram:
            entry["pram"] = str(subdir / "pram.img")
        vms_section[vm_id] = entry

    return {
        "schemaVersion": 1,
        "vmDir": str(vm_dir),
        "netbootDir": str(vm_dir / "netboot"),
        "vms": vms_section,
    }


def init_vm_dir(vm_dir: Path) -> Tuple[Path, Dict[str, Dict[str, bool]]]:
    """Create VM directory layout and manifest.json without mutating existing images."""
    vm_dir.mkdir(parents=True, exist_ok=True)
    for vm_id in ALL_VMS:
        (vm_dir / vm_id).mkdir(parents=True, exist_ok=True)
    (vm_dir / "netboot").mkdir(parents=True, exist_ok=True)

    manifest_path = vm_dir / "manifest.json"
    manifest = build_manifest(vm_dir)
    if manifest_path.exists():
        # Preserve any custom user overrides in existing manifest while ensuring all 4 VMs exist.
        try:
            existing = json.loads(manifest_path.read_text(encoding="utf-8"))
            existing_vms = existing.get("vms", {}) if isinstance(existing, dict) else {}
            merged_vms = dict(manifest["vms"])
            for vm_id, custom in existing_vms.items():
                if vm_id in merged_vms and isinstance(custom, dict):
                    merged = dict(merged_vms[vm_id])
                    merged.update(custom)
                    merged_vms[vm_id] = merged
            manifest["vms"] = merged_vms
        except (OSError, json.JSONDecodeError):
            pass

    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

    readiness: Dict[str, Dict[str, bool]] = {}
    for vm_id, profile in PROFILES.items():
        vm_entry = manifest["vms"][vm_id]
        disk_ok = Path(vm_entry["disk"]).is_file()
        rom_ok = True if not profile.needs_rom else Path(vm_entry["rom"]).is_file()
        pram_ok = True if not profile.needs_pram else Path(vm_entry["pram"]).is_file()
        readiness[vm_id] = {
            "disk": disk_ok,
            "rom": rom_ok,
            "pram": pram_ok,
            "ready": disk_ok and rom_ok,
        }
    return manifest_path, readiness


def load_manifest(vm_dir: Path) -> Dict[str, object]:
    """Load manifest.json from vm_dir, falling back to default manifest in memory."""
    manifest_path = vm_dir / "manifest.json"
    if manifest_path.is_file():
        return json.loads(manifest_path.read_text(encoding="utf-8"))
    return build_manifest(vm_dir)


def detect_backing_format(base_disk: Path) -> str:
    """Infer QEMU backing disk format from file extension."""
    suffix = base_disk.suffix.lower()
    if suffix in (".qcow2", ".qcow"):
        return "qcow2"
    return "raw"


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


def build_netdev_args(
    profile: VMProfile,
    topology: str,
    host_platform: Optional[str] = None,
) -> List[str]:
    """Build QEMU -netdev and -device arguments for shared or multi-zone L2 topologies."""
    if topology not in ("shared", "multi-zone"):
        raise ValueError(f"Unsupported topology '{topology}'. Expected 'shared' or 'multi-zone'.")

    plat = (host_platform or sys.platform).lower()
    is_darwin = plat.startswith("darwin")

    if topology == "shared":
        if is_darwin:
            netdev = "vmnet-shared,id=net0"
        else:
            netdev = f"tap,id=net0,ifname=tap-{profile.id},script=no,downscript=no"
    else:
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
    overlay_disk: Path,
    qmp_socket: Path,
    pid_file: Path,
    topology: str = "shared",
    rom_path: Optional[Path] = None,
    pram_copy: Optional[Path] = None,
    cold_boot: bool = False,
    enable_serial_pty: bool = True,
    host_platform: Optional[str] = None,
    extra_iso: Optional[Path] = None,
) -> List[str]:
    """Construct the exact QEMU argv for launching a Classic Mac VM safely from a CoW overlay."""
    argv: List[str] = [
        profile.qemu_binary,
        "-name",
        f"aftertalk-{profile.id}",
        "-M",
        profile.machine,
        "-m",
        str(profile.memory_mb),
        "-g",
        profile.display_geometry,
    ]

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
            f"file={overlay_disk},media=disk,format=qcow2,if=none,id=hd0",
        ])
        if extra_iso is not None:
            argv.extend([
                "-device",
                "scsi-cd,scsi-id=3,drive=cd0",
                "-drive",
                f"file={extra_iso},media=cdrom,format=raw,readonly=on,if=none,id=cd0",
            ])
    else:
        argv.extend([
            "-drive",
            f"file={overlay_disk},format=qcow2,media=disk",
        ])
        if extra_iso is not None:
            argv.extend([
                "-drive",
                f"file={extra_iso},format=raw,media=cdrom,readonly=on",
            ])

    argv.extend(build_netdev_args(profile, topology=topology, host_platform=host_platform))

    # Headless VNC + QMP control socket
    argv.extend([
        "-display",
        "none",
        "-vnc",
        f"127.0.0.1:{profile.vnc_display}",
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

    # Fast-resume snapshot unless explicitly cold-booting
    if not cold_boot and profile.snapshot_name:
        argv.extend(["-loadvm", profile.snapshot_name])

    return argv


def profile_to_dict(profile: VMProfile) -> Dict[str, object]:
    data = asdict(profile)
    data["vnc_port"] = profile.vnc_port
    return data
