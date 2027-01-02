"""Unit tests for AfterTalk's test matrix catalog, results store, QMP client, and VM lab CLI."""

from __future__ import annotations

import json
import os
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

VM_LAB_DIR = Path(__file__).resolve().parent
REPO_ROOT = VM_LAB_DIR.parents[1]
CATALOG_PATH = REPO_ROOT / "docs" / "test-matrix" / "catalog.json"
CLI_PATH = VM_LAB_DIR / "aft-vm-lab"

if str(VM_LAB_DIR) not in sys.path:
    sys.path.insert(0, str(VM_LAB_DIR))

from l2_hub import (  # noqa: E402
    DEREGISTRATION_MAGIC,
    L2Hub,
    PCAP_GLOBAL_HEADER,
    REGISTRATION_MAGIC,
)
from qmp import QMPClient, QMPError, ppm_bytes_to_png_bytes, ppm_to_png  # noqa: E402
from results_store import (  # noqa: E402
    detect_git_info,
    detect_host_target,
    import_swift_test_log,
    init_results,
    load_catalog,
    parse_swift_test_log,
    save_results_and_history,
    swift_test_log_is_complete,
    validate_catalog,
    validate_results,
)
from runner import (  # noqa: E402
    _command_arguments,
    _run_command,
    build_exec_argv,
    lab_down,
    lab_run,
    lab_screenshot,
    lab_status,
    lab_up,
    save_runtime_state,
)
from vm_profiles import (  # noqa: E402
    PROFILES,
    build_disk_clone_argv,
    build_emulator_argv,
    build_gsport_config,
    build_qemu_argv,
    build_snow_workspace,
    init_vm_dir,
    parse_vm_list,
    provisioning_recipe,
)


class CatalogSchemaTests(unittest.TestCase):
    def test_catalog_schema_and_exhaustive_coverage(self) -> None:
        catalog = load_catalog(CATALOG_PATH)
        validate_catalog(catalog)

        target_ids = [t["id"] for t in catalog["targets"]]
        self.assertEqual(
            target_ids,
            [
                "host-macos",
                "host-linux",
                "sys608",
                "sys755",
                "sys761",
                "macos81",
                "macos922",
                "aux311",
                "macosx104",
                "a2gs",
                "wasm",
            ],
        )

        # All 17 subsystems numbered 1..17
        self.assertEqual(len(catalog["areas"]), 17)
        self.assertEqual([a["number"] for a in catalog["areas"]], list(range(1, 18)))

        # Exhaustive test count (125 cases across 17 subsystems)
        self.assertGreaterEqual(len(catalog["tests"]), 120)
        self.assertLessEqual(len(catalog["tests"]), 160)

        # Key features (legacy + newly shipped) explicitly present
        test_ids = {t["id"] for t in catalog["tests"]}
        for expected_id in (
            "AT-001", "AFPC-012", "AFPS-009", "AFPS-010", "AFPS-011", "AFPS-012", "AFPS-013",
            "PRT-005", "RTR-006", "MIP-001", "TIM-001", "PPC-004", "PPC-007", "PPC-008",
            "NBT-004", "ARP-002", "PPP-001", "GUI-007", "GUI-008",
            "ANA-001", "ANA-004", "ANA-005", "ANA-006", "ANA-007",
            "TB2-001", "TB2-002", "TB2-003", "TB2-004", "TB2-005",
            "FUT-001",
        ):
            self.assertIn(expected_id, test_ids, f"Missing expected test case {expected_id}")

        # AfterTalkMCP (#94 / #129) is now implemented and tested
        fut = next(t for t in catalog["tests"] if t["id"] == "FUT-001")
        self.assertEqual(fut["defaultStatus"], "untested")
        self.assertIn("#94", fut["refs"])

        # Phase 1 m68k targets (sys755, sys761, macos81) are represented broadly
        for col in ("sys755", "sys761", "macos81"):
            count = len([t for t in catalog["tests"] if col in t["targets"]])
            self.assertGreaterEqual(count, 40, f"Expected broad coverage for {col}")

        # New Phase 3 / Stretch OS targets have accurate applicability
        self.assertGreaterEqual(len([t for t in catalog["tests"] if "sys608" in t["targets"]]), 20)
        self.assertGreaterEqual(len([t for t in catalog["tests"] if "macosx104" in t["targets"]]), 50)
        self.assertGreaterEqual(len([t for t in catalog["tests"] if "a2gs" in t["targets"]]), 12)


class ResultsStoreTests(unittest.TestCase):
    def setUp(self) -> None:
        self.catalog = load_catalog(CATALOG_PATH)

    def test_init_results_and_save_history(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            results_path = tmp_path / "results.json"
            history_path = tmp_path / "history.json"

            doc = init_results(self.catalog, repo_root=REPO_ROOT, run_id="test-baseline")
            validate_results(self.catalog, doc)

            self.assertEqual(doc["results"]["PKG-001"]["wasm"]["status"], "untested")
            self.assertEqual(doc["results"]["PKG-001"]["sys755"]["status"], "na")
            self.assertEqual(doc["results"]["PKG-001"]["sys761"]["status"], "na")
            self.assertEqual(doc["results"]["FUT-001"]["host-macos"]["status"], "untested")
            self.assertEqual(doc["results"]["FUT-001"]["wasm"]["status"], "na")
            self.assertEqual(doc["summary"]["counts"]["pass"], 0)
            self.assertEqual(doc["summary"]["counts"]["fail"], 0)
            self.assertGreater(doc["summary"]["counts"]["untested"], 200)

            save_results_and_history(self.catalog, doc, results_path, history_path, write_snapshot=True)
            self.assertTrue(results_path.is_file())
            self.assertTrue(history_path.is_file())
            self.assertTrue((tmp_path / "runs" / "test-baseline.json").is_file())

            history = json.loads(history_path.read_text(encoding="utf-8"))
            self.assertEqual(len(history["runs"]), 1)
            self.assertEqual(history["runs"][0]["runId"], "test-baseline")
            self.assertEqual(history["runs"][0]["resultsFile"], "runs/test-baseline.json")

    def test_failed_swift_testing_tests_are_imported_as_failed(self) -> None:
        # As Swift 6.4.4 prints it.
        log = "\n".join([
            "◇ Suite \"StuffItTests\" started.",
            "✔ Test \"good\" passed after 0.001 seconds.",
            "✔ Test \"many\" with 3 test cases passed after 0.002 seconds.",
            "✘ Test \"bad\" recorded an issue at a.swift:3:25: Expectation failed: 1 == 2",
            "✘ Test \"bad\" failed after 0.001 seconds with 1 issue.",
            "✘ Test worse(n:) with 1 test case failed after 0.001 seconds with 2 issues (including 1 known issue).",
            "✘ Suite \"StuffItTests\" failed after 0.001 seconds with 3 issues.",
        ])
        suite = parse_swift_test_log(log)["StuffItTests"]
        self.assertEqual((suite["passed"], suite["failed"]), (2, 2))
        doc = init_results(self.catalog, repo_root=REPO_ROOT, run_id="swift-import-test")
        import_swift_test_log(self.catalog, doc, log, target_id="host-macos")
        self.assertEqual(doc["results"]["ARC-004"]["host-macos"]["status"], "fail")

    def test_suites_that_run_at_the_same_time_keep_their_own_result(self) -> None:
        parsed = parse_swift_test_log("\n".join([
            "◇ Suite \"StuffItTests\" started.",
            "◇ Suite \"TimeServerTests\" started.",
            "✘ Test \"bad\" failed after 0.001 seconds with 1 issue.",
            "✘ Suite \"StuffItTests\" failed after 0.002 seconds with 1 issue.",
            "✔ Suite \"TimeServerTests\" passed after 0.003 seconds.",
        ]))
        self.assertEqual(parsed["StuffItTests"]["failed"], 1)
        self.assertEqual(parsed["TimeServerTests"]["failed"], 0)

    def test_run_keeps_live_results_and_reports_failures(self) -> None:
        host = detect_host_target()
        catalog = json.loads(CATALOG_PATH.read_text(encoding="utf-8"))
        commands = {"AT-004": "aft talk ping --interface vmenet0 <vm-name>", "ARC-003": "exit 3", "ARC-004": "cat"}
        for test in catalog["tests"]:
            if test["id"] in commands:
                test["command"] = commands[test["id"]]
                test["automation"] = "automated"
        with tempfile.TemporaryDirectory() as tmp:
            paths = {name: Path(tmp) / f"{name}.json" for name in ("catalog", "results", "history")}
            paths["catalog"].write_text(json.dumps(catalog), encoding="utf-8")
            doc = init_results(catalog, repo_root=REPO_ROOT, run_id="live")
            doc["results"]["AT-004"][host].update(status="pass", notes="Seen live")
            paths["results"].write_text(json.dumps(doc), encoding="utf-8")

            def run(test_id: str) -> int:
                options = [arg for name, path in paths.items() for arg in (f"--{name}", str(path))]
                return subprocess.run(
                    [sys.executable, str(CLI_PATH), "run", "--test", test_id, *options], capture_output=True
                ).returncode

            self.assertEqual(run("AT-004"), 0)
            self.assertEqual(run("ARC-003"), 1)
            self.assertEqual(run("ARC-004"), 0, "a program that reads its input gets none")
            results = json.loads(paths["results"].read_text(encoding="utf-8"))["results"]
            self.assertEqual(results["AT-004"][host]["status"], "pass")
            self.assertEqual(results["AT-004"][host]["notes"], "Seen live")
            self.assertEqual(results["ARC-003"][host]["status"], "fail")

    def test_what_a_crash_left_unfinished_is_a_failure(self) -> None:
        log = "\n".join([
            "◇ Test run started.",
            "◇ Suite \"TashTalk Tests\" started.",
            "◇ Suite \"StuffItTests\" started.",
            "✔ Test \"One\" passed after 0.001 seconds.",
            "✔ Suite \"StuffItTests\" passed after 0.002 seconds.",
            "Test Case '-[AppleTalkCoreTests.AEPTests testEchoTimeout]' started.",
            "error: Exited with unexpected signal code 5",
        ])
        suites = parse_swift_test_log(log)
        self.assertEqual(suites["TashTalk Tests"]["failed"], 1)
        self.assertEqual(suites["AEPTests"]["failed"], 1)
        self.assertEqual(suites["StuffItTests"]["failed"], 0)
        self.assertFalse(swift_test_log_is_complete(log))

        doc = init_results(self.catalog, repo_root=REPO_ROOT, run_id="swift-crash-test")
        import_swift_test_log(self.catalog, doc, log, target_id="host-macos")
        self.assertEqual(doc["results"]["TR-004"]["host-macos"]["status"], "fail")

    def test_a_log_is_complete_only_with_the_end_of_every_run(self) -> None:
        end = "✔ Test run with 1 test in 1 suite passed after 0.001 seconds."
        self.assertTrue(swift_test_log_is_complete(f"◇ Test run started.\n{end}"))
        self.assertFalse(swift_test_log_is_complete(f"◇ Test run started.\n{end}\n◇ Test run started."))
        self.assertFalse(swift_test_log_is_complete("error: fatalError"))

    def test_importing_a_log_records_the_current_commit_and_reports_a_crash(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            log, results = Path(folder, "log"), Path(folder, "results.json")

            def run() -> int:
                return subprocess.run([
                    sys.executable, str(CLI_PATH), "import-swift-test", str(log),
                    "--results", str(results), "--history", str(Path(folder, "history.json")),
                ], capture_output=True).returncode

            log.write_text("error: fatalError\n")
            self.assertEqual(run(), 1)
            self.assertFalse(results.exists())

            suite = "◇ Test run started.\n◇ Suite \"StuffItTests\" started.\n"
            log.write_text(suite)
            self.assertEqual(run(), 1)
            doc = json.loads(results.read_text())
            doc.update(gitSha="old", timestamp="old")
            results.write_text(json.dumps(doc))

            log.write_text(
                suite + "✔ Suite \"StuffItTests\" passed after 0.002 seconds.\n"
                "✔ Test run with 1 test in 1 suite passed after 0.002 seconds.\n"
            )
            self.assertEqual(run(), 0)
            doc = json.loads(results.read_text())
            self.assertEqual(doc["gitSha"], detect_git_info(REPO_ROOT)[0])
            self.assertNotEqual(doc["timestamp"], "old")

    def test_parse_and_import_swift_test_log(self) -> None:
        sample_log = "\n".join([
            "Test Suite 'All tests' started at 2026-12-26 00:00:00.000.",
            "Test Case '-[AppleTalkCoreTests.AEPTests testEchoRoundTrip]' passed (0.015 seconds).",
            "Test Case '-[AppleTalkCoreTests.AEPTests testEchoTimeout]' passed (0.025 seconds).",
            "Test Case '-[ARAPServerTests.MNP4FramingTests testSOHESCSTX]' failed (0.008 seconds).",
            "Test Case 'TimeServerTests.testLocalEpoch' passed (0.004 seconds).",
            "◇ Suite \"StuffItTests\" started.",
            "✔ Test \"Method 13 ROM table\" passed after 0.012 seconds.",
            "✔ Test \"Method 15 Arsenic\" passed after 0.019 seconds.",
            "✔ Suite \"StuffItTests\" passed after 0.032 seconds.",
        ])

        parsed = parse_swift_test_log(sample_log)
        self.assertIn("AEPTests", parsed)
        self.assertEqual(parsed["AEPTests"]["passed"], 2)
        self.assertEqual(parsed["MNP4FramingTests"]["failed"], 1)
        self.assertEqual(parsed["TimeServerTests"]["passed"], 1)
        self.assertEqual(parsed["StuffItTests"]["passed"], 2)

        doc = init_results(self.catalog, repo_root=REPO_ROOT, run_id="swift-import-test")
        summary = import_swift_test_log(self.catalog, doc, sample_log, target_id="host-macos")

        self.assertEqual(summary["target"], "host-macos")
        self.assertIn("AT-004", summary["updatedTests"])
        self.assertIn("ARP-002", summary["updatedTests"])
        self.assertIn("TIM-001", summary["updatedTests"])
        self.assertIn("ARC-004", summary["updatedTests"])

        self.assertEqual(doc["results"]["AT-004"]["host-macos"]["status"], "pass")
        self.assertAlmostEqual(doc["results"]["AT-004"]["host-macos"]["durationMs"], 40.0)
        self.assertEqual(doc["results"]["ARP-002"]["host-macos"]["status"], "fail")
        self.assertIn("testSOHESCSTX", doc["results"]["ARP-002"]["host-macos"]["stderr"])
        self.assertEqual(doc["results"]["TIM-001"]["host-macos"]["status"], "pass")
        self.assertEqual(doc["results"]["ARC-004"]["host-macos"]["status"], "pass")
        self.assertEqual(doc["results"]["AT-004"]["sys755"]["status"], "untested")
        self.assertEqual(doc["results"]["AT-004"]["sys761"]["status"], "untested")
        self.assertGreater(doc["summary"]["counts"]["pass"], 0)
        self.assertEqual(doc["summary"]["counts"]["fail"], 1)


class MockQMPServer:
    """Minimal local Unix-socket QMP server for deterministic unit testing."""

    def __init__(self, sock_path: Path) -> None:
        self.sock_path = sock_path
        self.received: list[dict] = []
        self._stop = threading.Event()
        self._sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self._sock.bind(str(sock_path))
        self._sock.listen(5)
        self._sock.settimeout(0.2)
        self._thread = threading.Thread(target=self._serve, daemon=True)

    def start(self) -> None:
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()
        self._thread.join(timeout=2.0)
        self._sock.close()

    def _serve(self) -> None:
        while not self._stop.is_set():
            try:
                conn, _ = self._sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            with conn:
                conn.sendall(
                    b'{"QMP": {"version": {"qemu": {"major": 9, "minor": 1, "micro": 0}}, "capabilities": []}}\r\n'
                )
                buf = b""
                while not self._stop.is_set():
                    data = conn.recv(4096)
                    if not data:
                        break
                    buf += data
                    while b"\n" in buf:
                        line, buf = buf.split(b"\n", 1)
                        if not line.strip():
                            continue
                        req = json.loads(line.decode("utf-8"))
                        self.received.append(req)
                        cmd = req.get("execute")
                        args = req.get("arguments", {})

                        if cmd == "qmp_capabilities":
                            conn.sendall(b'{"return": {}}\r\n')
                        elif cmd == "query-status":
                            conn.sendall(b'{"event": "RESUME", "timestamp": {"seconds": 1, "microseconds": 0}}\r\n')
                            conn.sendall(b'{"return": {"running": true, "singlestep": false, "status": "running"}}\r\n')
                        elif cmd == "query-chardev":
                            conn.sendall(
                                b'{"return": [{"label": "serial0", "filename": "pty:/dev/ttys042"}]}\r\n'
                            )
                        elif cmd == "screendump":
                            ppm_file = Path(args["filename"])
                            ppm_bytes = b"P6\n2 2\n255\n" + bytes([255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255])
                            ppm_file.write_bytes(ppm_bytes)
                            conn.sendall(b'{"return": {}}\r\n')
                        elif cmd == "input-send-event":
                            conn.sendall(b'{"return": {}}\r\n')
                        elif cmd == "fail-me":
                            conn.sendall(b'{"error": {"class": "GenericError", "desc": "simulated failure"}}\r\n')
                        else:
                            conn.sendall(b'{"return": {}}\r\n')


class QMPClientTests(unittest.TestCase):
    def test_qmp_protocol_and_ppm_to_png(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            sock_path = tmp_path / "test.qmp"
            server = MockQMPServer(sock_path)
            server.start()
            try:
                with QMPClient(sock_path, timeout=3.0) as client:
                    st = client.query_status()
                    self.assertTrue(st["running"])
                    self.assertEqual(len(client.events), 1)
                    self.assertEqual(client.events[0]["event"], "RESUME")

                    pty = client.get_serial_pty("serial0")
                    self.assertEqual(pty, "/dev/ttys042")

                    ppm_path = tmp_path / "frame.ppm"
                    png_path = tmp_path / "frame.png"
                    client.screendump(ppm_path)
                    ppm_to_png(ppm_path, png_path)

                    png_bytes = png_path.read_bytes()
                    self.assertTrue(png_bytes.startswith(b"\x89PNG\r\n\x1a\n"))
                    ihdr_len, ihdr_type, width, height = struct.unpack(">I4sII", png_bytes[8:24])
                    self.assertEqual(ihdr_len, 13)
                    self.assertEqual(ihdr_type, b"IHDR")
                    self.assertEqual((width, height), (2, 2))

                    client.tap_key("ret")
                    client.send_mouse_click(12000, 16000)

                    with self.assertRaises(QMPError):
                        client.execute("fail-me")
            finally:
                server.stop()

    def test_ppm_with_comments_converts_to_png(self) -> None:
        ppm = b"P6\n# QEMU screendump\n1 1\n255\n\x10\x20\x30"
        png = ppm_bytes_to_png_bytes(ppm)
        self.assertTrue(png.startswith(b"\x89PNG\r\n\x1a\n"))


def _populate_mock_macemu(macemu_dir: Path) -> None:
    """Create a synthetic ~/macemu directory mirroring macos755, macos761, and macos81."""
    populated_pram = b"\x00\x00OH" + (b"\x00" * 252)
    zero_pram = b"\x00" * 256
    specs = [
        ("macos755", "MacOS7.5.5.img", "pram-32bit.img", zero_pram),
        ("macos761", "MacOS7.6.1.hda", "pram-24bit.img", zero_pram),
        ("macos81", "MacOS8.1.img", "pram-24bit.img", populated_pram),
    ]
    for sub, disk, pram, color_pram in specs:
        d = macemu_dir / sub
        (d / "shared").mkdir(parents=True, exist_ok=True)
        (d / disk).write_bytes(b"\x00" * 16)
        (d / pram).write_bytes(populated_pram)
        (d / "pram-color.img").write_bytes(color_pram)
        (d / "quadra.rom").write_bytes(b"\x00" * 16)
        (d / "declrom").write_bytes(b"\x00" * 16)


class VMLabDryRunTests(unittest.TestCase):
    def test_vm_profile_presets_and_apple_oui_macs(self) -> None:
        self.assertEqual(parse_vm_list("phase1"), ["sys755", "sys761", "macos81"])
        self.assertEqual(parse_vm_list("macos755,macos761"), ["sys755", "sys761"])
        self.assertEqual(parse_vm_list("phase2"), ["macos922"])
        self.assertEqual(parse_vm_list("phase3"), ["sys608", "macosx104", "a2gs"])
        self.assertEqual(parse_vm_list("qemu"), ["sys755", "sys761", "macos81", "macos922", "macosx104"])
        self.assertEqual(parse_vm_list("ltoudp"), ["sys608", "a2gs"])
        self.assertEqual(
            parse_vm_list("all"),
            ["sys608", "sys755", "sys761", "macos81", "macos922", "macosx104", "a2gs"],
        )
        self.assertEqual(parse_vm_list("6.0.8,tiger,iigs"), ["sys608", "macosx104", "a2gs"])

        self.assertEqual(PROFILES["sys608"].mac, "08:00:07:12:34:68")
        self.assertEqual(PROFILES["sys755"].mac, "08:00:07:12:34:75")
        self.assertEqual(PROFILES["sys761"].mac, "08:00:07:12:34:76")
        self.assertEqual(PROFILES["macos81"].mac, "08:00:07:12:34:81")
        self.assertEqual(PROFILES["macos922"].mac, "08:00:07:12:34:92")
        self.assertEqual(PROFILES["macosx104"].mac, "08:00:07:12:34:a4")
        self.assertEqual(PROFILES["a2gs"].mac, "08:00:07:12:34:a2")

        # Classic Mac OS Users & Groups / Sharing Setup enforces an 8-character password limit.
        for vm_id, profile in PROFILES.items():
            self.assertLessEqual(
                len(profile.default_password),
                8,
                f"VM profile '{vm_id}' default_password exceeds Classic Mac 8-char limit",
            )
            self.assertEqual(profile.default_password, "afttest1")

    def test_macemu_auto_discovery_and_q800_boot_flags(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            vm_dir = Path(tmp) / "vms"
            macemu_dir = Path(tmp) / "macemu"
            runtime_dir = Path(tmp) / "runtime"
            _populate_mock_macemu(macemu_dir)

            manifest_path, readiness = init_vm_dir(vm_dir, macemu_dir=macemu_dir)
            self.assertTrue(manifest_path.is_file())
            for vm_id in ("sys755", "sys761", "macos81"):
                self.assertTrue(readiness[vm_id]["ready"])
                self.assertTrue(readiness[vm_id]["declrom"])
                self.assertEqual(readiness[vm_id]["source"], "macemu")
            self.assertFalse(readiness["macos922"]["ready"])

            # Shared vmnet topology on macOS matching ~/macemu/*/boot.sh
            plan_shared = lab_up(
                ["sys755", "sys761", "macos81"],
                vm_dir=vm_dir,
                macemu_dir=macemu_dir,
                runtime_dir=runtime_dir,
                topology="shared",
                dry_run=True,
                host_platform="darwin",
            )
            self.assertTrue(plan_shared["dryRun"])
            p755, p761, p81 = plan_shared["plans"]

            # Exact PRAM distinction: all-zero pram-color.img on 7.5.5/7.6.1 falls through to
            # pram-32bit.img / pram-24bit.img; populated pram-color.img on 8.1 is preferred.
            self.assertTrue(p755["basePram"].endswith("pram-32bit.img"))
            self.assertTrue(p761["basePram"].endswith("pram-24bit.img"))
            self.assertTrue(p81["basePram"].endswith("pram-color.img"))

            # CoW overlay backs onto raw golden disk (-F raw); golden disk & golden PRAM NEVER passed to QEMU
            self.assertEqual(p755["backingFormat"], "raw")
            self.assertEqual(p755["overlayArgv"][:8], [
                "qemu-img", "create", "-f", "qcow2", "-b", p755["baseDisk"], "-F", "raw",
            ])
            q_str = " ".join(p755["qemuArgv"])
            self.assertNotIn(p755["baseDisk"], q_str)
            self.assertNotIn(p755["basePram"], q_str)
            self.assertIn(p755["overlayDisk"], q_str)
            self.assertIn(p755["pramCopy"], q_str)

            # Exact q800 flags matching boot.sh (plus 1152x870x8 Apple 21" Color Display on macos81)
            self.assertIn("-m", p755["qemuArgv"])
            self.assertEqual(p755["qemuArgv"][p755["qemuArgv"].index("-m") + 1], "64")
            self.assertIn("tcg,tb-size=256", p755["qemuArgv"])
            self.assertIn("800x600x24", p755["qemuArgv"])
            self.assertIn("800x600x24", p761["qemuArgv"])
            self.assertIn("1152x870x8", p81["qemuArgv"])
            self.assertIn("cache=writeback", q_str)
            self.assertIn(f"nubus-virtio-mmio,romfile={p755['declrom']}", p755["qemuArgv"])
            self.assertIn("virtio-tablet-device", p755["qemuArgv"])
            self.assertIn("virtio-9p-device,fsdev=qemu-m68k-share,mount_tag=Shared", p755["qemuArgv"])
            self.assertIn(f"local,id=qemu-m68k-share,security_model=none,path={p755['sharedDir']}", p755["qemuArgv"])
            self.assertIn("vmnet-shared,model=dp83932,mac=08:00:07:12:34:75", p755["qemuArgv"])
            self.assertIn("vmnet-shared,model=dp83932,mac=08:00:07:12:34:76", p761["qemuArgv"])
            self.assertIn("vmnet-shared,model=dp83932,mac=08:00:07:12:34:81", p81["qemuArgv"])
            self.assertIn("pty,id=serial0", p755["qemuArgv"])
            # vmnet-shared on macOS requires sudo
            self.assertTrue(p755["needsSudo"])
            self.assertEqual(p755["launchArgv"][0], "sudo")

            # Headless m68k VMs MUST mute audio explicitly (no host CoreAudio fallback)
            self.assertIn("q800,audiodev=audio0", p755["qemuArgv"])
            self.assertIn("none,id=audio0", p755["qemuArgv"])
            self.assertNotIn("coreaudio,id=audio0", p755["qemuArgv"])

            # --user-net fallback requires NO sudo and emits -nic user,...
            plan_usernet = lab_up(
                ["sys755"],
                vm_dir=vm_dir,
                macemu_dir=macemu_dir,
                runtime_dir=runtime_dir,
                user_net=True,
                headed=True,
                dry_run=True,
                host_platform="darwin",
            )
            pu = plan_usernet["plans"][0]
            self.assertFalse(pu["needsSudo"])
            self.assertNotEqual(pu["launchArgv"][0], "sudo")
            self.assertIn("user,model=dp83932,mac=08:00:07:12:34:75", pu["qemuArgv"])
            self.assertIn("cocoa,swap-opt-cmd=on", pu["qemuArgv"])
            self.assertIn("q800,audiodev=audio0", pu["qemuArgv"])
            self.assertIn("coreaudio,id=audio0", pu["qemuArgv"])

    def test_pram_selection_skips_all_zero_and_upgrades_stale_manifest(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            vm_dir = Path(tmp) / "vms"
            macemu_dir = Path(tmp) / "macemu"
            populated = b"\x00\x00OH" + (b"\x00" * 252)
            zeros = b"\x00" * 256

            # macos81 with all-zero pram-color.img must fall through to populated pram-24bit.img
            d81 = macemu_dir / "macos81"
            d81.mkdir(parents=True)
            (d81 / "MacOS8.1.img").write_bytes(b"\x00" * 16)
            (d81 / "quadra.rom").write_bytes(b"\x00" * 16)
            (d81 / "pram-color.img").write_bytes(zeros)
            (d81 / "pram-24bit.img").write_bytes(populated)

            manifest_path, _ = init_vm_dir(vm_dir, macemu_dir=macemu_dir)
            doc = json.loads(manifest_path.read_text(encoding="utf-8"))
            self.assertEqual(doc["vms"]["macos81"]["pram"], str(d81 / "pram-24bit.img"))

            # Once pram-color.img is populated, re-running init upgrades the stale manifest entry
            (d81 / "pram-color.img").write_bytes(populated)
            init_vm_dir(vm_dir, macemu_dir=macemu_dir)
            doc = json.loads(manifest_path.read_text(encoding="utf-8"))
            self.assertEqual(doc["vms"]["macos81"]["pram"], str(d81 / "pram-color.img"))

            # An explicit custom PRAM path outside auto-discovered candidates is preserved
            custom_pram = Path(tmp) / "custom-macos81-pram.img"
            custom_pram.write_bytes(populated)
            doc["vms"]["macos81"]["pram"] = str(custom_pram)
            manifest_path.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")
            init_vm_dir(vm_dir, macemu_dir=macemu_dir)
            doc = json.loads(manifest_path.read_text(encoding="utf-8"))
            self.assertEqual(doc["vms"]["macos81"]["pram"], str(custom_pram))

            # If all candidates are all-zero, fallback still returns the first existing file
            d761 = macemu_dir / "macos761"
            d761.mkdir(parents=True)
            (d761 / "MacOS7.6.1.hda").write_bytes(b"\x00" * 16)
            (d761 / "quadra.rom").write_bytes(b"\x00" * 16)
            (d761 / "pram-24bit.img").write_bytes(zeros)
            init_vm_dir(vm_dir, macemu_dir=macemu_dir)
            doc = json.loads(manifest_path.read_text(encoding="utf-8"))
            self.assertEqual(doc["vms"]["sys761"]["pram"], str(d761 / "pram-24bit.img"))

    def test_multizone_and_ppc(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            vm_dir = Path(tmp) / "vms"
            empty_macemu = Path(tmp) / "no-macemu"
            runtime_dir = Path(tmp) / "runtime"
            init_vm_dir(vm_dir, macemu_dir=empty_macemu)

            plan_qcow2 = lab_up(
                ["sys761", "macos81", "macos922"],
                vm_dir=vm_dir,
                macemu_dir=empty_macemu,
                runtime_dir=runtime_dir,
                topology="multi-zone",
                dry_run=True,
                host_platform="darwin",
            )
            netdevs_mac = {p["id"]: p["qemuArgv"][p["qemuArgv"].index("-netdev") + 1] for p in plan_qcow2["plans"]}
            self.assertIn("230.0.0.1:1234", netdevs_mac["sys761"])
            self.assertIn("230.0.0.2:1235", netdevs_mac["macos81"])
            self.assertFalse(plan_qcow2["plans"][0]["needsSudo"])

            p922 = next(p for p in plan_qcow2["plans"] if p["id"] == "macos922")
            self.assertEqual(p922["qemuArgv"][0], "qemu-system-ppc")
            self.assertIn("-audio", p922["qemuArgv"])
            self.assertEqual(p922["qemuArgv"][p922["qemuArgv"].index("-audio") + 1], "none")
            self.assertIn("-boot", p922["qemuArgv"])
            self.assertEqual(p922["qemuArgv"][p922["qemuArgv"].index("-boot") + 1], "c")
            self.assertIn("media=disk,index=0", " ".join(p922["qemuArgv"]))
            self.assertNotIn("usb-tablet", " ".join(p922["qemuArgv"]))
            self.assertIn("sungem,netdev=net0,mac=08:00:07:12:34:92", p922["qemuArgv"])
            self.assertNotIn("-bios", p922["qemuArgv"])
            self.assertEqual(PROFILES["macos922"].default_password, "afttest1")

            # Adding a golden disk later refreshes manifest source from "missing" -> "vm_dir"
            (vm_dir / "macos922" / "disk.qcow2").write_bytes(b"\x00" * 16)
            _, refreshed = init_vm_dir(vm_dir, macemu_dir=empty_macemu)
            self.assertTrue(refreshed["macos922"]["ready"])
            self.assertEqual(refreshed["macos922"]["source"], "vm_dir")

            # Linux multi-zone tap interfaces
            plan_mz_linux = lab_up(
                ["sys755", "macos81"],
                vm_dir=vm_dir,
                macemu_dir=empty_macemu,
                runtime_dir=runtime_dir,
                topology="multi-zone",
                dry_run=True,
                host_platform="linux",
            )
            netdevs_linux = {p["id"]: p["qemuArgv"][p["qemuArgv"].index("-netdev") + 1] for p in plan_mz_linux["plans"]}
            self.assertIn("ifname=tapa-sys755", netdevs_linux["sys755"])
            self.assertIn("ifname=tapb-macos81", netdevs_linux["macos81"])
            # QEMU refuses the card on the q800 board as a `-device`.
            for plan in (*plan_qcow2["plans"][:2], *plan_mz_linux["plans"]):
                self.assertTrue(any(arg.startswith("nic,model=dp83932,") for arg in plan["qemuArgv"]))
                self.assertFalse(any(arg.startswith("dp83932,") for arg in plan["qemuArgv"]))

    def test_exec_and_run_dry_run_and_cli_invocation(self) -> None:
        argv = build_exec_argv("macos755", "ping", interface="vmenet0", aft_bin="/usr/local/bin/aft")
        self.assertEqual(
            argv,
            ["/usr/local/bin/aft", "ppc", "send", "--interface", "vmenet0", "AfterTalk-755", "AfterTalkTestAgent", "AFTL", "PING"],
        )

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            rpath = tmp_path / "results.json"
            hpath = tmp_path / "history.json"
            res = lab_run(
                suite="afp-client",
                vm_ids=["sys755", "sys761", "macos81"],
                catalog_path=CATALOG_PATH,
                results_path=rpath,
                history_path=hpath,
                dry_run=True,
            )
            self.assertTrue(res["dryRun"])
            self.assertEqual(res["selectedTests"], 12)
            self.assertTrue(rpath.is_file())
            self.assertTrue(hpath.is_file())

            mock_macemu = tmp_path / "macemu"
            _populate_mock_macemu(mock_macemu)
            proc = subprocess.run(
                [
                    sys.executable,
                    str(CLI_PATH),
                    "--vm-dir",
                    str(tmp_path / "vms"),
                    "--macemu-dir",
                    str(mock_macemu),
                    "--json",
                    "up",
                    "--vms",
                    "sys755,sys761,macos81",
                    "--user-net",
                    "--dry-run",
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            payload = json.loads(proc.stdout)
            self.assertTrue(payload["dryRun"])
            self.assertTrue(payload["userNet"])
            self.assertEqual([p["id"] for p in payload["plans"]], ["sys755", "sys761", "macos81"])


class RootlessL2HubTests(unittest.TestCase):
    def test_l2_hub_switching_sniffer_mirroring_and_pcap(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            pcap_path = Path(tmp) / "capture.pcap"
            # Pre-create two peer sockets + one passive sniffer socket
            peer_a = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            peer_b = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            peer_c = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            sniffer = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            for s in (peer_a, peer_b, peer_c, sniffer):
                s.bind(("127.0.0.1", 0))
                s.settimeout(1.5)

            addr_a = peer_a.getsockname()
            addr_b = peer_b.getsockname()
            addr_c = peer_c.getsockname()

            hub = L2Hub(
                host="127.0.0.1",
                port=0,
                mode="switch",
                static_peers=[addr_a, addr_b, addr_c],
                pcap_path=pcap_path,
            )
            hub.start_background()
            try:
                hub_addr = (hub.bound_host, hub.bound_port)
                # Register passive sniffer via AFTL2REG (must not be forwarded to peers)
                sniffer.sendto(REGISTRATION_MAGIC, hub_addr)

                mac_a = bytes.fromhex("080007123481")
                mac_b = bytes.fromhex("02af7a010203")
                bcast = bytes.fromhex("090007ffffff")

                # 1. Broadcast from A reaches B, C, and sniffer (not A)
                frame1 = bcast + mac_a + b"\x00\x24" + (b"\xAA\xAA\x03\x00\x00\x00\x80\xF3" + b"\x00" * 38)
                peer_a.sendto(frame1, hub_addr)
                self.assertEqual(peer_b.recv(2048), frame1)
                self.assertEqual(peer_c.recv(2048), frame1)
                self.assertEqual(sniffer.recv(2048), frame1)

                # 2. Unicast reply from B to A (learned) goes to A and sniffer, NOT C
                frame2 = mac_a + mac_b + b"\x00\x24" + (b"\xAA\xAA\x03\x00\x00\x00\x80\xF3" + b"\x11" * 38)
                peer_b.sendto(frame2, hub_addr)
                self.assertEqual(peer_a.recv(2048), frame2)
                self.assertEqual(sniffer.recv(2048), frame2)

                peer_c.settimeout(0.15)
                with self.assertRaises(socket.timeout):
                    peer_c.recv(2048)

                # 3. Clean deregistration removes sniffer from future traffic
                sniffer.sendto(DEREGISTRATION_MAGIC, hub_addr)
                peer_a.sendto(frame1, hub_addr)
                self.assertEqual(peer_b.recv(2048), frame1)
                sniffer.settimeout(0.15)
                with self.assertRaises(socket.timeout):
                    sniffer.recv(2048)
            finally:
                hub.stop()
                for s in (peer_a, peer_b, peer_c, sniffer):
                    s.close()

            # Verify valid libpcap LinkType 1 (DLT_EN10MB) file containing all 3 Ethernet frames
            raw_pcap = pcap_path.read_bytes()
            self.assertTrue(raw_pcap.startswith(PCAP_GLOBAL_HEADER))
            offset = len(PCAP_GLOBAL_HEADER)
            captured_frames = []
            while offset < len(raw_pcap):
                _sec, _usec, incl_len, orig_len = struct.unpack("<IIII", raw_pcap[offset : offset + 16])
                self.assertEqual(incl_len, orig_len)
                offset += 16
                captured_frames.append(raw_pcap[offset : offset + incl_len])
                offset += incl_len
            self.assertEqual(len(captured_frames), 3)
            self.assertEqual(captured_frames[0], frame1)
            self.assertEqual(captured_frames[1], frame2)

    def test_rootless_l2_single_and_multizone_dry_run(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            vm_dir = Path(tmp) / "vms"
            macemu_dir = Path(tmp) / "macemu"
            runtime_dir = Path(tmp) / "runtime"
            _populate_mock_macemu(macemu_dir)
            init_vm_dir(vm_dir, macemu_dir=macemu_dir)

            # Single-segment --rootless-l2 (zero sudo on macOS & Linux, -netdev dgram)
            plan_single = lab_up(
                ["sys755", "sys761", "macos81", "macos922"],
                vm_dir=vm_dir,
                macemu_dir=macemu_dir,
                runtime_dir=runtime_dir,
                rootless_l2=True,
                pcap=Path(tmp) / "lab.pcap",
                dry_run=True,
                host_platform="darwin",
            )
            self.assertTrue(plan_single["rootlessL2"])
            self.assertEqual(len(plan_single["hubs"]), 1)
            self.assertEqual(plan_single["aftInterface"], "udp://127.0.0.1:15000")
            self.assertEqual(plan_single["hubs"][0]["pcap"], str(Path(tmp) / "lab.pcap"))

            for p in plan_single["plans"]:
                self.assertFalse(p["needsSudo"])
                self.assertNotEqual(p["launchArgv"][0], "sudo")
                self.assertEqual(p["l2Interface"], "udp://127.0.0.1:15000")
                netdev_arg = p["qemuArgv"][p["qemuArgv"].index("-netdev") + 1]
                self.assertIn("dgram,id=net0,local.type=inet,local.host=127.0.0.1", netdev_arg)
                self.assertIn("remote.port=15000", netdev_arg)

            p81 = next(p for p in plan_single["plans"] if p["id"] == "macos81")
            p922 = next(p for p in plan_single["plans"] if p["id"] == "macos922")
            self.assertIn("nic,model=dp83932,macaddr=08:00:07:12:34:81,netdev=net0", p81["qemuArgv"])
            self.assertIn("sungem,netdev=net0,mac=08:00:07:12:34:92", p922["qemuArgv"])

            # Two-segment multi-zone --rootless-l2 (Hub A for Zone A, Hub B for Zone B)
            plan_mz = lab_up(
                ["sys755", "macos81"],
                vm_dir=vm_dir,
                macemu_dir=macemu_dir,
                runtime_dir=runtime_dir,
                topology="multi-zone",
                rootless_l2=True,
                pcap=Path(tmp) / "mz.pcap",
                dry_run=True,
                host_platform="linux",
            )
            self.assertTrue(plan_mz["rootlessL2"])
            self.assertEqual(len(plan_mz["hubs"]), 2)
            self.assertEqual(
                plan_mz["aftInterfaces"],
                {"zone-a": "udp://127.0.0.1:15000", "zone-b": "udp://127.0.0.1:15001"},
            )
            by_id = {p["id"]: p for p in plan_mz["plans"]}
            self.assertEqual(by_id["sys755"]["l2Interface"], "udp://127.0.0.1:15000")
            self.assertEqual(by_id["macos81"]["l2Interface"], "udp://127.0.0.1:15001")
            self.assertFalse(by_id["sys755"]["needsSudo"])
            self.assertFalse(by_id["macos81"]["needsSudo"])

            # CLI invocation with --rootless-l2 --dry-run --json
            proc = subprocess.run(
                [
                    sys.executable,
                    str(CLI_PATH),
                    "--vm-dir",
                    str(vm_dir),
                    "--macemu-dir",
                    str(macemu_dir),
                    "--json",
                    "up",
                    "--vms",
                    "macos81",
                    "--rootless-l2",
                    "--dry-run",
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            cli_payload = json.loads(proc.stdout)
            self.assertTrue(cli_payload["rootlessL2"])
            self.assertEqual(cli_payload["aftInterface"], "udp://127.0.0.1:15000")


class SocketVmnetAndNetBootTests(unittest.TestCase):
    def test_socket_vmnet_q800_and_mac99_dry_run_and_overrides(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            vm_dir = Path(tmp) / "vms"
            macemu_dir = Path(tmp) / "macemu"
            runtime_dir = Path(tmp) / "runtime"
            _populate_mock_macemu(macemu_dir)
            init_vm_dir(vm_dir, macemu_dir=macemu_dir)

            custom_sock = Path(tmp) / "custom_socket_vmnet"
            custom_client = Path(tmp) / "custom_socket_vmnet_client"

            plan = lab_up(
                ["sys755", "macos81", "macos922"],
                vm_dir=vm_dir,
                macemu_dir=macemu_dir,
                runtime_dir=runtime_dir,
                socket_vmnet=True,
                socket_vmnet_path=custom_sock,
                socket_vmnet_client=custom_client,
                dry_run=True,
                host_platform="darwin",
            )
            self.assertTrue(plan["socketVmnet"])
            self.assertFalse(plan["rootlessL2"])
            self.assertEqual(plan["socketVmnetPath"], str(custom_sock))
            self.assertEqual(plan["socketVmnetClient"], str(custom_client))
            self.assertEqual(plan["hubs"], [])

            by_id = {p["id"]: p for p in plan["plans"]}
            for vm_id in ("sys755", "macos81", "macos922"):
                p = by_id[vm_id]
                self.assertFalse(p["needsSudo"])
                self.assertTrue(p["socketVmnet"])
                self.assertEqual(p["launchArgv"][0], str(custom_client))
                self.assertEqual(p["launchArgv"][1], str(custom_sock))
                self.assertEqual(p["launchArgv"][2:], p["qemuArgv"])
                self.assertIn("-netdev", p["qemuArgv"])
                self.assertEqual(
                    p["qemuArgv"][p["qemuArgv"].index("-netdev") + 1],
                    "socket,id=net0,fd=3",
                )

            # q800 onboard SONIC NIC attaches via `-net nic,model=dp83932,macaddr=...,netdev=net0`
            self.assertIn(
                "nic,model=dp83932,macaddr=08:00:07:12:34:81,netdev=net0",
                by_id["macos81"]["qemuArgv"],
            )
            # mac99 PCI SunGEM attaches via `-device sungem,netdev=net0,mac=...`
            self.assertIn(
                "sungem,netdev=net0,mac=08:00:07:12:34:92",
                by_id["macos922"]["qemuArgv"],
            )

            # Mutually exclusive network modes raise ValueError
            with self.assertRaises(ValueError):
                lab_up(
                    ["macos922"],
                    vm_dir=vm_dir,
                    macemu_dir=macemu_dir,
                    runtime_dir=runtime_dir,
                    socket_vmnet=True,
                    rootless_l2=True,
                    dry_run=True,
                )

            # CLI invocation with --socket-vmnet --socket-vmnet-path --json
            proc = subprocess.run(
                [
                    sys.executable,
                    str(CLI_PATH),
                    "--vm-dir",
                    str(vm_dir),
                    "--macemu-dir",
                    str(macemu_dir),
                    "--json",
                    "up",
                    "--vms",
                    "macos81,macos922",
                    "--socket-vmnet",
                    "--socket-vmnet-path",
                    str(custom_sock),
                    "--socket-vmnet-client",
                    str(custom_client),
                    "--dry-run",
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            cli_payload = json.loads(proc.stdout)
            self.assertTrue(cli_payload["socketVmnet"])
            self.assertEqual(cli_payload["socketVmnetPath"], str(custom_sock))
            self.assertEqual(cli_payload["plans"][0]["launchArgv"][:2], [str(custom_client), str(custom_sock)])

    def test_diskless_netboot_mac99_modes_and_m68k_guard(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            vm_dir = Path(tmp) / "vms"
            macemu_dir = Path(tmp) / "macemu"
            runtime_dir = Path(tmp) / "runtime"
            init_vm_dir(vm_dir, macemu_dir=macemu_dir)

            # 1. Pure Open Firmware `boot enet:0` diskless mac99 over --socket-vmnet
            plan_enet = lab_up(
                ["macos922"],
                vm_dir=vm_dir,
                macemu_dir=macemu_dir,
                runtime_dir=runtime_dir,
                socket_vmnet=True,
                netboot=True,
                dry_run=True,
                host_platform="darwin",
            )
            self.assertTrue(plan_enet["netboot"])
            p = plan_enet["plans"][0]
            self.assertTrue(p["netboot"])
            self.assertIsNone(p["baseDisk"])
            self.assertIsNone(p["overlayDisk"])
            self.assertEqual(p["overlayArgv"], [])
            self.assertNotIn("media=disk", " ".join(p["qemuArgv"]))
            self.assertIn("-boot", p["qemuArgv"])
            self.assertEqual(p["qemuArgv"][p["qemuArgv"].index("-boot") + 1], "n")
            self.assertIn("boot-command=boot enet:0", p["qemuArgv"])

            # 2. Diskless mac99 with CHRP NetBoot bootstrapper ISO + user-net guestfwd
            boot_iso = Path(tmp) / "netboot-chrp.iso"
            boot_iso.write_bytes(b"\x00" * 16)
            plan_iso = lab_up(
                ["macos922"],
                vm_dir=vm_dir,
                macemu_dir=macemu_dir,
                runtime_dir=runtime_dir,
                user_net=True,
                user_net_guestfwds=["tcp:10.0.2.200:548-tcp:127.0.0.1:10548"],
                netboot=True,
                netboot_iso=boot_iso,
                dry_run=True,
                host_platform="darwin",
            )
            pi = plan_iso["plans"][0]
            self.assertEqual(pi["qemuArgv"][pi["qemuArgv"].index("-boot") + 1], "d")
            self.assertIn(f"file={boot_iso},format=raw,media=cdrom,readonly=on,index=2", pi["qemuArgv"])
            self.assertNotIn("media=disk", " ".join(pi["qemuArgv"]))
            self.assertIn("user,id=net0,guestfwd=tcp:10.0.2.200:548-tcp:127.0.0.1:10548", pi["qemuArgv"])

            # 3. m68k profile rejects --netboot cleanly
            with self.assertRaises(ValueError):
                lab_up(
                    ["macos81"],
                    vm_dir=vm_dir,
                    macemu_dir=macemu_dir,
                    runtime_dir=runtime_dir,
                    socket_vmnet=True,
                    netboot=True,
                    dry_run=True,
                )


FAKE_QEMU = """#!/usr/bin/env python3
import json, os, socket, sys
args = sys.argv
with open(args[args.index("-pidfile") + 1], "w") as file:
    file.write(str(os.getpid()))
server = socket.socket(socket.AF_UNIX)
server.bind(args[args.index("-qmp") + 1].split(":", 1)[1].split(",")[0])
server.listen(5)
while True:
    connection, _ = server.accept()
    stream = connection.makefile("rwb")
    stream.write(b'{"QMP": {}}\\n')
    stream.flush()
    for line in stream:
        request = json.loads(line)
        if request["execute"] == "screendump":
            with open(request["arguments"]["filename"], "wb") as file:
                file.write(b"P6\\n1 1\\n255\\nabc")
        answer = [] if request["execute"] == "query-chardev" else {}
        stream.write(json.dumps({"return": answer}).encode() + b"\\n")
        stream.flush()
        if request["execute"] == "quit":
            os._exit(0)
"""


class RunningLabTests(unittest.TestCase):
    """`up`, `down` and `screenshot` with a program in place of QEMU."""

    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        programs = self.root / "bin"
        programs.mkdir()
        (programs / "qemu-system-m68k").write_text(FAKE_QEMU)
        (programs / "qemu-img").write_text('#!/bin/sh\nfor last; do :; done\n: > "$last"\n')
        for program in programs.iterdir():
            program.chmod(0o755)
        path = mock.patch.dict(os.environ, {"PATH": f"{programs}:{os.environ['PATH']}"})
        path.start()
        self.addCleanup(path.stop)
        self.lab = {"vm_dir": self.root / "vms"}
        for vm_id in ("sys755", "macos81"):
            (self.root / "vms" / vm_id).mkdir(parents=True)
            for name in ("disk.img", "quadra.rom", "pram.img"):
                (self.root / "vms" / vm_id / name).write_bytes(bytes(16))
        self.addCleanup(lab_down, **self.lab)

    def up(self, vm_id: str, **options: object) -> dict:
        return lab_up([vm_id], macemu_dir=self.root / "none", **self.lab, **options)

    def test_a_running_mac_is_not_started_again(self) -> None:
        pid = self.up("sys755", user_net=True)["vms"][0]["pid"]
        with self.assertRaisesRegex(RuntimeError, "already running"):
            self.up("sys755", user_net=True)
        self.assertEqual([(vm["pid"], vm["alive"]) for vm in lab_status(**self.lab)["vms"]], [(pid, True)])

    def test_a_second_mac_joins_the_network_of_the_first(self) -> None:
        first = self.up("sys755", rootless_l2=True)
        second = self.up("macos81", rootless_l2=True)
        hub = second["hubs"][0]
        self.assertEqual(hub["pid"], first["hubs"][0]["pid"])
        self.assertEqual({first["vms"][0]["l2HubPort"], second["vms"][0]["l2HubPort"]}, {hub["port"]})
        ports = [first["vms"][0]["l2VmPort"], second["vms"][0]["l2VmPort"]]
        self.assertEqual(hub["peerPorts"], ports)

        # A frame for everybody from the first Mac reaches the second, which has not sent anything.
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sender, \
                socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as receiver:
            sender.bind(("127.0.0.1", ports[0]))
            receiver.bind(("127.0.0.1", ports[1]))
            receiver.settimeout(10)
            frame = b"\xff" * 6 + bytes.fromhex("080007123475") + bytes(50)
            sender.sendto(frame, ("127.0.0.1", hub["port"]))
            self.assertEqual(receiver.recv(2000), frame)

        lab_down(["sys755"], **self.lab)
        self.assertTrue(lab_status(**self.lab)["hubs"][0]["alive"])
        with self.assertRaisesRegex(RuntimeError, "pcap"):
            self.up("sys755", rootless_l2=True, pcap=self.root / "new.pcap")

    def test_a_screenshot_goes_to_the_folder_of_its_command(self) -> None:
        self.up("sys755", user_net=True)
        before = os.getcwd()
        self.addCleanup(os.chdir, before)
        os.chdir(self.root)
        lab_screenshot("sys755", Path("shot.png"), **self.lab)
        self.assertTrue((self.root / "shot.png").is_file())
        self.assertFalse((self.root / "shot.ppm").exists())
        self.assertFalse(Path(before, "shot.ppm").exists())

    def test_down_leaves_other_programs_alone(self) -> None:
        # After a restart of the computer, the numbers in state.json belong to other programs.
        other = subprocess.Popen(["sleep", "60"])
        self.addCleanup(other.wait)
        self.addCleanup(other.kill)
        folder = str(self.root / "vms" / ".runtime")
        entry = {"pid": other.pid, "pidFile": f"{folder}/x.pid"}
        save_runtime_state(Path(folder), {"schemaVersion": 1, "vms": {"sys755": entry}, "hubs": {"shared": entry}})
        self.assertFalse(lab_status(**self.lab)["vms"][0]["alive"])
        lab_down(**self.lab)
        self.assertIsNone(other.poll())

    def test_a_mistyped_test_changes_no_results(self) -> None:
        results, history = self.root / "results.json", self.root / "history.json"
        with self.assertRaisesRegex(ValueError, "NOPE-999"):
            lab_run(test_id="NOPE-999", results_path=results, history_path=history)
        self.assertFalse(results.exists() or history.exists())


class Phase3TargetsAndEmulatorsTests(unittest.TestCase):
    def test_sys608_macosx104_and_a2gs_discovery_overlays_and_dry_run(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            vm_dir = Path(tmp) / "vms"
            macemu_dir = Path(tmp) / "macemu"
            runtime_dir = Path(tmp) / "runtime"

            # Seed synthetic user-supplied images for all 3 Phase 3 targets
            (vm_dir / "sys608").mkdir(parents=True)
            (vm_dir / "sys608" / "MacSE30.ROM").write_bytes(b"\x00" * 32)
            (vm_dir / "sys608" / "System6.0.8.hda").write_bytes(b"\x00" * 32)

            (vm_dir / "macosx104").mkdir(parents=True)
            (vm_dir / "macosx104" / "disk.qcow2").write_bytes(b"\x00" * 32)

            (vm_dir / "a2gs").mkdir(parents=True)
            (vm_dir / "a2gs" / "ROM3").write_bytes(b"\x00" * 32)
            (vm_dir / "a2gs" / "GSOS6.0.1.2mg").write_bytes(b"\x00" * 32)

            manifest_path, readiness = init_vm_dir(vm_dir, macemu_dir=macemu_dir)
            self.assertTrue(manifest_path.is_file())
            for vm_id in ("sys608", "macosx104", "a2gs"):
                self.assertTrue(readiness[vm_id]["ready"], f"Expected {vm_id} ready")
                self.assertEqual(readiness[vm_id]["source"], "vm_dir")

            # Mixed launch plan with --rootless-l2: macosx104 uses QEMU + L2 hub,
            # while sys608 & a2gs use zero-sudo LToUDP + cloned throwaway disks.
            plan = lab_up(
                ["sys608", "macosx104", "a2gs"],
                vm_dir=vm_dir,
                macemu_dir=macemu_dir,
                runtime_dir=runtime_dir,
                rootless_l2=True,
                dry_run=True,
                host_platform="darwin",
            )
            self.assertEqual(len(plan["hubs"]), 1)
            by_id = {p["id"]: p for p in plan["plans"]}

            # 1. sys608 (Snow v1.6.0 / LToUDP + APFS CoW disk clone + throwaway .snoww workspace)
            p608 = by_id["sys608"]
            self.assertEqual(p608["emulator"], "snow")
            self.assertEqual(p608["transport"], "ltoudp")
            self.assertFalse(p608["needsSudo"])
            self.assertEqual(p608["ltoudpEndpoint"], "ltoudp://239.192.76.84:1954")
            self.assertEqual(p608["overlayArgv"][:2], ["cp", "-c"])
            self.assertNotIn(p608["baseDisk"], " ".join(p608["launchArgv"]))
            self.assertTrue(p608["configFile"].endswith("sys608.snoww"))
            self.assertIn("--serial-bridge-b", p608["launchArgv"])
            self.assertIn("localtalk", p608["launchArgv"])
            self.assertIn(p608["configFile"], p608["launchArgv"])

            snow_ws = json.loads(build_snow_workspace(Path(p608["rom"]), Path(p608["overlayDisk"])))
            self.assertEqual(snow_ws["rom_path"], p608["rom"])
            self.assertEqual(snow_ws["model"], "SE30")
            self.assertEqual(snow_ws["scsi_targets"][0], {"Disk": p608["overlayDisk"]})
            self.assertEqual(snow_ws["serial_bridges"], [None, "LocalTalk"])

            # Mini vMac argv variant also supported cleanly
            vmac_argv = build_emulator_argv(
                PROFILES["sys608"],
                runtime_disk=runtime_dir / "sys608" / "sys608-disk.dsk",
                rom_path=vm_dir / "sys608" / "MacSE30.ROM",
                emulator_bin="/Applications/minivmac",
            )
            self.assertEqual(vmac_argv, ["/Applications/minivmac", str(runtime_dir / "sys608" / "sys608-disk.dsk")])

            # 2. macosx104 (qemu-system-ppc -M mac99,via=pmu, sungem, CoW qcow2 overlay)
            p104 = by_id["macosx104"]
            self.assertEqual(p104["emulator"], "qemu")
            self.assertEqual(p104["qemuArgv"][0], "qemu-system-ppc")
            self.assertIn("mac99,via=pmu", p104["qemuArgv"])
            self.assertIn("sungem,netdev=net0,mac=08:00:07:12:34:a4", p104["qemuArgv"])
            self.assertEqual(p104["overlayArgv"][:4], ["qemu-img", "create", "-f", "qcow2"])
            self.assertNotIn("-serial", p104["qemuArgv"])

            # 3. a2gs (GSport / KEGS + throwaway config.txt + cloned 2mg disk)
            p2gs = by_id["a2gs"]
            self.assertEqual(p2gs["emulator"], "gsport")
            self.assertEqual(p2gs["transport"], "ltoudp")
            self.assertFalse(p2gs["needsSudo"])
            self.assertEqual(p2gs["ltoudpEndpoint"], "ltoudp://239.192.76.84:1954")
            self.assertIn("-config", p2gs["launchArgv"])
            self.assertTrue(p2gs["configFile"].endswith("a2gs-config.txt"))

            cfg = build_gsport_config(Path(p2gs["rom"]), Path(p2gs["overlayDisk"]))
            self.assertIn("g_appletalk_bridging = 1", cfg)
            self.assertIn("239.192.76.84:1954", cfg)
            self.assertIn(p2gs["overlayDisk"], cfg)

            # Linux disk clone uses --reflink=auto
            self.assertEqual(
                build_disk_clone_argv(Path("/a.dsk"), Path("/b.dsk"), host_platform="linux"),
                ["cp", "--reflink=auto", "/a.dsk", "/b.dsk"],
            )

            # Non-QEMU LToUDP targets reject --netboot cleanly
            with self.assertRaises(ValueError):
                lab_up(
                    ["sys608"],
                    vm_dir=vm_dir,
                    macemu_dir=macemu_dir,
                    runtime_dir=runtime_dir,
                    netboot=True,
                    dry_run=True,
                )

            # Provisioning recipes & CLI `setup-guide --json`
            for vm_id in ("sys608", "macosx104", "a2gs"):
                rec = provisioning_recipe(vm_id, vm_dir=vm_dir)
                self.assertEqual(rec["id"], vm_id)
                self.assertTrue(rec["steps"])
                self.assertTrue(rec["requiredFiles"])

            proc = subprocess.run(
                [
                    sys.executable,
                    str(CLI_PATH),
                    "--vm-dir",
                    str(vm_dir),
                    "--json",
                    "setup-guide",
                    "--vms",
                    "phase3",
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            guide = json.loads(proc.stdout)
            self.assertEqual([r["id"] for r in guide["recipes"]], ["sys608", "macosx104", "a2gs"])


class CatalogCommandTests(unittest.TestCase):
    def test_arguments_and_variables(self) -> None:
        arguments, variables = _command_arguments("SHOTS=/tmp/a aft run --filter 'A|B' x=1")
        self.assertEqual(arguments, ["aft", "run", "--filter", "A|B", "x=1"])
        self.assertEqual(variables, {"SHOTS": "/tmp/a"})
        self.assertEqual(_command_arguments("ls ~/x")[0], ["ls", str(Path.home() / "x")])

    def test_no_shell_reads_the_command(self) -> None:
        self.assertEqual(_run_command("echo a; echo $HOME | cat", Path("/")), (0, "a; echo $HOME | cat\n", ""))

    def test_a_command_that_cannot_start_fails(self) -> None:
        for command in ("no-such-program-here", "echo 'open", "ONLY=variable", ""):
            returncode, _, stderr = _run_command(command, Path("/"))
            self.assertEqual(returncode, 127, command)
            self.assertIn("Could not start the command", stderr)

    def test_every_catalog_command_can_be_read(self) -> None:
        catalog = json.loads((Path(__file__).parents[2] / "docs/test-matrix/catalog.json").read_text())
        for test in catalog["tests"]:
            if test.get("command"):
                _command_arguments(test["command"])


if __name__ == "__main__":
    unittest.main()
