"""Multi-VM QEMU lab lifecycle orchestrator, guest RPC wrapper, and test runner."""

from __future__ import annotations

import json
import os
import shlex
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, Dict, List, Optional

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
    PHASE1_VMS,
    build_overlay_argv,
    build_qemu_argv,
    default_macemu_dir,
    default_runtime_dir,
    default_vm_dir,
    detect_backing_format,
    get_profile,
    load_manifest,
    needs_sudo_for_network,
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


def plan_vm_launch(
    vm_ids: List[str],
    *,
    vm_dir: Optional[Path] = None,
    macemu_dir: Optional[Path] = None,
    runtime_dir: Optional[Path] = None,
    topology: str = "shared",
    user_net: bool = False,
    cold_boot: bool = False,
    headed: bool = False,
    host_platform: Optional[str] = None,
) -> List[Dict[str, Any]]:
    """Build complete launch plan (CoW overlay, PRAM copy, ClassicVirtIO, QEMU argv) for each VM."""
    vdir = vm_dir or default_vm_dir()
    mdir = macemu_dir or default_macemu_dir()
    rdir = runtime_dir or default_runtime_dir(vdir)
    manifest = load_manifest(vdir, macemu_dir=mdir)
    manifest_vms = manifest.get("vms", {}) if isinstance(manifest, dict) else {}
    requires_sudo = needs_sudo_for_network(
        topology=topology,
        user_net=user_net,
        host_platform=host_platform,
    )

    plans: List[Dict[str, Any]] = []
    for vm_id in vm_ids:
        profile = get_profile(vm_id)
        ventry = manifest_vms.get(profile.id, {})

        base_disk = Path(ventry.get("disk", vdir / profile.id / "disk.qcow2"))
        rom_str = ventry.get("rom")
        rom_path = Path(rom_str) if (profile.needs_rom and rom_str) else (vdir / profile.id / "quadra.rom" if profile.needs_rom else None)
        pram_str = ventry.get("pram")
        base_pram = Path(pram_str) if (profile.needs_pram and pram_str) else None
        declrom_str = ventry.get("declrom")
        declrom_path = Path(declrom_str) if declrom_str else None
        shared_str = ventry.get("sharedDir")
        shared_dir = Path(shared_str) if shared_str else None

        vm_run_dir = rdir / profile.id
        overlay_disk = vm_run_dir / f"{profile.id}-overlay.qcow2"
        pram_copy = vm_run_dir / f"{profile.id}-pram.img" if profile.needs_pram else None
        qmp_socket = vm_run_dir / f"{profile.id}.qmp"
        pid_file = vm_run_dir / f"{profile.id}.pid"
        log_file = vm_run_dir / f"{profile.id}.log"

        # Always use an isolated throwaway shared folder under vm_run_dir when ClassicVirtIO
        # declrom is present so golden ~/macemu/*/shared folders are NEVER mutated by guest VMs.
        if declrom_path is not None:
            shared_dir = vm_run_dir / "shared"

        backing_fmt = detect_backing_format(base_disk)
        overlay_argv = build_overlay_argv(base_disk, overlay_disk, backing_format=backing_fmt)
        # Throwaway `-b` CoW overlays start with an empty snapshot table, so `-loadvm`
        # is never passed unless an overlay with that snapshot is explicitly present.
        qemu_argv = build_qemu_argv(
            profile,
            overlay_disk=overlay_disk,
            qmp_socket=qmp_socket,
            pid_file=pid_file,
            base_disk=base_disk,
            topology=topology,
            user_net=user_net,
            rom_path=rom_path,
            pram_copy=pram_copy,
            declrom_path=declrom_path,
            shared_dir=shared_dir,
            cold_boot=cold_boot,
            has_overlay_snapshot=False,
            headed=headed,
            enable_serial_pty=True,
            host_platform=host_platform,
        )
        launch_argv = ["sudo", *qemu_argv] if requires_sudo else list(qemu_argv)

        plans.append(
            {
                "id": profile.id,
                "label": profile.label,
                "phase": profile.phase,
                "arch": profile.arch,
                "mac": profile.mac,
                "vncDisplay": profile.vnc_display,
                "vncPort": profile.vnc_port,
                "topology": topology,
                "userNet": user_net,
                "needsSudo": requires_sudo,
                "zoneSegment": profile.zone_segment,
                "coldBoot": cold_boot or backing_fmt != "qcow2",
                "backingFormat": backing_fmt,
                "source": ventry.get("source", "missing"),
                "baseDisk": str(base_disk),
                "overlayDisk": str(overlay_disk),
                "rom": str(rom_path) if rom_path else None,
                "basePram": str(base_pram) if base_pram else None,
                "pramCopy": str(pram_copy) if pram_copy else None,
                "declrom": str(declrom_path) if declrom_path else None,
                "sharedDir": str(shared_dir) if shared_dir else None,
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


def lab_up(
    vm_ids: List[str],
    *,
    vm_dir: Optional[Path] = None,
    macemu_dir: Optional[Path] = None,
    runtime_dir: Optional[Path] = None,
    topology: str = "shared",
    user_net: bool = False,
    cold_boot: bool = False,
    headed: bool = False,
    dry_run: bool = False,
    host_platform: Optional[str] = None,
) -> Dict[str, Any]:
    """Prepare CoW overlays and boot all requested Classic Mac VMs concurrently."""
    vdir = vm_dir or default_vm_dir()
    mdir = macemu_dir or default_macemu_dir()
    rdir = runtime_dir or default_runtime_dir(vdir)
    plans = plan_vm_launch(
        vm_ids,
        vm_dir=vdir,
        macemu_dir=mdir,
        runtime_dir=rdir,
        topology=topology,
        user_net=user_net,
        cold_boot=cold_boot,
        headed=headed,
        host_platform=host_platform,
    )

    if dry_run:
        return {
            "dryRun": True,
            "topology": topology,
            "userNet": user_net,
            "vmDir": str(vdir),
            "macemuDir": str(mdir),
            "runtimeDir": str(rdir),
            "plans": plans,
        }

    # Verify prerequisites before launching any VM so partial boots don't happen
    missing: List[str] = []
    for plan in plans:
        if not Path(plan["baseDisk"]).is_file():
            missing.append(f"{plan['id']}: missing golden disk {plan['baseDisk']}")
        if plan["rom"] and not Path(plan["rom"]).is_file():
            missing.append(f"{plan['id']}: missing ROM {plan['rom']}")
        if plan["declrom"] and not Path(plan["declrom"]).is_file():
            missing.append(f"{plan['id']}: missing ClassicVirtIO declrom {plan['declrom']}")
        qemu_bin = plan["qemuArgv"][0]
        if shutil.which(qemu_bin) is None:
            missing.append(f"{plan['id']}: {qemu_bin} not found in PATH")
    if shutil.which("qemu-img") is None:
        missing.append("qemu-img not found in PATH")
    if missing:
        raise RuntimeError("Cannot start VM lab:\n  - " + "\n  - ".join(missing))

    any_sudo = any(plan["needsSudo"] for plan in plans) and os.geteuid() != 0
    if any_sudo:
        # Refresh sudo credential timestamp once up front before spawning concurrent VMs
        subprocess.run(["sudo", "-v"], check=True)

    state = load_runtime_state(rdir)
    launched: List[Dict[str, Any]] = []

    for plan in plans:
        vm_id = plan["id"]
        vm_run_dir = Path(plan["overlayDisk"]).parent
        vm_run_dir.mkdir(parents=True, exist_ok=True)
        if plan["sharedDir"]:
            Path(plan["sharedDir"]).mkdir(parents=True, exist_ok=True)

        # Clean stale overlay/socket from any prior crashed run
        for stale in (plan["overlayDisk"], plan["qmpSocket"], plan["pidFile"]):
            p = Path(stale)
            if p.exists():
                try:
                    p.unlink()
                except PermissionError:
                    subprocess.run(["sudo", "rm", "-f", str(p)], check=False)

        # Create throwaway CoW overlay backed by immutable golden image
        subprocess.run(plan["overlayArgv"], check=True, capture_output=True, text=True)

        # Copy PRAM (or create zeroed 256-byte PRAM if golden PRAM absent)
        if plan["pramCopy"]:
            pram_dst = Path(plan["pramCopy"])
            if plan["basePram"] and Path(plan["basePram"]).is_file():
                shutil.copy2(plan["basePram"], pram_dst)
            else:
                pram_dst.write_bytes(bytes(256))

        use_sudo = bool(plan["needsSudo"]) and os.geteuid() != 0
        cmd = ["sudo", *plan["qemuArgv"]] if use_sudo else plan["qemuArgv"]

        log_fh = open(plan["logFile"], "wb")
        proc = subprocess.Popen(
            cmd,
            stdout=log_fh,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        log_fh.close()

        serial_pty: Optional[str] = None
        qmp_sock = Path(plan["qmpSocket"])
        pid_file = Path(plan["pidFile"])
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
        launched.append(vm_state)

    save_runtime_state(rdir, state)
    return {
        "dryRun": False,
        "topology": topology,
        "userNet": user_net,
        "runtimeDir": str(rdir),
        "vms": launched,
    }


def lab_status(
    *,
    vm_dir: Optional[Path] = None,
    runtime_dir: Optional[Path] = None,
) -> Dict[str, Any]:
    """Inspect live PID, QMP status, VNC port, and serial PTY for all VMs in runtime state."""
    vdir = vm_dir or default_vm_dir()
    rdir = runtime_dir or default_runtime_dir(vdir)
    state = load_runtime_state(rdir)
    entries: List[Dict[str, Any]] = []

    for vm_id, info in state.get("vms", {}).items():
        pid = info.get("pid")
        alive = _pid_alive(pid)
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
        entries.append(
            {
                "id": vm_id,
                "label": info.get("label", vm_id),
                "pid": pid,
                "alive": alive,
                "qmpStatus": qmp_status,
                "mac": info.get("mac"),
                "vnc": f"127.0.0.1:{info.get('vncPort')}",
                "topology": info.get("topology"),
                "userNet": info.get("userNet", False),
                "serialPty": serial_pty,
                "sharedDir": info.get("sharedDir"),
                "qmpSocket": info.get("qmpSocket"),
                "overlayDisk": info.get("overlayDisk"),
            }
        )
    return {"runtimeDir": str(rdir), "vms": entries}


def lab_down(
    vm_ids: Optional[List[str]] = None,
    *,
    vm_dir: Optional[Path] = None,
    runtime_dir: Optional[Path] = None,
) -> Dict[str, Any]:
    """Gracefully stop running VMs via QMP quit and clean up throwaway overlays."""
    vdir = vm_dir or default_vm_dir()
    rdir = runtime_dir or default_runtime_dir(vdir)
    state = load_runtime_state(rdir)
    vms_map = state.get("vms", {})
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
        if _pid_alive(pid):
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
        for key in ("overlayDisk", "pramCopy", "qmpSocket", "pidFile"):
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

    save_runtime_state(rdir, state)
    return {"stopped": stopped, "runtimeDir": str(rdir)}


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
        argv.extend(["--direct", payload])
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

            if target == host_target and test.get("automation") == "automated" and test.get("command"):
                cmd = test["command"]
                started = time.monotonic()
                proc = subprocess.run(cmd, shell=True, cwd=str(root), capture_output=True, text=True)
                elapsed_ms = round((time.monotonic() - started) * 1000.0, 2)
                status = "pass" if proc.returncode == 0 else "fail"
                update_cell(
                    results_doc,
                    tid,
                    target,
                    status=status,
                    duration_ms=elapsed_ms,
                    command=cmd,
                    stdout=proc.stdout[-8000:],
                    stderr=proc.stderr[-8000:],
                )
                executed.append({"testId": tid, "target": target, "status": status, "durationMs": elapsed_ms})
            else:
                update_cell(
                    results_doc,
                    tid,
                    target,
                    status="skip",
                    command=test.get("command", ""),
                    notes="Skipped: requires live Classic Mac VM session (`aft-vm-lab up`).",
                )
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
