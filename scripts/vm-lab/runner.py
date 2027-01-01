"""Multi-VM QEMU lab lifecycle orchestrator, guest RPC wrapper, and test runner."""

from __future__ import annotations

import json
import os
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from l2_hub import PERMANENT_REGISTRATION_MAGIC
from qmp import QMPClient, QMPError, ppm_to_png
from results_store import (
    detect_git_info,
    detect_host_target,
    init_results,
    load_catalog,
    make_run_id,
    recompute_summary,
    save_results_and_history,
    update_cell,
    utc_now_iso,
)
from vm_profiles import (
    LTOUDP_MULTICAST_GROUP,
    LTOUDP_PORT,
    PHASE1_VMS,
    build_disk_clone_argv,
    build_emulator_argv,
    build_gsport_config,
    build_overlay_argv,
    build_qemu_argv,
    build_snow_workspace,
    default_macemu_dir,
    default_runtime_dir,
    default_socket_vmnet_client,
    default_socket_vmnet_path,
    default_vm_dir,
    detect_backing_format,
    get_profile,
    load_manifest,
    needs_sudo_for_network,
    resolve_emulator_binary,
    wrap_socket_vmnet_argv,
)

# Apple Event 4CC mappings exposed by scripts/vm-lab/AfterTalkTestAgent.applescript
TEST_AGENT_ACTIONS: Dict[str, Dict[str, str]] = {
    "ping": {"class": "AFTL", "event": "PING", "description": "Readiness probe returning OS version & uptime"},
    "mountVolume": {"class": "AFTL", "event": "MNTV", "description": "Mount an AFP share and confirm Finder visibility"},
    "fileInfo": {"class": "AFTL", "event": "FINF", "description": "Return size, Type/Creator, forks, and MacRoman name"},
    "printDoc": {"class": "AFTL", "event": "PRNT", "description": "Print a SimpleText fixture to the configured printer"},
    "getClock": {"class": "AFTL", "event": "CLOK", "description": "Return Mac local system date/time for TimeLord/SNTP"},
    "dialARAP": {"class": "AFTL", "event": "ARAP", "description": "Trigger Remote Access dial-in or hangup over serial"},
    "fetchURL": {"class": "AFTL", "event": "FURL", "description": "Fetch a URL via Classic browser through Retro Proxy / MacIP"},
}


def repo_root_from_here() -> Path:
    return Path(__file__).resolve().parents[2]


def state_file_path(runtime_dir: Path) -> Path:
    return runtime_dir / "state.json"


def load_runtime_state(runtime_dir: Path) -> Dict[str, Any]:
    path = state_file_path(runtime_dir)
    if path.is_file():
        try:
            return json.loads(path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            pass
    return {"schemaVersion": 1, "vms": {}}


def save_runtime_state(runtime_dir: Path, state: Dict[str, Any]) -> None:
    runtime_dir.mkdir(parents=True, exist_ok=True)
    path = state_file_path(runtime_dir)
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(state, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, path)


def _pid_alive(pid: Optional[int]) -> bool:
    if not pid or pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except PermissionError:
        # Process exists but is owned by root (e.g. launched via sudo for vmnet-shared)
        return True
    except OSError:
        return False


def _command_line(pid: int) -> str:
    """The program and arguments of a process, on macOS and Linux."""
    proc = subprocess.run(["ps", "-ww", "-o", "command=", "-p", str(pid)], capture_output=True, text=True, check=False)
    return proc.stdout


def _is_running(info: Dict[str, Any]) -> bool:
    """Whether the emulator or hub that `info` (from state.json) describes still runs.

    After a restart of the computer its process number can belong to any other program, so the command line
    must also name one of its own files.
    """
    pid = info.get("pid")
    files = [info[key] for key in ("pidFile", "overlayDisk", "configFile") if info.get(key)]
    return _pid_alive(pid) and any(name in _command_line(pid) for name in files)


def _allocate_ephemeral_udp_ports(count: int, host: str = "127.0.0.1") -> List[int]:
    """Reserve `count` distinct free localhost UDP ports atomically."""
    sockets: List[socket.socket] = []
    ports: List[int] = []
    try:
        for _ in range(count):
            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            sock.bind((host, 0))
            ports.append(int(sock.getsockname()[1]))
            sockets.append(sock)
    finally:
        for sock in sockets:
            try:
                sock.close()
            except OSError:
                pass
    return ports


def _l2_hub_script_path() -> Path:
    return Path(__file__).resolve().parent / "l2_hub.py"


def _pcap_path_for_segment(base_pcap: Optional[Path], segment: str, multi_segment: bool) -> Optional[Path]:
    if base_pcap is None:
        return None
    if not multi_segment:
        return base_pcap
    suffix = base_pcap.suffix or ".pcap"
    return base_pcap.with_name(f"{base_pcap.stem}-{segment}{suffix}")


def _segments_for_plans(vm_ids: List[str], topology: str) -> List[str]:
    qemu_ids = [vm_id for vm_id in vm_ids if get_profile(vm_id).is_qemu]
    if not qemu_ids:
        return []
    if topology == "multi-zone":
        segments: List[str] = []
        for vm_id in qemu_ids:
            seg = get_profile(vm_id).zone_segment
            if seg not in segments:
                segments.append(seg)
        return segments or ["zone-a", "zone-b"]
    return ["shared"]


def _build_hub_plan(
    *,
    segment: str,
    hub_port: int,
    peer_ports: List[int],
    runtime_dir: Path,
    pcap_path: Optional[Path] = None,
    l2_host: str = "127.0.0.1",
) -> Dict[str, Any]:
    hub_dir = runtime_dir / "l2-hub"
    pid_file = hub_dir / f"hub-{segment}.pid"
    port_file = hub_dir / f"hub-{segment}.json"
    log_file = hub_dir / f"hub-{segment}.log"
    argv: List[str] = [
        sys.executable,
        str(_l2_hub_script_path()),
        "--host",
        l2_host,
        "--port",
        str(hub_port),
        "--segment",
        segment,
        "--pid-file",
        str(pid_file),
        "--port-file",
        str(port_file),
    ]
    for peer_port in peer_ports:
        argv.extend(["--peer", f"{l2_host}:{peer_port}"])
    if pcap_path is not None:
        argv.extend(["--pcap", str(pcap_path)])
    return {
        "segment": segment,
        "host": l2_host,
        "port": hub_port,
        "interface": f"udp://{l2_host}:{hub_port}",
        "peerPorts": list(peer_ports),
        "pcap": str(pcap_path) if pcap_path else None,
        "pidFile": str(pid_file),
        "portFile": str(port_file),
        "logFile": str(log_file),
        "argv": argv,
    }


def plan_vm_launch(
    vm_ids: List[str],
    *,
    vm_dir: Optional[Path] = None,
    macemu_dir: Optional[Path] = None,
    runtime_dir: Optional[Path] = None,
    topology: str = "shared",
    user_net: bool = False,
    user_net_guestfwds: Optional[List[str]] = None,
    rootless_l2: bool = False,
    socket_vmnet: bool = False,
    socket_vmnet_path: Optional[Path] = None,
    socket_vmnet_client: Optional[Path] = None,
    l2_hub_ports: Optional[Dict[str, int]] = None,
    l2_vm_ports: Optional[Dict[str, int]] = None,
    l2_host: str = "127.0.0.1",
    headed: bool = False,
    netboot: bool = False,
    netboot_iso: Optional[Path] = None,
    netboot_boot_cmd: Optional[str] = None,
    prom_envs: Optional[List[str]] = None,
    host_platform: Optional[str] = None,
) -> List[Dict[str, Any]]:
    """Build complete launch plan (CoW overlay or diskless NetBoot, PRAM copy, ClassicVirtIO, QEMU argv) for each VM."""
    vdir = vm_dir or default_vm_dir()
    mdir = macemu_dir or default_macemu_dir()
    rdir = runtime_dir or default_runtime_dir(vdir)
    manifest = load_manifest(vdir, macemu_dir=mdir)
    manifest_vms = manifest.get("vms", {}) if isinstance(manifest, dict) else {}

    effective_socket_vmnet = (socket_vmnet or topology == "socket-vmnet")
    effective_rootless = (rootless_l2 or topology == "rootless-l2")
    active_modes = sum(bool(x) for x in (user_net, effective_rootless, effective_socket_vmnet))
    if active_modes > 1:
        raise ValueError("Choose only one of --user-net, --rootless-l2, or --socket-vmnet.")

    resolved_vmnet_client = socket_vmnet_client or default_socket_vmnet_client()
    resolved_vmnet_path = socket_vmnet_path or default_socket_vmnet_path()

    requires_sudo = needs_sudo_for_network(
        topology=topology,
        user_net=user_net,
        rootless_l2=effective_rootless,
        socket_vmnet=effective_socket_vmnet,
        host_platform=host_platform,
    )

    hub_ports: Dict[str, int] = dict(l2_hub_ports or {})
    vm_ports: Dict[str, int] = dict(l2_vm_ports or {})
    if effective_rootless:
        segments = _segments_for_plans(vm_ids, topology)
        for idx, seg in enumerate(segments):
            hub_ports.setdefault(seg, 15000 + idx)
        for idx, vm_id in enumerate(vm_ids):
            prof = get_profile(vm_id)
            if prof.is_qemu:
                vm_ports.setdefault(prof.id, 15100 + idx)

    plans: List[Dict[str, Any]] = []
    for vm_id in vm_ids:
        profile = get_profile(vm_id)
        ventry = manifest_vms.get(profile.id, {})
        vm_run_dir = rdir / profile.id

        # Non-QEMU vintage LToUDP emulators (System 6.0.8 via Snow/Mini vMac, Apple IIgs via GSport/KEGS).
        # Never mutate golden images: always clone the disk into runtime_dir before launch.
        if not profile.is_qemu:
            if netboot:
                raise ValueError(
                    f"Classic Mac NetBoot 2.0 (--netboot) requires a New World PowerPC mac99 profile, "
                    f"not '{profile.id}' ({profile.emulator})."
                )
            default_disk_name = profile.disk_candidates[0] if profile.disk_candidates else "disk.img"
            base_disk = Path(ventry.get("disk", vdir / profile.id / default_disk_name))
            rom_str = ventry.get("rom")
            default_rom_name = profile.rom_candidates[0] if profile.rom_candidates else "rom.bin"
            rom_path = Path(rom_str) if (profile.needs_rom and rom_str) else (vdir / profile.id / default_rom_name if profile.needs_rom else None)

            disk_suffix = base_disk.suffix or ".img"
            runtime_disk = vm_run_dir / f"{profile.id}-disk{disk_suffix}"
            if profile.id == "a2gs":
                config_file: Optional[Path] = vm_run_dir / f"{profile.id}-config.txt"
            elif profile.id == "sys608":
                config_file = vm_run_dir / f"{profile.id}.snoww"
            else:
                config_file = None
            pid_file = vm_run_dir / f"{profile.id}.pid"
            log_file = vm_run_dir / f"{profile.id}.log"

            emulator_bin = resolve_emulator_binary(profile, vm_dir=vdir)
            overlay_argv = build_disk_clone_argv(base_disk, runtime_disk, host_platform=host_platform)
            emu_argv = build_emulator_argv(
                profile,
                runtime_disk=runtime_disk,
                rom_path=rom_path,
                config_path=config_file,
                headed=headed,
                emulator_bin=emulator_bin,
            )
            ltoudp_endpoint = f"ltoudp://{LTOUDP_MULTICAST_GROUP}:{LTOUDP_PORT}"
            plans.append(
                {
                    "id": profile.id,
                    "label": profile.label,
                    "phase": profile.phase,
                    "arch": profile.arch,
                    "emulator": profile.emulator,
                    "transport": profile.transport,
                    "mac": profile.mac,
                    "vncDisplay": None,
                    "vncPort": None,
                    "topology": "ltoudp",
                    "userNet": False,
                    "rootlessL2": False,
                    "socketVmnet": False,
                    "socketVmnetPath": None,
                    "socketVmnetClient": None,
                    "netboot": False,
                    "netbootIso": None,
                    "l2Segment": None,
                    "l2HubPort": None,
                    "l2VmPort": None,
                    "l2Interface": None,
                    "ltoudpEndpoint": ltoudp_endpoint,
                    "needsSudo": False,
                    "zoneSegment": profile.zone_segment,
                    "backingFormat": "raw",
                    "source": ventry.get("source", "missing"),
                    "baseDisk": str(base_disk),
                    "overlayDisk": str(runtime_disk),
                    "rom": str(rom_path) if rom_path else None,
                    "basePram": None,
                    "pramCopy": None,
                    "declrom": None,
                    "sharedDir": None,
                    "configFile": str(config_file) if config_file else None,
                    "qmpSocket": None,
                    "pidFile": str(pid_file),
                    "logFile": str(log_file),
                    "overlayArgv": overlay_argv,
                    "qemuArgv": emu_argv,
                    "launchArgv": list(emu_argv),
                }
            )
            continue

        base_disk = None if netboot else Path(ventry.get("disk", vdir / profile.id / "disk.qcow2"))
        rom_str = ventry.get("rom")
        rom_path = Path(rom_str) if (profile.needs_rom and rom_str) else (vdir / profile.id / "quadra.rom" if profile.needs_rom else None)
        pram_str = ventry.get("pram")
        base_pram = Path(pram_str) if (profile.needs_pram and pram_str) else None
        declrom_str = ventry.get("declrom")
        declrom_path = Path(declrom_str) if declrom_str else None
        shared_str = ventry.get("sharedDir")
        shared_dir = Path(shared_str) if shared_str else None

        overlay_disk = None if netboot else (vm_run_dir / f"{profile.id}-overlay.qcow2")
        pram_copy = vm_run_dir / f"{profile.id}-pram.img" if profile.needs_pram else None
        qmp_socket = vm_run_dir / f"{profile.id}.qmp"
        pid_file = vm_run_dir / f"{profile.id}.pid"
        log_file = vm_run_dir / f"{profile.id}.log"

        # Always use an isolated throwaway shared folder under vm_run_dir when ClassicVirtIO
        # declrom is present so golden ~/macemu/*/shared folders are NEVER mutated by guest VMs.
        if declrom_path is not None:
            shared_dir = vm_run_dir / "shared"

        l2_segment: Optional[str] = None
        l2_hub_port: Optional[int] = None
        l2_vm_port: Optional[int] = None
        l2_interface: Optional[str] = None
        if effective_rootless:
            l2_segment = profile.zone_segment if topology == "multi-zone" else "shared"
            l2_hub_port = hub_ports[l2_segment]
            l2_vm_port = vm_ports[profile.id]
            l2_interface = f"udp://{l2_host}:{l2_hub_port}"

        backing_fmt = None if (netboot or base_disk is None) else detect_backing_format(base_disk)
        overlay_argv = (
            []
            if (netboot or base_disk is None or overlay_disk is None)
            else build_overlay_argv(base_disk, overlay_disk, backing_format=backing_fmt)
        )
        qemu_argv = build_qemu_argv(
            profile,
            overlay_disk=overlay_disk,
            qmp_socket=qmp_socket,
            pid_file=pid_file,
            base_disk=base_disk,
            topology=topology,
            user_net=user_net,
            user_net_guestfwds=user_net_guestfwds,
            rootless_l2=effective_rootless,
            socket_vmnet=effective_socket_vmnet,
            l2_local_port=l2_vm_port,
            l2_hub_port=l2_hub_port,
            l2_host=l2_host,
            rom_path=rom_path,
            pram_copy=pram_copy,
            declrom_path=declrom_path,
            shared_dir=shared_dir,
            headed=headed,
            enable_serial_pty=True,
            host_platform=host_platform,
            netboot=netboot,
            netboot_iso=netboot_iso,
            netboot_boot_cmd=netboot_boot_cmd,
            prom_envs=prom_envs,
        )
        if effective_socket_vmnet:
            launch_argv = wrap_socket_vmnet_argv(
                qemu_argv,
                socket_vmnet_client=resolved_vmnet_client,
                socket_vmnet_path=resolved_vmnet_path,
            )
        elif requires_sudo:
            launch_argv = ["sudo", *qemu_argv]
        else:
            launch_argv = list(qemu_argv)

        plans.append(
            {
                "id": profile.id,
                "label": profile.label,
                "phase": profile.phase,
                "arch": profile.arch,
                "emulator": profile.emulator,
                "transport": profile.transport,
                "mac": profile.mac,
                "vncDisplay": profile.vnc_display,
                "vncPort": profile.vnc_port,
                "topology": topology,
                "userNet": user_net,
                "rootlessL2": effective_rootless,
                "socketVmnet": effective_socket_vmnet,
                "socketVmnetPath": str(resolved_vmnet_path) if effective_socket_vmnet else None,
                "socketVmnetClient": str(resolved_vmnet_client) if effective_socket_vmnet else None,
                "netboot": netboot,
                "netbootIso": str(netboot_iso) if netboot_iso else None,
                "l2Segment": l2_segment,
                "l2HubPort": l2_hub_port,
                "l2VmPort": l2_vm_port,
                "l2Interface": l2_interface,
                "ltoudpEndpoint": None,
                "needsSudo": requires_sudo,
                "zoneSegment": profile.zone_segment,
                "backingFormat": backing_fmt,
                "source": "netboot" if netboot else ventry.get("source", "missing"),
                "baseDisk": str(base_disk) if base_disk else None,
                "overlayDisk": str(overlay_disk) if overlay_disk else None,
                "rom": str(rom_path) if rom_path else None,
                "basePram": str(base_pram) if base_pram else None,
                "pramCopy": str(pram_copy) if pram_copy else None,
                "declrom": str(declrom_path) if declrom_path else None,
                "sharedDir": str(shared_dir) if shared_dir else None,
                "configFile": None,
                "qmpSocket": str(qmp_socket),
                "pidFile": str(pid_file),
                "logFile": str(log_file),
                "overlayArgv": overlay_argv,
                "qemuArgv": qemu_argv,
                "launchArgv": launch_argv,
            }
        )
    return plans


def _ensure_qmp_socket_accessible(qmp_sock: Path, used_sudo: bool) -> None:
    """Ensure the QMP Unix socket created by a sudo-launched QEMU process is readable/writable by the caller."""
    if not used_sudo or os.geteuid() == 0:
        return
    uid = os.getuid()
    gid = os.getgid()
    subprocess.run(
        ["sudo", "chown", f"{uid}:{gid}", str(qmp_sock)],
        check=False,
        capture_output=True,
    )
    subprocess.run(
        ["sudo", "chmod", "0660", str(qmp_sock)],
        check=False,
        capture_output=True,
    )


def _start_l2_hub(hub_plan: Dict[str, Any]) -> Dict[str, Any]:
    """Launch `l2_hub.py` in the background and wait until its UDP socket is bound."""
    pid_file = Path(hub_plan["pidFile"])
    port_file = Path(hub_plan["portFile"])
    log_file = Path(hub_plan["logFile"])
    pid_file.parent.mkdir(parents=True, exist_ok=True)
    for stale in (pid_file, port_file):
        stale.unlink(missing_ok=True)

    log_fh = open(log_file, "wb")
    proc = subprocess.Popen(
        hub_plan["argv"],
        stdout=log_fh,
        stderr=subprocess.STDOUT,
        start_new_session=True,
    )
    log_fh.close()

    deadline = time.monotonic() + 5.0
    readiness: Optional[Dict[str, Any]] = None
    while time.monotonic() < deadline:
        if port_file.is_file():
            try:
                readiness = json.loads(port_file.read_text(encoding="utf-8"))
                break
            except (OSError, json.JSONDecodeError):
                pass
        if proc.poll() is not None:
            log_text = log_file.read_text(encoding="utf-8", errors="replace") if log_file.is_file() else ""
            raise RuntimeError(f"Rootless L2 hub ({hub_plan['segment']}) exited prematurely:\n{log_text}")
        time.sleep(0.05)

    if readiness is None:
        try:
            proc.terminate()
        except OSError:
            pass
        raise RuntimeError(f"Timed out waiting for rootless L2 hub ({hub_plan['segment']}) to bind.")

    return {
        **hub_plan,
        "pid": int(readiness.get("pid", proc.pid)),
        "port": int(readiness.get("port", hub_plan["port"])),
        "interface": str(readiness.get("interface", hub_plan["interface"])),
        "startedAt": utc_now_iso(),
    }


def _add_hub_peer(hub_info: Dict[str, Any], port: int) -> None:
    """Make the VM that will use the local UDP `port` a permanent peer of a running hub."""
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.bind((hub_info["host"], port))
        sock.sendto(PERMANENT_REGISTRATION_MAGIC, (hub_info["host"], hub_info["port"]))


def _stop_l2_hub(hub_info: Dict[str, Any], runtime_dir: Path) -> None:
    pid = hub_info.get("pid")
    if _is_running(hub_info):
        try:
            os.kill(pid, signal.SIGTERM)
        except OSError:
            pass
        deadline = time.monotonic() + 3.0
        while time.monotonic() < deadline and _pid_alive(pid):
            time.sleep(0.05)
        if _pid_alive(pid):
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass
    for key in ("pidFile", "portFile"):
        p_str = hub_info.get(key)
        if p_str:
            p = Path(p_str)
            if p.exists() and str(runtime_dir.resolve()) in str(p.resolve()):
                p.unlink(missing_ok=True)


def lab_up(
    vm_ids: List[str],
    *,
    vm_dir: Optional[Path] = None,
    macemu_dir: Optional[Path] = None,
    runtime_dir: Optional[Path] = None,
    topology: str = "shared",
    user_net: bool = False,
    user_net_guestfwds: Optional[List[str]] = None,
    rootless_l2: bool = False,
    socket_vmnet: bool = False,
    socket_vmnet_path: Optional[Path] = None,
    socket_vmnet_client: Optional[Path] = None,
    pcap: Optional[Path] = None,
    headed: bool = False,
    netboot: bool = False,
    netboot_iso: Optional[Path] = None,
    netboot_boot_cmd: Optional[str] = None,
    prom_envs: Optional[List[str]] = None,
    dry_run: bool = False,
    host_platform: Optional[str] = None,
) -> Dict[str, Any]:
    """Prepare CoW overlays (or diskless NetBoot) and boot all requested Classic Mac VMs concurrently."""
    vdir = vm_dir or default_vm_dir()
    mdir = macemu_dir or default_macemu_dir()
    rdir = runtime_dir or default_runtime_dir(vdir)
    effective_socket_vmnet = socket_vmnet or topology == "socket-vmnet"
    effective_rootless = (rootless_l2 or topology == "rootless-l2") and not user_net and not effective_socket_vmnet
    if sum(bool(x) for x in (user_net, rootless_l2 or topology == "rootless-l2", effective_socket_vmnet)) > 1:
        raise ValueError("Choose only one of --user-net, --rootless-l2, or --socket-vmnet.")

    resolved_vmnet_client = socket_vmnet_client or default_socket_vmnet_client()
    resolved_vmnet_path = socket_vmnet_path or default_socket_vmnet_path()

    state = load_runtime_state(rdir)
    running_hubs: Dict[str, Dict[str, Any]] = {}
    if not dry_run:
        for vm_id in (get_profile(v).id for v in vm_ids):
            info = state.get("vms", {}).get(vm_id)
            if info and _is_running(info):
                raise RuntimeError(
                    f"VM '{vm_id}' is already running (pid {info['pid']}). Stop it first: aft-vm-lab down --vms {vm_id}"
                )
        running_hubs = {seg: hub for seg, hub in state.get("hubs", {}).items() if _is_running(hub)}

    l2_hub_ports: Dict[str, int] = {}
    l2_vm_ports: Dict[str, int] = {}
    hub_plans: List[Dict[str, Any]] = []
    if effective_rootless:
        segments = _segments_for_plans(vm_ids, topology)
        canonical_ids = [get_profile(v).id for v in vm_ids if get_profile(v).is_qemu]
        if segments:
            if dry_run:
                for idx, seg in enumerate(segments):
                    l2_hub_ports[seg] = 15000 + idx
                for idx, cid in enumerate(canonical_ids):
                    l2_vm_ports[cid] = 15100 + idx
            else:
                allocated = _allocate_ephemeral_udp_ports(len(segments) + len(canonical_ids))
                for seg, port in zip(segments, allocated[: len(segments)]):
                    # The VMs that already run send to the port of their hub.
                    l2_hub_ports[seg] = running_hubs[seg]["port"] if seg in running_hubs else port
                for cid, port in zip(canonical_ids, allocated[len(segments) :]):
                    l2_vm_ports[cid] = port

            peers_by_segment: Dict[str, List[int]] = {seg: [] for seg in segments}
            for cid in canonical_ids:
                seg = get_profile(cid).zone_segment if topology == "multi-zone" else "shared"
                peers_by_segment[seg].append(l2_vm_ports[cid])

            multi_seg = len(segments) > 1
            for seg in segments:
                seg_pcap = _pcap_path_for_segment(pcap, seg, multi_seg)
                if seg in running_hubs and seg_pcap and running_hubs[seg].get("pcap") != str(seg_pcap):
                    raise RuntimeError(
                        f"The L2 hub ({seg}) already runs without this --pcap file. Stop its VMs first: aft-vm-lab down"
                    )
                hub_plans.append(
                    _build_hub_plan(
                        segment=seg,
                        hub_port=l2_hub_ports[seg],
                        peer_ports=peers_by_segment[seg],
                        runtime_dir=rdir,
                        pcap_path=seg_pcap,
                    )
                )

    plans = plan_vm_launch(
        vm_ids,
        vm_dir=vdir,
        macemu_dir=mdir,
        runtime_dir=rdir,
        topology=topology,
        user_net=user_net,
        user_net_guestfwds=user_net_guestfwds,
        rootless_l2=effective_rootless,
        socket_vmnet=effective_socket_vmnet,
        socket_vmnet_path=resolved_vmnet_path,
        socket_vmnet_client=resolved_vmnet_client,
        l2_hub_ports=l2_hub_ports if effective_rootless else None,
        l2_vm_ports=l2_vm_ports if effective_rootless else None,
        headed=headed,
        netboot=netboot,
        netboot_iso=netboot_iso,
        netboot_boot_cmd=netboot_boot_cmd,
        prom_envs=prom_envs,
        host_platform=host_platform,
    )

    aft_interfaces = {h["segment"]: h["interface"] for h in hub_plans}
    aft_interface = aft_interfaces.get("shared") if len(hub_plans) == 1 else None

    if dry_run:
        return {
            "dryRun": True,
            "topology": topology,
            "userNet": user_net,
            "rootlessL2": effective_rootless,
            "socketVmnet": effective_socket_vmnet,
            "socketVmnetPath": str(resolved_vmnet_path) if effective_socket_vmnet else None,
            "socketVmnetClient": str(resolved_vmnet_client) if effective_socket_vmnet else None,
            "netboot": netboot,
            "vmDir": str(vdir),
            "macemuDir": str(mdir),
            "runtimeDir": str(rdir),
            "hubs": hub_plans,
            "aftInterface": aft_interface,
            "aftInterfaces": aft_interfaces,
            "plans": plans,
        }

    # Verify prerequisites before launching any VM so partial boots don't happen
    missing: List[str] = []
    needs_qemu_img = False
    if effective_socket_vmnet and any(p.get("emulator", "qemu") == "qemu" for p in plans):
        if not resolved_vmnet_client.is_file():
            missing.append(f"socket_vmnet_client not found: {resolved_vmnet_client}")
        if not resolved_vmnet_path.exists():
            missing.append(f"socket_vmnet Unix socket not found: {resolved_vmnet_path}")
    for plan in plans:
        is_qemu = plan.get("emulator", "qemu") == "qemu"
        if not plan["netboot"]:
            if is_qemu:
                needs_qemu_img = True
            if not plan["baseDisk"] or not Path(plan["baseDisk"]).is_file():
                missing.append(f"{plan['id']}: missing golden disk {plan['baseDisk']}")
        elif plan.get("netbootIso") and not Path(plan["netbootIso"]).is_file():
            missing.append(f"{plan['id']}: missing netboot ISO {plan['netbootIso']}")
        if plan["rom"] and not Path(plan["rom"]).is_file():
            missing.append(f"{plan['id']}: missing ROM {plan['rom']}")
        if plan["declrom"] and not Path(plan["declrom"]).is_file():
            missing.append(f"{plan['id']}: missing ClassicVirtIO declrom {plan['declrom']}")
        emu_bin = plan["qemuArgv"][0]
        if not (Path(emu_bin).is_file() or shutil.which(emu_bin)):
            missing.append(f"{plan['id']}: {emu_bin} not found in PATH")
    if needs_qemu_img and shutil.which("qemu-img") is None:
        missing.append("qemu-img not found in PATH")
    if missing:
        raise RuntimeError("Cannot start VM lab:\n  - " + "\n  - ".join(missing))

    any_sudo = any(plan["needsSudo"] for plan in plans) and os.geteuid() != 0
    if any_sudo:
        # Refresh sudo credential timestamp once up front before spawning concurrent VMs
        subprocess.run(["sudo", "-v"], check=True)

    started_hubs: List[Dict[str, Any]] = []
    if effective_rootless:
        existing_hubs = state.setdefault("hubs", {})
        for hplan in hub_plans:
            seg = hplan["segment"]
            if seg in running_hubs:
                # Other VMs use it, so it goes on, with the new VMs as more peers.
                started = running_hubs[seg]
                for port in hplan["peerPorts"]:
                    _add_hub_peer(started, port)
                started["peerPorts"] = [*started["peerPorts"], *hplan["peerPorts"]]
            else:
                started = _start_l2_hub(hplan)
            existing_hubs[seg] = started
            # Saved after each start, so that `status` and `down` know it when a later one fails.
            save_runtime_state(rdir, state)
            started_hubs.append(started)

    launched: List[Dict[str, Any]] = []

    for plan in plans:
        vm_id = plan["id"]
        is_qemu = plan.get("emulator", "qemu") == "qemu"
        vm_run_dir = Path(plan["pidFile"]).parent
        vm_run_dir.mkdir(parents=True, exist_ok=True)
        if plan["sharedDir"]:
            Path(plan["sharedDir"]).mkdir(parents=True, exist_ok=True)

        # Clean stale overlay/socket/config from any prior crashed run
        stale_candidates = [plan["pidFile"]]
        if plan["qmpSocket"]:
            stale_candidates.append(plan["qmpSocket"])
        if plan["overlayDisk"]:
            stale_candidates.append(plan["overlayDisk"])
        if plan.get("configFile"):
            stale_candidates.append(plan["configFile"])
        for stale in stale_candidates:
            p = Path(stale)
            if p.exists():
                try:
                    p.unlink()
                except PermissionError:
                    subprocess.run(["sudo", "rm", "-f", str(p)], check=False)

        # Create throwaway CoW overlay (QEMU) or cloned runtime disk (Snow/Mini vMac/GSport)
        if plan["overlayArgv"]:
            if is_qemu:
                subprocess.run(plan["overlayArgv"], check=True, capture_output=True, text=True)
            else:
                clone_proc = subprocess.run(plan["overlayArgv"], check=False, capture_output=True, text=True)
                if clone_proc.returncode != 0:
                    shutil.copy2(plan["baseDisk"], plan["overlayDisk"])

        # Generate throwaway emulator config/workspace pointing to cloned runtime disk
        if plan.get("configFile") and plan.get("rom") and plan.get("overlayDisk"):
            cfg_path = Path(plan["configFile"])
            if vm_id == "sys608":
                cfg_path.write_text(
                    build_snow_workspace(Path(plan["rom"]), Path(plan["overlayDisk"])),
                    encoding="utf-8",
                )
            else:
                cfg_path.write_text(
                    build_gsport_config(Path(plan["rom"]), Path(plan["overlayDisk"])),
                    encoding="utf-8",
                )

        # Copy PRAM (or create zeroed 256-byte PRAM if golden PRAM absent)
        if plan["pramCopy"]:
            pram_dst = Path(plan["pramCopy"])
            if plan["basePram"] and Path(plan["basePram"]).is_file():
                shutil.copy2(plan["basePram"], pram_dst)
            else:
                pram_dst.write_bytes(bytes(256))

        use_sudo = bool(plan["needsSudo"]) and os.geteuid() != 0
        if use_sudo:
            cmd = ["sudo", *plan["qemuArgv"]]
        else:
            # Uses socket_vmnet_client wrapper when socket_vmnet is enabled, else plain qemuArgv
            cmd = plan["launchArgv"] if not plan["needsSudo"] else plan["qemuArgv"]

        proc_env = os.environ.copy()
        if not headed:
            proc_env["QEMU_AUDIO_DRV"] = "none"

        log_fh = open(plan["logFile"], "wb")
        proc = subprocess.Popen(
            cmd,
            stdout=log_fh,
            stderr=subprocess.STDOUT,
            start_new_session=True,
            env=proc_env,
        )
        log_fh.close()

        serial_pty: Optional[str] = None
        pid_file = Path(plan["pidFile"])
        if is_qemu and plan["qmpSocket"]:
            qmp_sock = Path(plan["qmpSocket"])
            deadline = time.monotonic() + 12.0
            while time.monotonic() < deadline:
                if proc.poll() is not None:
                    log_tail = ""
                    try:
                        log_tail = Path(plan["logFile"]).read_text(encoding="utf-8", errors="replace").strip()
                    except OSError:
                        pass
                    raise RuntimeError(
                        f"QEMU exited early for VM '{vm_id}' (rc={proc.returncode})"
                        + (f": {log_tail}" if log_tail else "")
                    )
                if qmp_sock.exists():
                    _ensure_qmp_socket_accessible(qmp_sock, used_sudo=use_sudo)
                    try:
                        with QMPClient(qmp_sock, timeout=2.0) as client:
                            serial_pty = client.get_serial_pty("serial0")
                        break
                    except (OSError, QMPError):
                        pass
                time.sleep(0.2)
        else:
            # Non-QEMU emulator: verify process did not immediately crash and record its PID.
            time.sleep(0.3)
            if proc.poll() is not None:
                log_tail = ""
                try:
                    log_tail = Path(plan["logFile"]).read_text(encoding="utf-8", errors="replace").strip()
                except OSError:
                    pass
                raise RuntimeError(
                    f"Emulator exited early for VM '{vm_id}' (rc={proc.returncode})"
                    + (f": {log_tail}" if log_tail else "")
                )
            pid_file.write_text(f"{proc.pid}\n", encoding="utf-8")

        actual_pid = proc.pid
        if pid_file.is_file():
            try:
                actual_pid = int(pid_file.read_text(encoding="utf-8").strip())
            except (OSError, ValueError):
                pass

        vm_state = {
            **plan,
            "pid": actual_pid,
            "usedSudo": use_sudo,
            "serialPty": serial_pty,
            "startedAt": utc_now_iso(),
        }
        state.setdefault("vms", {})[vm_id] = vm_state
        save_runtime_state(rdir, state)
        launched.append(vm_state)

    return {
        "dryRun": False,
        "topology": topology,
        "userNet": user_net,
        "rootlessL2": effective_rootless,
        "socketVmnet": effective_socket_vmnet,
        "socketVmnetPath": str(resolved_vmnet_path) if effective_socket_vmnet else None,
        "netboot": netboot,
        "runtimeDir": str(rdir),
        "hubs": started_hubs,
        "aftInterface": aft_interface,
        "aftInterfaces": aft_interfaces,
        "vms": launched,
    }


def lab_status(
    *,
    vm_dir: Optional[Path] = None,
    runtime_dir: Optional[Path] = None,
) -> Dict[str, Any]:
    """Inspect live PID, QMP status, VNC port, L2 hubs, and serial PTY for all VMs in runtime state."""
    vdir = vm_dir or default_vm_dir()
    rdir = runtime_dir or default_runtime_dir(vdir)
    state = load_runtime_state(rdir)
    entries: List[Dict[str, Any]] = []

    for vm_id, info in state.get("vms", {}).items():
        pid = info.get("pid")
        alive = _is_running(info)
        qmp_status = "stopped"
        serial_pty = info.get("serialPty")
        if alive and info.get("qmpSocket") and Path(info["qmpSocket"]).exists():
            try:
                with QMPClient(info["qmpSocket"], timeout=2.0) as client:
                    st = client.query_status()
                    qmp_status = st.get("status", "running")
                    serial_pty = serial_pty or client.get_serial_pty("serial0")
            except (OSError, QMPError):
                qmp_status = "unreachable"
        elif alive and not info.get("qmpSocket"):
            qmp_status = "running (non-QEMU)"
        entries.append(
            {
                "id": vm_id,
                "label": info.get("label", vm_id),
                "emulator": info.get("emulator", "qemu"),
                "transport": info.get("transport", "ethernet"),
                "pid": pid,
                "alive": alive,
                "qmpStatus": qmp_status,
                "mac": info.get("mac"),
                "vnc": f"127.0.0.1:{info.get('vncPort')}" if info.get("vncPort") else None,
                "topology": info.get("topology"),
                "userNet": info.get("userNet", False),
                "rootlessL2": info.get("rootlessL2", False),
                "socketVmnet": info.get("socketVmnet", False),
                "socketVmnetPath": info.get("socketVmnetPath"),
                "netboot": info.get("netboot", False),
                "l2Interface": info.get("l2Interface"),
                "ltoudpEndpoint": info.get("ltoudpEndpoint"),
                "serialPty": serial_pty,
                "sharedDir": info.get("sharedDir"),
                "qmpSocket": info.get("qmpSocket"),
                "overlayDisk": info.get("overlayDisk"),
            }
        )

    hub_entries: List[Dict[str, Any]] = []
    for seg, hinfo in state.get("hubs", {}).items():
        hpid = hinfo.get("pid")
        hub_entries.append(
            {
                "segment": seg,
                "pid": hpid,
                "alive": _is_running(hinfo),
                "interface": hinfo.get("interface"),
                "port": hinfo.get("port"),
                "pcap": hinfo.get("pcap"),
            }
        )

    return {"runtimeDir": str(rdir), "hubs": hub_entries, "vms": entries}


def lab_down(
    vm_ids: Optional[List[str]] = None,
    *,
    vm_dir: Optional[Path] = None,
    runtime_dir: Optional[Path] = None,
) -> Dict[str, Any]:
    """Gracefully stop running VMs via QMP quit, stop idle L2 hubs, and clean throwaway overlays."""
    vdir = vm_dir or default_vm_dir()
    rdir = runtime_dir or default_runtime_dir(vdir)
    state = load_runtime_state(rdir)
    vms_map = state.get("vms", {})
    hubs_map = state.get("hubs", {})
    targets = vm_ids if vm_ids else list(vms_map.keys())
    stopped: List[str] = []

    for vm_id in targets:
        info = vms_map.get(vm_id)
        if not info:
            continue
        qmp_sock = info.get("qmpSocket")
        if qmp_sock and Path(qmp_sock).exists():
            try:
                with QMPClient(qmp_sock, timeout=3.0) as client:
                    client.quit()
            except (OSError, QMPError):
                pass

        pid = info.get("pid")
        if _is_running(info):
            deadline = time.monotonic() + 4.0
            while time.monotonic() < deadline and _pid_alive(pid):
                time.sleep(0.15)
            if _pid_alive(pid):
                try:
                    os.kill(pid, signal.SIGTERM)
                except PermissionError:
                    subprocess.run(["sudo", "kill", "-TERM", str(pid)], check=False)
                except OSError:
                    pass

        # Remove ONLY throwaway runtime artifacts (never golden base images or ~/macemu/ files)
        for key in ("overlayDisk", "pramCopy", "configFile", "qmpSocket", "pidFile"):
            p_str = info.get(key)
            if p_str:
                p = Path(p_str)
                if p.exists() and str(rdir.resolve()) in str(p.resolve()):
                    try:
                        p.unlink()
                    except PermissionError:
                        subprocess.run(["sudo", "rm", "-f", str(p)], check=False)

        vms_map.pop(vm_id, None)
        stopped.append(vm_id)

    # Stop any L2 hub whose segment no longer has running VMs (or all hubs on full `down`).
    active_segments = {
        info.get("l2Segment")
        for info in vms_map.values()
        if info.get("rootlessL2") and info.get("l2Segment")
    }
    stopped_hubs: List[str] = []
    for seg in list(hubs_map.keys()):
        if vm_ids is None or seg not in active_segments:
            _stop_l2_hub(hubs_map[seg], rdir)
            hubs_map.pop(seg, None)
            stopped_hubs.append(seg)

    save_runtime_state(rdir, state)
    return {"stopped": stopped, "stoppedHubs": stopped_hubs, "runtimeDir": str(rdir)}


def lab_screenshot(
    vm_id: str,
    out_png: Path,
    *,
    vm_dir: Optional[Path] = None,
    runtime_dir: Optional[Path] = None,
) -> Path:
    """Capture a lossless PNG screenshot from a running VM via QMP screendump."""
    vdir = vm_dir or default_vm_dir()
    rdir = runtime_dir or default_runtime_dir(vdir)
    state = load_runtime_state(rdir)
    canonical = get_profile(vm_id).id
    info = state.get("vms", {}).get(canonical)
    if not info or not info.get("qmpSocket"):
        raise RuntimeError(f"VM '{canonical}' is not running (no QMP socket recorded)")

    # QEMU writes the file, and its working folder is the one where `up` was run.
    out_png = out_png.absolute()
    tmp_ppm = out_png.with_suffix(".ppm")
    tmp_ppm.parent.mkdir(parents=True, exist_ok=True)
    try:
        with QMPClient(info["qmpSocket"], timeout=10.0) as client:
            client.screendump(tmp_ppm)
        return ppm_to_png(tmp_ppm, out_png)
    finally:
        if tmp_ppm.exists():
            try:
                tmp_ppm.unlink()
            except PermissionError:
                subprocess.run(["sudo", "rm", "-f", str(tmp_ppm)], check=False)


def lab_input(
    vm_id: str,
    *,
    keys: Optional[List[str]] = None,
    click: Optional[str] = None,
    vm_dir: Optional[Path] = None,
    runtime_dir: Optional[Path] = None,
) -> Dict[str, Any]:
    """Send QMP keyboard or mouse input events to a running Classic Mac VM."""
    vdir = vm_dir or default_vm_dir()
    rdir = runtime_dir or default_runtime_dir(vdir)
    state = load_runtime_state(rdir)
    canonical = get_profile(vm_id).id
    info = state.get("vms", {}).get(canonical)
    if not info or not info.get("qmpSocket"):
        raise RuntimeError(f"VM '{canonical}' is not running (no QMP socket recorded)")

    sent: List[str] = []
    with QMPClient(info["qmpSocket"], timeout=5.0) as client:
        if keys:
            for key in keys:
                client.tap_key(key)
                sent.append(f"key:{key}")
        if click:
            parts = click.split(",")
            if len(parts) != 2:
                raise ValueError("--click expects 'x,y' integer coordinates (0..32767)")
            x, y = int(parts[0].strip()), int(parts[1].strip())
            client.send_mouse_click(x, y)
            sent.append(f"click:{x},{y}")
    return {"vm": canonical, "sent": sent}


def build_exec_argv(
    vm_id: str,
    action: str,
    *,
    payload: Optional[str] = None,
    interface: str = "vmenet0",
    aft_bin: Optional[str] = None,
    vm_dir: Optional[Path] = None,
) -> List[str]:
    """Build `aft ppc send` argv targeting AfterTalkTestAgent on a Classic Mac VM."""
    if action not in TEST_AGENT_ACTIONS:
        valid = ", ".join(sorted(TEST_AGENT_ACTIONS.keys()))
        raise ValueError(f"Unknown AfterTalkTestAgent action '{action}'. Valid actions: {valid}")

    profile = get_profile(vm_id)
    vdir = vm_dir or default_vm_dir()
    manifest = load_manifest(vdir)
    ventry = manifest.get("vms", {}).get(profile.id, {}) if isinstance(manifest, dict) else {}
    computer_name = ventry.get("computerName", profile.computer_name)
    spec = TEST_AGENT_ACTIONS[action]

    aft = aft_bin or str(repo_root_from_here() / ".build" / "debug" / "aft")
    argv = [
        aft,
        "ppc",
        "send",
        "--interface",
        interface,
        computer_name,
        "AfterTalkTestAgent",
        spec["class"],
        spec["event"],
    ]
    if payload:
        argv.extend(["--direct-text", payload])
    return argv


def lab_exec(
    vm_id: str,
    action: str,
    *,
    payload: Optional[str] = None,
    interface: str = "vmenet0",
    aft_bin: Optional[str] = None,
    vm_dir: Optional[Path] = None,
    dry_run: bool = False,
) -> Dict[str, Any]:
    """Invoke an AfterTalkTestAgent Apple Event action on a Classic Mac guest via `aft ppc send`."""
    canonical = get_profile(vm_id).id
    argv = build_exec_argv(
        canonical,
        action,
        payload=payload,
        interface=interface,
        aft_bin=aft_bin,
        vm_dir=vm_dir,
    )
    if dry_run:
        return {"dryRun": True, "vm": canonical, "action": action, "argv": argv, "command": shlex.join(argv)}

    started = time.monotonic()
    proc = subprocess.run(argv, capture_output=True, text=True)
    elapsed_ms = round((time.monotonic() - started) * 1000.0, 2)
    return {
        "dryRun": False,
        "vm": canonical,
        "action": action,
        "argv": argv,
        "returncode": proc.returncode,
        "durationMs": elapsed_ms,
        "stdout": proc.stdout,
        "stderr": proc.stderr,
    }


# What a catalog command has when it can't run by itself: a value to fill in, a Mac or its network, a
# server that waits for clients, a mounted volume, or this very tool.
_NEEDS_LIVE_SETUP = ("<", "...", "vmenet0", " serve ", "aft mcp", "/tmp/afpmount", "aft-vm-lab")

#: Seconds after which a catalog command counts as failed.
COMMAND_TIME_LIMIT = 1800


def runs_by_itself(test: Dict[str, Any]) -> bool:
    command = test.get("command", "")
    return (
        test.get("automation") == "automated"
        and bool(command)
        and not any(part in command for part in _NEEDS_LIVE_SETUP)
    )


def _command_arguments(command: str) -> Tuple[List[str], Dict[str, str]]:
    """The arguments of a catalog command, and the variables that it sets in front, as in `NAME=value aft`.

    No shell reads the command, so `|`, `>` and `$` mean nothing in it. Only `~` at the start of an
    argument stands for the home folder.
    """
    arguments = shlex.split(command)
    variables: Dict[str, str] = {}
    while arguments:
        name, equals, value = arguments[0].partition("=")
        if not equals or not name.isidentifier():
            break
        variables[name] = value
        arguments.pop(0)
    if not arguments:
        raise ValueError("The command names no program.")
    return [os.path.expanduser(argument) for argument in arguments], variables


def _run_command(command: str, root: Path) -> Tuple[int, str, str]:
    """Runs a catalog command, and stops it with everything it started after the time limit."""
    try:
        arguments, variables = _command_arguments(command)
        proc = subprocess.Popen(
            arguments,
            cwd=str(root),
            env={**os.environ, **variables},
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            errors="replace",
            start_new_session=True,
        )
    except (OSError, ValueError) as error:
        return 127, "", f"Could not start the command: {error}"
    try:
        stdout, stderr = proc.communicate(timeout=COMMAND_TIME_LIMIT)
    except BaseException as error:  # Also Ctrl-C, which does not reach another process group by itself.
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        stdout, stderr = proc.communicate()
        if not isinstance(error, subprocess.TimeoutExpired):
            raise
        stderr += f"\nStopped after {COMMAND_TIME_LIMIT} seconds."
    return proc.returncode, stdout, stderr


def lab_run(
    *,
    suite: str = "all",
    test_id: Optional[str] = None,
    vm_ids: Optional[List[str]] = None,
    catalog_path: Optional[Path] = None,
    results_path: Optional[Path] = None,
    history_path: Optional[Path] = None,
    dry_run: bool = False,
    label: Optional[str] = None,
    write_snapshot: bool = False,
) -> Dict[str, Any]:
    """Execute selected catalog tests (or dry-run plan) and persist results.json + history.json."""
    root = repo_root_from_here()
    cpath = catalog_path or (root / "docs" / "test-matrix" / "catalog.json")
    rpath = results_path or (root / "docs" / "test-matrix" / "results.json")
    hpath = history_path or (root / "docs" / "test-matrix" / "history.json")

    catalog = load_catalog(cpath)
    selected_vms = vm_ids if vm_ids is not None else list(PHASE1_VMS)
    host_target = detect_host_target()
    active_targets = [host_target] + selected_vms

    if rpath.is_file():
        results_doc = json.loads(rpath.read_text(encoding="utf-8"))
        fresh = init_results(catalog, repo_root=root)
        for tid, row in fresh["results"].items():
            existing_row = results_doc.setdefault("results", {}).setdefault(tid, row)
            for col_id, col_val in row.items():
                existing_row.setdefault(col_id, col_val)
    else:
        results_doc = init_results(catalog, repo_root=root)

    sha, branch = detect_git_info(root)
    results_doc["runId"] = make_run_id("dry-run" if dry_run else suite)
    results_doc["timestamp"] = utc_now_iso()
    results_doc["gitSha"] = sha
    results_doc["gitBranch"] = branch
    results_doc["label"] = label or (
        f"Dry-run ({suite}: {', '.join(selected_vms)})"
        if dry_run
        else f"Suite run ({suite}: {', '.join(selected_vms)})"
    )

    area_ids = {a["id"] for a in catalog["areas"]}
    if suite != "all" and suite not in area_ids:
        raise ValueError(f"Unknown suite '{suite}'. Valid suites: all, {', '.join(sorted(area_ids))}")

    selected_tests = []
    for test in catalog["tests"]:
        if suite != "all" and test["area"] != suite:
            continue
        if test_id and test["id"] != test_id:
            continue
        selected_tests.append(test)
    if not selected_tests:
        raise ValueError(f"The suite '{suite}' has no test" + (f" with the ID '{test_id}'." if test_id else "."))

    executed: List[Dict[str, Any]] = []
    for test in selected_tests:
        tid = test["id"]
        is_planned = test.get("defaultStatus") == "planned"
        for target in active_targets:
            if target not in test["targets"]:
                continue
            if is_planned:
                executed.append({"testId": tid, "target": target, "status": "planned"})
                continue

            if dry_run:
                executed.append(
                    {
                        "testId": tid,
                        "target": target,
                        "status": results_doc["results"][tid][target]["status"],
                        "command": test.get("command", ""),
                    }
                )
                continue

            if target == host_target and runs_by_itself(test):
                cmd = test["command"]
                started = time.monotonic()
                returncode, stdout, stderr = _run_command(cmd, root)
                elapsed_ms = round((time.monotonic() - started) * 1000.0, 2)
                status = "pass" if returncode == 0 else "fail"
                update_cell(
                    results_doc,
                    tid,
                    target,
                    status=status,
                    duration_ms=elapsed_ms,
                    command=cmd,
                    stdout=stdout[-8000:],
                    stderr=stderr[-8000:],
                )
                executed.append({"testId": tid, "target": target, "status": status, "durationMs": elapsed_ms})
            else:
                # The cell may hold the result of a live run, so it stays as it is.
                executed.append({"testId": tid, "target": target, "status": "skip"})

    recompute_summary(catalog, results_doc)
    save_results_and_history(
        catalog,
        results_doc,
        rpath,
        hpath,
        write_snapshot=write_snapshot,
    )

    return {
        "dryRun": dry_run,
        "suite": suite,
        "targets": active_targets,
        "selectedTests": len(selected_tests),
        "processedCells": len(executed),
        "resultsPath": str(rpath),
        "historyPath": str(hpath),
        "summary": results_doc["summary"],
        "executed": executed,
    }
