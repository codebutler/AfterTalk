"""Catalog validator, results.json/history.json store, and swift test log importer."""

from __future__ import annotations

import json
import os
import platform
import re
import subprocess
import sys
from collections import Counter
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

VALID_STATUSES = ("pass", "fail", "skip", "untested", "na", "planned")


def utc_now_iso() -> str:
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def make_run_id(suffix: str = "run") -> str:
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    clean = re.sub(r"[^a-zA-Z0-9_-]+", "-", suffix).strip("-") or "run"
    return f"{stamp}-{clean}"


def detect_git_info(repo_root: Path) -> Tuple[str, str]:
    sha = "unknown"
    branch = "unknown"
    try:
        sha = subprocess.check_output(
            ["git", "rev-parse", "--short", "HEAD"],
            cwd=str(repo_root),
            stderr=subprocess.DEVNULL,
            text=True,
        ).strip()
    except (OSError, subprocess.CalledProcessError):
        pass
    try:
        branch = subprocess.check_output(
            ["git", "rev-parse", "--abbrev-ref", "HEAD"],
            cwd=str(repo_root),
            stderr=subprocess.DEVNULL,
            text=True,
        ).strip()
    except (OSError, subprocess.CalledProcessError):
        pass
    return sha, branch


def detect_host_target() -> str:
    if sys.platform.startswith("darwin"):
        return "host-macos"
    return "host-linux"


def load_catalog(catalog_path: Path) -> Dict[str, Any]:
    data = json.loads(catalog_path.read_text(encoding="utf-8"))
    validate_catalog(data)
    return data


def validate_catalog(catalog: Dict[str, Any]) -> None:
    """Validate docs/test-matrix/catalog.json structure and referential integrity."""
    if not isinstance(catalog, dict):
        raise ValueError("Catalog root must be a JSON object")
    if catalog.get("schemaVersion") != 1:
        raise ValueError(f"Unsupported catalog schemaVersion: {catalog.get('schemaVersion')!r}")

    targets = catalog.get("targets")
    if not isinstance(targets, list) or not targets:
        raise ValueError("Catalog must define a non-empty 'targets' array")

    target_ids = set()
    for t in targets:
        if not isinstance(t, dict) or not t.get("id") or not t.get("label"):
            raise ValueError(f"Invalid target entry: {t!r}")
        if t["id"] in target_ids:
            raise ValueError(f"Duplicate target id: {t['id']}")
        target_ids.add(t["id"])

    areas = catalog.get("areas")
    if not isinstance(areas, list) or not areas:
        raise ValueError("Catalog must define a non-empty 'areas' array")

    area_ids = set()
    area_numbers = set()
    for a in areas:
        if not isinstance(a, dict) or not a.get("id") or not a.get("name"):
            raise ValueError(f"Invalid area entry: {a!r}")
        if a["id"] in area_ids:
            raise ValueError(f"Duplicate area id: {a['id']}")
        num = a.get("number")
        if not isinstance(num, int) or num in area_numbers:
            raise ValueError(f"Invalid or duplicate area number in {a['id']}: {num!r}")
        area_ids.add(a["id"])
        area_numbers.add(num)

    tests = catalog.get("tests")
    if not isinstance(tests, list) or not tests:
        raise ValueError("Catalog must define a non-empty 'tests' array")

    test_ids = set()
    areas_with_tests = set()
    for test in tests:
        if not isinstance(test, dict):
            raise ValueError("Each test entry must be an object")
        tid = test.get("id")
        if not tid or not isinstance(tid, str):
            raise ValueError(f"Test missing string 'id': {test!r}")
        if tid in test_ids:
            raise ValueError(f"Duplicate test id: {tid}")
        test_ids.add(tid)

        area = test.get("area")
        if area not in area_ids:
            raise ValueError(f"Test '{tid}' references unknown area '{area}'")
        areas_with_tests.add(area)

        for field in ("title", "description", "verification"):
            if not test.get(field):
                raise ValueError(f"Test '{tid}' missing required field '{field}'")

        t_targets = test.get("targets")
        if not isinstance(t_targets, list) or not t_targets:
            raise ValueError(f"Test '{tid}' must specify at least one target")
        for target_id in t_targets:
            if target_id not in target_ids:
                raise ValueError(f"Test '{tid}' references unknown target '{target_id}'")

        default_status = test.get("defaultStatus", "untested")
        if default_status not in ("untested", "planned"):
            raise ValueError(
                f"Test '{tid}' has invalid defaultStatus '{default_status}' (expected 'untested' or 'planned')"
            )

    missing_areas = area_ids - areas_with_tests
    if missing_areas:
        raise ValueError(f"Areas without any tests: {sorted(missing_areas)}")


def init_results(
    catalog: Dict[str, Any],
    *,
    repo_root: Optional[Path] = None,
    run_id: Optional[str] = None,
    label: str = "Initial baseline (catalog initialized)",
    notes: str = "Baseline matrix initialized from catalog.json.",
    timestamp: Optional[str] = None,
) -> Dict[str, Any]:
    """Build a fresh schema-valid results.json object initialized from catalog.json."""
    sha, branch = detect_git_info(repo_root) if repo_root else ("unknown", "unknown")
    ts = timestamp or utc_now_iso()
    rid = run_id or make_run_id("baseline")

    target_ids = [t["id"] for t in catalog["targets"]]
    results_map: Dict[str, Dict[str, Any]] = {}

    for test in catalog["tests"]:
        applicable = set(test["targets"])
        default_status = test.get("defaultStatus", "untested")
        row: Dict[str, Any] = {}
        for tid in target_ids:
            if tid not in applicable:
                row[tid] = {"status": "na"}
            else:
                row[tid] = {
                    "status": default_status,
                    "durationMs": None,
                    "command": test.get("command", ""),
                    "stdout": "",
                    "stderr": "",
                    "packetSnippet": "",
                    "screenshots": {"guest": None, "gui": None},
                    "updatedAt": None,
                    "notes": "",
                }
        results_map[test["id"]] = row

    doc: Dict[str, Any] = {
        "schemaVersion": 1,
        "runId": rid,
        "timestamp": ts,
        "gitSha": sha,
        "gitBranch": branch,
        "host": {
            "os": sys.platform,
            "arch": platform.machine(),
            "hostname": os.environ.get("AFTERTALK_HOST_LABEL", "local"),
        },
        "label": label,
        "notes": notes,
        "summary": {},
        "results": results_map,
    }
    recompute_summary(catalog, doc)
    validate_results(catalog, doc)
    return doc


def recompute_summary(catalog: Dict[str, Any], results_doc: Dict[str, Any]) -> Dict[str, Any]:
    """Recompute overall and per-target summary counts and pass rates in-place."""
    counts = {s: 0 for s in VALID_STATUSES}
    target_ids = [t["id"] for t in catalog["targets"]]
    by_target: Dict[str, Dict[str, Any]] = {
        tid: {**{s: 0 for s in VALID_STATUSES}, "applicable": 0, "passRate": 0.0}
        for tid in target_ids
    }

    results_map = results_doc.get("results", {})
    for test in catalog["tests"]:
        row = results_map.get(test["id"], {})
        for tid in target_ids:
            cell = row.get(tid, {"status": "na"})
            status = cell.get("status", "untested")
            if status not in counts:
                status = "untested"
            counts[status] += 1
            by_target[tid][status] += 1
            if status not in ("na", "planned"):
                by_target[tid]["applicable"] += 1

    for tid, tstats in by_target.items():
        app = tstats["applicable"]
        tstats["passRate"] = round((tstats["pass"] / app) * 100.0, 2) if app > 0 else 0.0

    applicable_total = counts["pass"] + counts["fail"] + counts["skip"] + counts["untested"]
    total_cells = sum(counts.values())
    pass_rate = round((counts["pass"] / applicable_total) * 100.0, 2) if applicable_total > 0 else 0.0

    summary = {
        "totalTests": len(catalog["tests"]),
        "totalCells": total_cells,
        "applicableCells": applicable_total,
        "counts": counts,
        "passRate": pass_rate,
        "byTarget": by_target,
    }
    results_doc["summary"] = summary
    return summary


def validate_results(catalog: Dict[str, Any], results_doc: Dict[str, Any]) -> None:
    """Validate results.json schema against catalog.json."""
    if not isinstance(results_doc, dict):
        raise ValueError("results.json must be a JSON object")
    if results_doc.get("schemaVersion") != 1:
        raise ValueError(f"Unsupported results schemaVersion: {results_doc.get('schemaVersion')!r}")
    for key in ("runId", "timestamp", "results", "summary"):
        if key not in results_doc:
            raise ValueError(f"results.json missing required field '{key}'")

    target_ids = [t["id"] for t in catalog["targets"]]
    results_map = results_doc["results"]
    if not isinstance(results_map, dict):
        raise ValueError("'results' must be an object keyed by test ID")

    for test in catalog["tests"]:
        tid = test["id"]
        if tid not in results_map:
            raise ValueError(f"results.json missing test '{tid}'")
        row = results_map[tid]
        for target_id in target_ids:
            if target_id not in row:
                raise ValueError(f"results.json missing cell '{tid}' x '{target_id}'")
            status = row[target_id].get("status")
            if status not in VALID_STATUSES:
                raise ValueError(f"Invalid status '{status}' at '{tid}' x '{target_id}'")


def update_cell(
    results_doc: Dict[str, Any],
    test_id: str,
    target_id: str,
    *,
    status: str,
    duration_ms: Optional[float] = None,
    command: Optional[str] = None,
    stdout: Optional[str] = None,
    stderr: Optional[str] = None,
    packet_snippet: Optional[str] = None,
    guest_screenshot: Optional[str] = None,
    gui_screenshot: Optional[str] = None,
    notes: Optional[str] = None,
) -> None:
    """Update a single (test_id, target_id) cell in results_doc."""
    if status not in VALID_STATUSES:
        raise ValueError(f"Invalid status '{status}'")
    row = results_doc.setdefault("results", {}).setdefault(test_id, {})
    cell = row.setdefault(
        target_id,
        {
            "status": status,
            "durationMs": None,
            "command": "",
            "stdout": "",
            "stderr": "",
            "packetSnippet": "",
            "screenshots": {"guest": None, "gui": None},
            "updatedAt": None,
            "notes": "",
        },
    )
    cell["status"] = status
    if duration_ms is not None:
        cell["durationMs"] = round(float(duration_ms), 2)
    if command is not None:
        cell["command"] = command
    if stdout is not None:
        cell["stdout"] = stdout
    if stderr is not None:
        cell["stderr"] = stderr
    if packet_snippet is not None:
        cell["packetSnippet"] = packet_snippet
    shots = cell.setdefault("screenshots", {"guest": None, "gui": None})
    if guest_screenshot is not None:
        shots["guest"] = guest_screenshot
    if gui_screenshot is not None:
        shots["gui"] = gui_screenshot
    if notes is not None:
        cell["notes"] = notes
    cell["updatedAt"] = utc_now_iso()


def save_results_and_history(
    catalog: Dict[str, Any],
    results_doc: Dict[str, Any],
    results_path: Path,
    history_path: Optional[Path] = None,
    *,
    write_snapshot: bool = False,
    max_history: int = 50,
) -> None:
    """Atomically write results.json and append/update history.json."""
    recompute_summary(catalog, results_doc)
    validate_results(catalog, results_doc)

    results_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = results_path.with_suffix(".json.tmp")
    tmp_path.write_text(json.dumps(results_doc, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp_path, results_path)

    rel_results_file = results_path.name
    if write_snapshot:
        runs_dir = results_path.parent / "runs"
        runs_dir.mkdir(parents=True, exist_ok=True)
        snap_name = f"{results_doc['runId']}.json"
        (runs_dir / snap_name).write_text(json.dumps(results_doc, indent=2) + "\n", encoding="utf-8")
        rel_results_file = f"runs/{snap_name}"

    if history_path is None:
        return

    history: Dict[str, Any] = {"schemaVersion": 1, "runs": []}
    if history_path.is_file():
        try:
            loaded = json.loads(history_path.read_text(encoding="utf-8"))
            if isinstance(loaded, dict) and isinstance(loaded.get("runs"), list):
                history = loaded
        except (OSError, json.JSONDecodeError):
            pass

    counts = results_doc["summary"]["counts"]
    entry = {
        "runId": results_doc["runId"],
        "timestamp": results_doc["timestamp"],
        "gitSha": results_doc.get("gitSha", "unknown"),
        "gitBranch": results_doc.get("gitBranch", "unknown"),
        "label": results_doc.get("label", results_doc["runId"]),
        "resultsFile": rel_results_file,
        "summary": {
            "pass": counts["pass"],
            "fail": counts["fail"],
            "skip": counts["skip"],
            "untested": counts["untested"],
            "planned": counts["planned"],
            "applicable": results_doc["summary"]["applicableCells"],
            "passRate": results_doc["summary"]["passRate"],
        },
    }

    runs = [r for r in history["runs"] if r.get("runId") != entry["runId"]]
    runs.insert(0, entry)
    history["runs"] = runs[:max_history]

    tmp_hist = history_path.with_suffix(".json.tmp")
    tmp_hist.write_text(json.dumps(history, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp_hist, history_path)


# ---------------------------------------------------------------------------
# swift test log parser (XCTest + Swift Testing formats)
# ---------------------------------------------------------------------------

_XCTEST_CASE_RE = re.compile(
    r"Test Case '-\[(?:(?P<module>[^.\s]+)\.)?(?P<suite>[^\s\]]+)\s+(?P<method>[^\]]+)\]' "
    r"(?P<outcome>passed|failed|skipped) \((?P<secs>[0-9.]+) seconds\)"
)
_XCTEST_LINUX_RE = re.compile(
    r"Test Case '(?P<suite>[A-Za-z0-9_]+)\.(?P<method>[A-Za-z0-9_]+)' "
    r"(?P<outcome>passed|failed|skipped) \((?P<secs>[0-9.]+) seconds\)"
)
# The end of a Swift Testing line, such as " with 2 issues (including 1 known issue)."
_SWIFT_TESTING_END = r"(?:\s+after\s+(?P<secs>[0-9.]+)\s+seconds)?(?:\s+with\s+[^.]+)?\.\s*$"
_SWIFT_TESTING_SUITE_RE = re.compile(
    r"^\s*\S+\s+Suite\s+(?:\"([^\"]+)\"|'([^']+)'|(\S+))\s+"
    r"(started|passed|failed)" + _SWIFT_TESTING_END
)
_SWIFT_TESTING_CASE_RE = re.compile(
    r"^\s*(?P<icon>\S+)\s+Test\s+(?P<name>\"[^\"]+\"|'[^']+'|\S+)(?:\s+with\s+\d+\s+test\s+cases?)?\s+"
    r"(?P<outcome>passed|failed|skipped)" + _SWIFT_TESTING_END
)

_XCTEST_STARTED_RE = re.compile(
    r"Test Case '(?:-\[(?:[^.\s]+\.)?(?P<suite>[^\s\]]+)\s+(?P<method>[^\]]+)\]"
    r"|(?P<suite2>[A-Za-z0-9_]+)\.(?P<method2>[A-Za-z0-9_]+))' started"
)
_SWIFT_TESTING_RUN_RE = re.compile(r"^\s*\S+\s+Test run (?:(started)\.|with \d+ tests?\b.*\b(?:passed|failed) after )")
_XCTEST_RUN_RE = re.compile(r"^Test Suite '[^']+' (started|passed|failed) at ")
_SWIFTPM_CRASH_RE = re.compile(r"^error: .*unexpected signal", re.IGNORECASE)


def swift_test_log_is_complete(log_text: str) -> bool:
    """Whether every test run in a `swift test` log reached its end. False for a crash or a failed build."""
    swift_testing = xctest = 0
    found_run = False
    for line in log_text.splitlines():
        if _SWIFTPM_CRASH_RE.search(line):
            return False
        if m := _SWIFT_TESTING_RUN_RE.search(line):
            found_run = True
            swift_testing += 1 if m.group(1) else -1
        elif m := _XCTEST_RUN_RE.search(line):
            found_run = True
            xctest += 1 if m.group(1) == "started" else -1
    return found_run and swift_testing <= 0 and xctest <= 0


def parse_swift_test_log(log_text: str) -> Dict[str, Dict[str, Any]]:
    """Parse XCTest and Swift Testing log output into per-suite aggregates.

    A suite or XCTest case that started and never finished counts as failed: the process died in it.
    """
    suites: Dict[str, Dict[str, Any]] = {}
    current_swift_suite = "SwiftTesting"
    open_suites: Counter[str] = Counter()
    open_cases: Dict[Tuple[str, str], str] = {}

    def ensure_suite(suite_name: str) -> Dict[str, Any]:
        return suites.setdefault(
            suite_name,
            {
                "suite": suite_name,
                "passed": 0,
                "failed": 0,
                "skipped": 0,
                "durationMs": 0.0,
                "cases": [],
                "failureLines": [],
            },
        )

    def record(suite_name: str, case_name: str, outcome: str, secs: float, raw_line: str) -> None:
        agg = ensure_suite(suite_name)
        if outcome == "passed":
            agg["passed"] += 1
        elif outcome == "failed":
            agg["failed"] += 1
            agg["failureLines"].append(raw_line.strip())
        else:
            agg["skipped"] += 1
        open_cases.pop((suite_name, case_name), None)
        agg["durationMs"] = round(agg["durationMs"] + secs * 1000.0, 2)
        agg["cases"].append({"name": case_name, "outcome": outcome, "durationMs": round(secs * 1000.0, 2)})

    for line in log_text.splitlines():
        m0 = _XCTEST_STARTED_RE.search(line)
        if m0:
            case = (m0.group("suite") or m0.group("suite2"), m0.group("method") or m0.group("method2"))
            open_cases[case] = line.strip()
            continue

        m = _XCTEST_CASE_RE.search(line)
        if m:
            record(m.group("suite"), m.group("method"), m.group("outcome"), float(m.group("secs")), line)
            continue

        m2 = _XCTEST_LINUX_RE.search(line)
        if m2:
            record(m2.group("suite"), m2.group("method"), m2.group("outcome"), float(m2.group("secs")), line)
            continue

        ms = _SWIFT_TESTING_SUITE_RE.search(line)
        if ms:
            suite_name = ms.group(1) or ms.group(2) or ms.group(3)
            state = ms.group(4)
            if suite_name:
                if state == "started":
                    current_swift_suite = suite_name
                    open_suites[suite_name] += 1
                elif state in ("passed", "failed"):
                    open_suites[suite_name] -= 1
                    agg = ensure_suite(suite_name)
                    secs = float(ms.group("secs")) if ms.group("secs") else 0.0
                    if state == "passed":
                        # Suites run at the same time and a test's line does not name its suite, so a
                        # failure counted here belongs to another one.
                        agg["failed"] = 0
                        agg["failureLines"] = []
                        if agg["passed"] == 0:
                            agg["passed"] = 1
                            agg["durationMs"] = round(secs * 1000.0, 2)
                    elif state == "failed":
                        if agg["failed"] == 0:
                            agg["failed"] = 1
                        agg["failureLines"].append(line.strip())
                        if agg["durationMs"] == 0.0:
                            agg["durationMs"] = round(secs * 1000.0, 2)
            continue

        mc = _SWIFT_TESTING_CASE_RE.search(line)
        if mc:
            secs = float(mc.group("secs")) if mc.group("secs") else 0.0
            case_name = mc.group("name").strip("\"'")
            record(current_swift_suite, case_name, mc.group("outcome"), secs, line)

    for suite_name, count in open_suites.items():
        if count > 0:
            agg = ensure_suite(suite_name)
            agg["failed"] += 1
            agg["failureLines"].append(f'Suite "{suite_name}" started and never finished.')
    for (suite_name, _), started_line in open_cases.items():
        agg = ensure_suite(suite_name)
        agg["failed"] += 1
        agg["failureLines"].append(f"Never finished: {started_line}")

    return suites


def import_swift_test_log(
    catalog: Dict[str, Any],
    results_doc: Dict[str, Any],
    log_text: str,
    *,
    target_id: Optional[str] = None,
) -> Dict[str, Any]:
    """Map parsed `swift test` suites onto catalog host cells in results_doc."""
    target = target_id or detect_host_target()
    valid_targets = {t["id"] for t in catalog["targets"]}
    if target not in valid_targets:
        raise ValueError(f"Unknown target '{target}'")

    suites = parse_swift_test_log(log_text)
    updated_tests: List[str] = []

    for test in catalog["tests"]:
        if target not in test["targets"]:
            continue
        if test.get("defaultStatus") == "planned":
            continue
        filters = test.get("swiftTestFilters") or []
        if not filters:
            continue

        def _norm(s: str) -> str:
            return re.sub(r"[^a-z0-9]+", "", s.lower())

        matched_suites: List[Dict[str, Any]] = []
        for suite_name, agg in suites.items():
            sn_norm = _norm(suite_name)
            for flt in filters:
                flt_norm = _norm(flt)
                flt_stem = flt_norm[:-5] if flt_norm.endswith("tests") and len(flt_norm) > 7 else flt_norm
                if (
                    flt.lower() in suite_name.lower()
                    or suite_name.lower() in flt.lower()
                    or (flt_norm and (flt_norm in sn_norm or sn_norm in flt_norm))
                    or (flt_stem and flt_stem in sn_norm)
                ):
                    matched_suites.append(agg)
                    break

        if not matched_suites:
            continue

        total_passed = sum(s["passed"] for s in matched_suites)
        total_failed = sum(s["failed"] for s in matched_suites)
        total_skipped = sum(s["skipped"] for s in matched_suites)
        total_ms = sum(s["durationMs"] for s in matched_suites)

        if total_failed > 0:
            status = "fail"
        elif total_passed > 0:
            status = "pass"
        else:
            status = "skip"

        suite_summary_lines = [
            f"{s['suite']}: {s['passed']} passed, {s['failed']} failed, {s['skipped']} skipped ({s['durationMs']}ms)"
            for s in matched_suites
        ]
        failure_lines = [ln for s in matched_suites for ln in s["failureLines"]]

        update_cell(
            results_doc,
            test["id"],
            target,
            status=status,
            duration_ms=total_ms,
            command=f"swift test --filter '{'|'.join(filters)}'",
            stdout="\n".join(suite_summary_lines),
            stderr="\n".join(failure_lines),
            notes=f"Imported from swift test log ({total_passed} passed, {total_failed} failed, {total_skipped} skipped).",
        )
        updated_tests.append(test["id"])

    recompute_summary(catalog, results_doc)
    return {
        "target": target,
        "parsedSuites": len(suites),
        "updatedTests": updated_tests,
        "complete": swift_test_log_is_complete(log_text),
    }
