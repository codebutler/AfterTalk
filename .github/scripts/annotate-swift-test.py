#!/usr/bin/env python3
"""Stream a build/test command and emit GitHub Actions annotations & step summaries.

Designed for AfterTalk's SwiftPM, Swift Testing, XCTest, Node/WASI proof, and
headless Wayland (Sway) CI jobs. Zero third-party dependencies (Python 3 stdlib).

Key problem solved:
  Swift Testing prints bare file basenames in failure lines, e.g.:
    ✘ Test "..." recorded an issue at ConcurrentSessionTests.swift:527:9: ...
  GitHub Actions cannot map a bare basename to a PR diff file. This script
  indexes repository files (`git ls-files`) and resolves basenames and
  workspace-prefixed absolute paths into exact repo-relative POSIX paths before
  emitting `::error` / `::warning` workflow commands and a Markdown summary to
  `$GITHUB_STEP_SUMMARY`.
"""

from __future__ import annotations

import argparse
import dataclasses
import os
import queue
import re
import signal
import subprocess
import sys
import threading
import urllib.parse
from collections import defaultdict, deque
from pathlib import Path
from typing import Iterable, Sequence

# ---------------------------------------------------------------------------
# Constants & Compiled Regexes
# ---------------------------------------------------------------------------

ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07]*\x07")

# Known GitHub Actions workspace prefixes (macOS, Linux, container, self-hosted).
WORKSPACE_PREFIX_RE = re.compile(
    r"^/(?:Users/runner/work/[^/]+/[^/]+"
    r"|home/runner/work/[^/]+/[^/]+"
    r"|__w/[^/]+/[^/]+"
    r"|github/workspace)/(.+)$"
)

# Paths inside build directories should not produce noisy external warnings.
BUILD_ARTIFACT_PREFIXES = (
    ".build/",
    ".build-wasm/",
    "DerivedData/",
)

# --- Swift Testing patterns ---
# Swift Testing prints standard Unicode symbols (`✔`, `✘`, `◇`, `↳`) on Linux
# and SF Symbols Private Use Area codepoints (`\U0010105b`, `\U001007c8`,
# `\U00100135`, etc.) on macOS.
_ST_SYM = r"[✘×✔√◇\U00100000-\U0010FFFF]"

# Examples:
#   ✘ Test "Binding verification..." recorded an issue at ConcurrentSessionTests.swift:527:9: Expectation failed: ...
#   ✘ Test "Foo" with 1 argument ... recorded an issue at FooTests.swift:12:5: ...
#   ✘ Test "Foo" recorded an issue with 1 argument ... at FooTests.swift:12:5: ...
#   ✘ Test bar() recorded an issue at FooTests.swift:12:5: ...
#   ✘ Test "Foo" recorded a known issue at FooTests.swift:12:5: ...
SWIFT_TESTING_ISSUE_RE = re.compile(
    rf"^\s*{_ST_SYM}\s+Test\s+(?:\"((?:[^\"\\]|\\.)+)\"|(\S+))"
    r"(?:\s+with\s+.*?)?\s+recorded\s+(an|a\s+known)\s+issue"
    r"(?:\s+with\s+.*?)?\s+at\s+(.+?):(\d+):(\d+):\s*(.+)$"
)

# Swift Testing continuation detail lines immediately following an issue:
#   ↳ Expectation failed: ...   (Linux / Unicode)
#   􀄵  Expectation failed: ...  (macOS SF Symbol U+100135)
SWIFT_TESTING_DETAIL_RE = re.compile(r"^\s*(?:↳|\U00100135)\s+(.+)$")

# Swift Testing per-test pass/fail lines:
#   ✔ Test "Name" passed after 0.001 seconds.
#   􁁛  Test foo() passed after 0.001 seconds.
#   ✘ Test "Name" failed after 0.123 seconds with 1 issue.
SWIFT_TESTING_TEST_PASS_RE = re.compile(
    rf"^\s*{_ST_SYM}\s+Test\s+(?:\"((?:[^\"\\]|\\.)+)\"|(\S+))(?:\s+with\s+.*?)?\s+passed\b"
)
SWIFT_TESTING_TEST_FAIL_RE = re.compile(
    rf"^\s*{_ST_SYM}\s+Test\s+(?:\"((?:[^\"\\]|\\.)+)\"|(\S+))(?:\s+with\s+.*?)?\s+failed\s+after\s+([0-9.]+)\s+seconds(?:\s+with\s+(\d+)\s+issues?)?\.?"
)

# Swift Testing overall run summary:
#   ✔ Test run with 1234 tests in 89 suites passed after 12.345 seconds.
#   􁁛  Test run with 755 tests in 21 suites passed after 0.656 seconds.
#   ✘ Test run with 1234 tests in 89 suites failed after 12.345 seconds with 2 issues.
#   ✔ Test run with 12 tests passed after 0.100 seconds.
SWIFT_TESTING_SUMMARY_RE = re.compile(
    rf"^\s*({_ST_SYM})\s+Test run with\s+(\d+)\s+tests?"
    r"(?:\s+in\s+(\d+)\s+suites?)?\s+(passed|failed)\s+after\s+([0-9.]+)\s+seconds"
    r"(?:\s+with\s+(\d+)\s+issues?)?"
)

# --- XCTest patterns ---
# macOS: /path/FooTests.swift:42: error: -[Module.FooTests testBar] : XCTAssertEqual failed: ...
# Linux: /path/FooTests.swift:42: error: FooTests.testBar : XCTAssertEqual failed: ...
XCTEST_FAILURE_RE = re.compile(
    r"^\s*(.+?):(\d+):(?:(\d+):)?\s+error:\s+(-\[[^\]]+\]|[A-Za-z_][A-Za-z0-9_.]*\.[A-Za-z_][A-Za-z0-9_]*)\s*:\s*(.+)$"
)

# Test Case '-[Module.FooTests testBar]' passed (0.001 seconds).
# Test Case 'FooTests.testBar' failed (0.123 seconds)
XCTEST_CASE_RESULT_RE = re.compile(
    r"^\s*Test Case\s+'([^']+)'\s+(passed|failed)\s+\(([0-9.]+)\s+seconds\)\.?"
)

# Executed 42 tests, with 2 failures (0 unexpected) in 1.234 (1.250) seconds
XCTEST_SUMMARY_RE = re.compile(
    r"^\s*Executed\s+(\d+)\s+tests?,\s+with\s+(\d+)\s+failures?\s+\((\d+)\s+unexpected\)\s+in\s+([0-9.]+)"
)

# --- Fatal errors, assertions & signal crashes ---
# File-prefixed fatal error:
#   Sources/AppleTalkCore/DDP.swift:123: Fatal error: Index out of range
#   Swift/ContiguousArrayBuffer.swift:690: Fatal error: Index out of range
FATAL_PREFIXED_RE = re.compile(
    r"^\s*(.+?):(\d+):(?:(\d+):)?\s+(Fatal error|Precondition failed|Assertion failed):\s*(.+)$"
)

# Suffix file/line fatal error:
#   Fatal error: Unexpectedly found nil: file Sources/AFPClient/Session.swift, line 88
#   Assertion failed: bad state: file Foo.swift, line 42
FATAL_SUFFIX_RE = re.compile(
    r"^\s*(?:Thread\s+\d+:\s+)?(Fatal error|Precondition failed|Assertion failed):\s*(.+?):\s*file\s+(.+?),\s*line\s+(\d+)\s*$"
)

# Bare fatal error (no file/line):
FATAL_BARE_RE = re.compile(
    r"^\s*(?:Thread\s+\d+:\s+)?(Fatal error|Precondition failed|Assertion failed):\s*(.+)$"
)

# Signal exit / crash lines from SwiftPM or OS runtime:
SIGNAL_EXIT_RE = re.compile(
    r"(?:exited with (?:unexpected )?signal(?: code)?\s+(\d+)"
    r"|Test process exited with signal\s+(\d+)"
    r"|Segmentation fault(?:\s*\(core dumped\))?"
    r"|Abort trap:\s*\d+"
    r"|Bus error:\s*\d+"
    r"|Illegal instruction(?::\s*\d+)?)",
    re.IGNORECASE,
)

# --- Runtime Sanitizer patterns (TSan / ASan / UBSan) ---
SANITIZER_KINDS = {"TSan", "ASan", "UBSan"}
# TSan:  WARNING: ThreadSanitizer: data race (pid=12345)
# ASan:  ==12345==ERROR: AddressSanitizer: heap-buffer-overflow on address 0x...
# UBSan: ==12345==ERROR: UndefinedBehaviorSanitizer: stack-overflow on address 0x...
SANITIZER_HEADER_RE = re.compile(
    r"^\s*(?:==\d+==ERROR:\s+(AddressSanitizer|UndefinedBehaviorSanitizer)|WARNING:\s+(ThreadSanitizer)):\s+(.+)$"
)

# UBSan inline runtime error:
#   /path/to/File.swift:42:9: runtime error: signed integer overflow: ...
UBSAN_RUNTIME_RE = re.compile(
    r"^\s*(?:file://)?(.+?\.(?:swift|c|cc|cpp|cxx|h|hpp|m|mm)):(\d+):(?:(\d+):)?\s+runtime error:\s+(.+)$"
)

# Sanitizer summary line with optional file:line:
#   SUMMARY: ThreadSanitizer: data race /path/Foo.swift:42 in Bar.baz()
#   SUMMARY: AddressSanitizer: heap-buffer-overflow /path/Foo.cpp:12:5 in fn
#   SUMMARY: UndefinedBehaviorSanitizer: stack-overflow Foo.swift:195 in fn
SANITIZER_SUMMARY_RE = re.compile(
    r"^\s*SUMMARY:\s+(ThreadSanitizer|AddressSanitizer|UndefinedBehaviorSanitizer):\s+(.+?)(?:\s+([^\s:]+?\.(?:swift|c|cc|cpp|cxx|h|hpp|m|mm)):(\d+)(?::(\d+))?(?:\s+in\s+.+)?)?\s*$"
)

# --- Swift / C / C++ / Obj-C compiler errors & warnings ---
COMPILER_DIAG_RE = re.compile(
    r"^\s*(?:file://)?(.+?\.(?:swift|c|cc|cpp|cxx|h|hpp|m|mm|S|s)):(\d+):(?:(\d+):)?\s+(?:fatal\s+)?(error|warning):\s+(.+)$"
)

# --- Node / WASI proof patterns (scripts/wasm/test/*.mjs & scripts/build-wasm.sh) ---
WASI_PASS_RE = re.compile(r"^\s*\d+ms\s+PASS\s+(.+)$")
WASI_FAIL_RE = re.compile(r"^\s*\d+ms\s+FAIL\s+(.+?):\s+(.+)$")
NODE_STACK_FRAME_RE = re.compile(
    r"^\s*at\s+(?:async\s+)?(?:.+?\s+\()?(?:file://)?([^()\s]+?\.(?:mjs|js|cjs|ts)):(\d+):(\d+)\)?\s*$"
)
NODE_LOCATION_HEADER_RE = re.compile(
    r"^\s*(?:file://)?([^:\s]+?\.(?:mjs|js|cjs|ts)):(\d+)\s*$"
)
NODE_ERROR_LINE_RE = re.compile(
    r"^\s*(AssertionError(?:\s*\[[^\]]+\])?|SyntaxError|TypeError|ReferenceError|RangeError|RuntimeError):\s+(.+)$"
)
WASM_SIZE_ERROR_RE = re.compile(r"^\s*(AfterTalkEmbed\.wasm is \d+ bytes raw: .+)$")

# --- Headless Wayland (Sway) proof patterns (scripts/test-wayland-headless.sh) ---
WAYLAND_PASS_RE = re.compile(r"^\s*PASS:\s+(.+)$")
WAYLAND_FAIL_RE = re.compile(r"^\s*FAIL:\s+(.+)$")
SCRIPT_ERROR_RE = re.compile(r"^\s*Error:\s+(.+)$")


# ---------------------------------------------------------------------------
# Data Models
# ---------------------------------------------------------------------------

@dataclasses.dataclass(frozen=True)
class Diagnostic:
    """A single parsed error, warning, crash, or test failure."""

    level: str  # "error" or "warning"
    kind: str  # e.g. "Swift Testing", "XCTest", "Compiler", "Crash", "WASI Proof", "Wayland Proof"
    title: str
    message: str
    file: str | None = None  # Repo-relative POSIX path, or None if unresolved/external
    raw_file: str | None = None  # Original path/basename as printed in log
    line: int | None = None
    col: int | None = None
    context: str = ""  # Test name, suite name, or phase

    def location_display(self) -> str:
        target = self.file or self.raw_file
        if not target:
            return "—"
        if self.line is not None and self.col is not None:
            return f"{target}:{self.line}:{self.col}"
        if self.line is not None:
            return f"{target}:{self.line}"
        return target

    def dedupe_key(self) -> tuple[str, str | None, int | None, int | None, str, str]:
        return (self.level, self.file or self.raw_file, self.line, self.col, self.title, self.message)


@dataclasses.dataclass
class RunStats:
    """Aggregate pass/fail counts parsed from test and proof output."""

    swift_testing_total: int | None = None
    swift_testing_suites: int | None = None
    swift_testing_issues: int = 0
    swift_testing_duration: str | None = None
    swift_testing_passed_flag: bool | None = None
    swift_testing_case_passes: int = 0
    swift_testing_case_fails: int = 0
    swift_testing_known_issues: int = 0

    xctest_case_passes: int = 0
    xctest_case_fails: int = 0

    proof_passes: int = 0
    proof_fails: int = 0


# ---------------------------------------------------------------------------
# Repo Path Index & Resolution
# ---------------------------------------------------------------------------

class RepoPathIndex:
    """Maps bare basenames and workspace-prefixed paths to repo-relative POSIX paths."""

    def __init__(self, repo_root: Path, tracked_files: Iterable[str]) -> None:
        self.repo_root = repo_root.resolve()
        self.repo_root_posix = self.repo_root.as_posix().rstrip("/")
        self.all_files: set[str] = set()
        self.by_basename: dict[str, list[str]] = defaultdict(list)

        for raw in tracked_files:
            rel = raw.strip().replace("\\", "/").lstrip("./")
            if not rel:
                continue
            if rel not in self.all_files:
                self.all_files.add(rel)
                self.by_basename[os.path.basename(rel)].append(rel)

        for candidates in self.by_basename.values():
            candidates.sort()

    @classmethod
    def from_repo(cls, repo_root: Path | None = None) -> "RepoPathIndex":
        root = repo_root or detect_repo_root()
        files = list_repo_files(root)
        return cls(root, files)

    def resolve(
        self,
        raw_path: str,
        *,
        prefer_tests: bool = False,
        hint: str | None = None,
        workspace_env: str | None = None,
    ) -> str | None:
        """Resolve a raw path or basename to a unique repo-relative POSIX path.

        Returns None if the path is outside the repository (e.g. stdlib or
        `.build/checkouts/...`), unknown, or genuinely ambiguous.
        """
        if not raw_path:
            return None

        cleaned = raw_path.strip()
        if cleaned.startswith("file://"):
            cleaned = urllib.parse.unquote(cleaned[len("file://") :])
        cleaned = cleaned.replace("\\", "/")

        # Normalize leading "./"
        while cleaned.startswith("./"):
            cleaned = cleaned[2:]

        # 1. Exact match in tracked files.
        if cleaned in self.all_files:
            return cleaned

        # 2. Strip known absolute workspace prefixes.
        prefixes: list[str] = [self.repo_root_posix]
        cwd_posix = Path.cwd().resolve().as_posix().rstrip("/")
        if cwd_posix not in prefixes:
            prefixes.append(cwd_posix)
        gh_ws = workspace_env if workspace_env is not None else os.environ.get("GITHUB_WORKSPACE")
        if gh_ws:
            gh_posix = gh_ws.replace("\\", "/").rstrip("/")
            if gh_posix and gh_posix not in prefixes:
                prefixes.append(gh_posix)

        rel_candidate: str | None = None
        for prefix in prefixes:
            if cleaned.startswith(prefix + "/"):
                rel_candidate = cleaned[len(prefix) + 1 :]
                break

        if rel_candidate is None:
            m = WORKSPACE_PREFIX_RE.match(cleaned)
            if m:
                rel_candidate = m.group(1)

        if rel_candidate is not None:
            rel_candidate = os.path.normpath(rel_candidate).replace("\\", "/")
            if rel_candidate.startswith("..") or rel_candidate.startswith(BUILD_ARTIFACT_PREFIXES):
                return None
            if rel_candidate in self.all_files:
                return rel_candidate
            # Allow untracked workspace files (e.g., generated) if they actually exist on disk.
            if (self.repo_root / rel_candidate).is_file():
                return rel_candidate
            return None

        # Reject other absolute paths (e.g., /usr/include/..., /Applications/Xcode.app/...).
        if cleaned.startswith("/"):
            return None

        # Reject build-artifact relative paths.
        if cleaned.startswith(BUILD_ARTIFACT_PREFIXES):
            return None

        # 3. Partial relative path suffix match (e.g. AppleTalkCoreTests/FooTests.swift).
        if "/" in cleaned:
            suffix = "/" + cleaned
            suffix_matches = [p for p in self.all_files if p.endswith(suffix)]
            if len(suffix_matches) == 1:
                return suffix_matches[0]
            return None

        # 4. Bare basename lookup (Swift Testing prints `ConcurrentSessionTests.swift`).
        candidates = self.by_basename.get(cleaned, [])
        if not candidates:
            return None
        if len(candidates) == 1:
            return candidates[0]

        # Disambiguate duplicate basenames using context.
        filtered = candidates
        if prefer_tests:
            test_only = [c for c in filtered if c.startswith("Tests/")]
            if len(test_only) == 1:
                return test_only[0]
            if test_only:
                filtered = test_only

        if hint:
            hint_lower = hint.lower()
            hint_matches = [c for c in filtered if hint_lower in c.lower()]
            if len(hint_matches) == 1:
                return hint_matches[0]

        # Still ambiguous — return None rather than pointing at the wrong file.
        return None


def detect_repo_root() -> Path:
    try:
        out = subprocess.check_output(
            ["git", "rev-parse", "--show-toplevel"],
            stderr=subprocess.DEVNULL,
            text=True,
        ).strip()
        if out:
            return Path(out)
    except (OSError, subprocess.CalledProcessError):
        pass
    return Path.cwd()


def list_repo_files(repo_root: Path) -> list[str]:
    try:
        out = subprocess.check_output(
            ["git", "-C", str(repo_root), "ls-files"],
            stderr=subprocess.DEVNULL,
            text=True,
        )
        files = [line for line in out.splitlines() if line.strip()]
        if files:
            return files
    except (OSError, subprocess.CalledProcessError):
        pass

    # Fallback walk if `.git` is unavailable.
    skip_dirs = {".git", ".build", ".build-wasm", "DerivedData", "node_modules"}
    result: list[str] = []
    for dirpath, dirnames, filenames in os.walk(repo_root):
        dirnames[:] = [d for d in dirnames if d not in skip_dirs]
        rel_dir = Path(dirpath).relative_to(repo_root)
        for name in filenames:
            rel = (rel_dir / name).as_posix()
            result.append(rel.lstrip("./"))
    return result


# ---------------------------------------------------------------------------
# Escaping & Formatting Helpers
# ---------------------------------------------------------------------------

def strip_ansi(text: str) -> str:
    return ANSI_RE.sub("", text)


def escape_gha_data(value: str) -> str:
    """Percent-escape a GitHub Actions workflow command message body."""
    return (
        value.replace("%", "%25")
        .replace("\r", "%0D")
        .replace("\n", "%0A")
    )


def escape_gha_property(value: str) -> str:
    """Percent-escape a GitHub Actions workflow command property value."""
    return (
        escape_gha_data(value)
        .replace(":", "%3A")
        .replace(",", "%2C")
    )


def format_gha_command(diag: Diagnostic) -> str:
    """Format a Diagnostic as a GitHub Actions `::error` or `::warning` command."""
    level = "warning" if diag.level == "warning" else "error"
    props: list[str] = []
    if diag.file:
        props.append(f"file={escape_gha_property(diag.file)}")
        if diag.line is not None and diag.line > 0:
            props.append(f"line={diag.line}")
            if diag.col is not None and diag.col > 0:
                props.append(f"col={diag.col}")
    if diag.title:
        props.append(f"title={escape_gha_property(diag.title)}")

    message = diag.message
    # If we could not pin the annotation to a repo file, preserve the raw location
    # inside the message so the reader still sees where it came from.
    if not diag.file and diag.raw_file:
        loc = diag.location_display()
        if loc not in message:
            message = f"{loc}: {message}"

    prop_str = f" {','.join(props)}" if props else ""
    return f"::{level}{prop_str}::{escape_gha_data(message)}"


def escape_md_cell(text: str, max_len: int = 320) -> str:
    """Escape text for safe inclusion inside a GFM Markdown table cell."""
    cleaned = text.strip()
    if len(cleaned) > max_len:
        cleaned = cleaned[: max_len - 1].rstrip() + "…"
    cleaned = cleaned.replace("|", "\\|")
    cleaned = cleaned.replace("\r\n", "\n").replace("\r", "\n").replace("\n", "<br>")
    return cleaned


def truncate(text: str, max_len: int) -> str:
    if len(text) <= max_len:
        return text
    return text[: max_len - 1].rstrip() + "…"


# ---------------------------------------------------------------------------
# Streaming Output Parser
# ---------------------------------------------------------------------------

class OutputParser:
    """Incremental line-by-line parser for Swift/XCTest/Compiler/WASI/Wayland logs."""

    def __init__(self, path_index: RepoPathIndex, *, workspace_env: str | None = None) -> None:
        self.path_index = path_index
        self.workspace_env = workspace_env
        self.diagnostics: list[Diagnostic] = []
        self.stats = RunStats()
        self.tail_lines: deque[str] = deque(maxlen=30)

        # Pending multi-line states
        self._pending_swift_testing_idx: int | None = None
        self._pending_swift_testing_details: list[str] = []
        self._pending_node_fail_idx: int | None = None
        self._pending_node_error_idx: int | None = None
        self._recent_node_loc: tuple[str, int, int] | None = None  # (raw_file, line, line_counter)
        self._line_counter: int = 0
        self._script_errors: list[Diagnostic] = []
        self._node_errors: list[Diagnostic] = []

        # Track test names that already emitted detailed issue diagnostics so a
        # trailing `Test "..." failed after ...` line does not duplicate them.
        self._swift_testing_tests_with_issues: set[str] = set()
        self._xctest_cases_with_failures: set[str] = set()

    def _resolve(
        self,
        raw_path: str,
        *,
        prefer_tests: bool = False,
        hint: str | None = None,
    ) -> str | None:
        return self.path_index.resolve(
            raw_path,
            prefer_tests=prefer_tests,
            hint=hint,
            workspace_env=self.workspace_env,
        )

    def _flush_pending_swift_testing(self) -> None:
        if self._pending_swift_testing_idx is None:
            return
        if self._pending_swift_testing_details:
            idx = self._pending_swift_testing_idx
            orig = self.diagnostics[idx]
            extra = "\n".join(self._pending_swift_testing_details[:5])
            combined = f"{orig.message}\n{extra}"
            self.diagnostics[idx] = dataclasses.replace(orig, message=truncate(combined, 1000))
        self._pending_swift_testing_idx = None
        self._pending_swift_testing_details = []

    def feed_line(self, raw_line: str) -> None:
        self._line_counter += 1
        line = strip_ansi(raw_line).rstrip("\r\n")
        stripped = line.strip()
        if stripped:
            self.tail_lines.append(line)

        # 1. Continuation lines for a pending Swift Testing issue (`↳ ...`).
        if self._pending_swift_testing_idx is not None:
            m_detail = SWIFT_TESTING_DETAIL_RE.match(line)
            if m_detail:
                self._pending_swift_testing_details.append(m_detail.group(1).strip())
                return
            self._flush_pending_swift_testing()

        # 2. Stack frames for a pending Node/WASI failure.
        if self._pending_node_fail_idx is not None or self._pending_node_error_idx is not None:
            m_frame = NODE_STACK_FRAME_RE.match(line)
            if m_frame:
                raw_file, line_s, col_s = m_frame.group(1), m_frame.group(2), m_frame.group(3)
                resolved = self._resolve(raw_file)
                if resolved:
                    if self._pending_node_fail_idx is not None:
                        target_list = self.diagnostics
                        target_idx = self._pending_node_fail_idx
                    else:
                        target_list = self._node_errors
                        assert self._pending_node_error_idx is not None
                        target_idx = self._pending_node_error_idx
                    orig = target_list[target_idx]
                    # Prefer the first non-harness repo file (e.g. two-stations.mjs),
                    # falling back to harness.mjs if no proof script frame is found yet.
                    if orig.file is None or (
                        orig.file.endswith("/harness.mjs") and not resolved.endswith("/harness.mjs")
                    ):
                        target_list[target_idx] = dataclasses.replace(
                            orig,
                            file=resolved,
                            raw_file=raw_file,
                            line=int(line_s),
                            col=int(col_s),
                        )
                return
            elif stripped and not line.startswith("    "):
                # Non-stack line ends the pending Node error trace.
                self._pending_node_fail_idx = None
                self._pending_node_error_idx = None

        if not stripped:
            return

        # Remember `path/to/file.js:42` header printed by `node --check` before SyntaxError.
        m_node_hdr = NODE_LOCATION_HEADER_RE.match(line)
        if m_node_hdr:
            self._recent_node_loc = (m_node_hdr.group(1), int(m_node_hdr.group(2)), self._line_counter)
            return

        # 3. Swift Testing summary line.
        m_st_sum = SWIFT_TESTING_SUMMARY_RE.match(line)
        if m_st_sum:
            # On Linux, `swift test` runs each test target on its own, with a summary line for each.
            stats = self.stats
            symbol, total_s, suites_s, outcome, duration_s, issues_s = m_st_sum.groups()
            stats.swift_testing_total = (stats.swift_testing_total or 0) + int(total_s)
            if suites_s is not None:
                stats.swift_testing_suites = (stats.swift_testing_suites or 0) + int(suites_s)
            stats.swift_testing_duration = f"{float(stats.swift_testing_duration or 0) + float(duration_s):.3f}"
            stats.swift_testing_passed_flag = stats.swift_testing_passed_flag is not False and outcome == "passed"
            if issues_s is not None:
                stats.swift_testing_issues = (stats.swift_testing_issues or 0) + int(issues_s)
            return

        # 4. Swift Testing recorded issue (error or known issue).
        m_st_issue = SWIFT_TESTING_ISSUE_RE.match(line)
        if m_st_issue:
            quoted_name, bare_name, issue_kind, raw_file, line_s, col_s, msg = m_st_issue.groups()
            test_name = quoted_name or bare_name or "Swift Test"
            if issue_kind.startswith("a known"):
                self.stats.swift_testing_known_issues += 1
                return
            resolved = self._resolve(raw_file, prefer_tests=True, hint=test_name)
            diag = Diagnostic(
                level="error",
                kind="Swift Testing",
                title=f"Swift Testing: {truncate(test_name, 140)}",
                message=msg.strip(),
                file=resolved,
                raw_file=raw_file,
                line=int(line_s),
                col=int(col_s),
                context=test_name,
            )
            self.diagnostics.append(diag)
            self._swift_testing_tests_with_issues.add(test_name)
            self._pending_swift_testing_idx = len(self.diagnostics) - 1
            self._pending_swift_testing_details = []
            return

        # 5. Swift Testing individual test pass / fail.
        if SWIFT_TESTING_TEST_PASS_RE.match(line):
            self.stats.swift_testing_case_passes += 1
            return

        m_st_fail = SWIFT_TESTING_TEST_FAIL_RE.match(line)
        if m_st_fail:
            quoted_name, bare_name, duration_s, issues_s = m_st_fail.groups()
            test_name = quoted_name or bare_name or "Swift Test"
            self.stats.swift_testing_case_fails += 1
            if test_name not in self._swift_testing_tests_with_issues:
                issue_note = f" with {issues_s} issue(s)" if issues_s else ""
                self.diagnostics.append(
                    Diagnostic(
                        level="error",
                        kind="Swift Testing",
                        title=f"Swift Testing: {truncate(test_name, 140)}",
                        message=f'Test "{test_name}" failed after {duration_s} seconds{issue_note}.',
                        context=test_name,
                    )
                )
            return

        # 6. XCTest failure line (check BEFORE generic compiler diagnostics!).
        m_xc_fail = XCTEST_FAILURE_RE.match(line)
        if m_xc_fail:
            raw_file, line_s, col_s, test_id, msg = m_xc_fail.groups()
            resolved = self._resolve(raw_file, prefer_tests=True, hint=test_id)
            self.diagnostics.append(
                Diagnostic(
                    level="error",
                    kind="XCTest",
                    title=f"XCTest: {truncate(test_id, 140)}",
                    message=msg.strip(),
                    file=resolved,
                    raw_file=raw_file,
                    line=int(line_s),
                    col=int(col_s) if col_s else None,
                    context=test_id,
                )
            )
            self._xctest_cases_with_failures.add(test_id)
            return

        # 7. XCTest Test Case pass / fail lines.
        m_xc_case = XCTEST_CASE_RESULT_RE.match(line)
        if m_xc_case:
            case_name, outcome, duration_s = m_xc_case.groups()
            if outcome == "passed":
                self.stats.xctest_case_passes += 1
            else:
                self.stats.xctest_case_fails += 1
                if case_name not in self._xctest_cases_with_failures:
                    self.diagnostics.append(
                        Diagnostic(
                            level="error",
                            kind="XCTest",
                            title=f"XCTest: {truncate(case_name, 140)}",
                            message=f"Test Case '{case_name}' failed ({duration_s} seconds).",
                            context=case_name,
                        )
                    )
            return

        if XCTEST_SUMMARY_RE.match(line):
            return

        # 8. Fatal errors, preconditions, assertions.
        m_fatal_pre = FATAL_PREFIXED_RE.match(line)
        if m_fatal_pre:
            raw_file, line_s, col_s, kind_label, msg = m_fatal_pre.groups()
            resolved = self._resolve(raw_file)
            self.diagnostics.append(
                Diagnostic(
                    level="error",
                    kind="Crash",
                    title=kind_label,
                    message=f"{kind_label}: {msg.strip()}",
                    file=resolved,
                    raw_file=raw_file,
                    line=int(line_s),
                    col=int(col_s) if col_s else None,
                    context=kind_label,
                )
            )
            return

        m_fatal_suf = FATAL_SUFFIX_RE.match(line)
        if m_fatal_suf:
            kind_label, msg, raw_file, line_s = m_fatal_suf.groups()
            resolved = self._resolve(raw_file)
            self.diagnostics.append(
                Diagnostic(
                    level="error",
                    kind="Crash",
                    title=kind_label,
                    message=f"{kind_label}: {msg.strip()}",
                    file=resolved,
                    raw_file=raw_file,
                    line=int(line_s),
                    context=kind_label,
                )
            )
            return

        m_fatal_bare = FATAL_BARE_RE.match(line)
        if m_fatal_bare:
            kind_label, msg = m_fatal_bare.groups()
            self.diagnostics.append(
                Diagnostic(
                    level="error",
                    kind="Crash",
                    title=kind_label,
                    message=f"{kind_label}: {msg.strip()}",
                    context=kind_label,
                )
            )
            return

        # 9. Signal crashes (`exited with unexpected signal code 11`, etc.).
        m_sig = SIGNAL_EXIT_RE.search(line)
        if m_sig:
            sig_num = m_sig.group(1) or m_sig.group(2)
            sig_label = f"Signal {sig_num}" if sig_num else "Process Crash"
            self.diagnostics.append(
                Diagnostic(
                    level="error",
                    kind="Crash",
                    title=f"Crash ({sig_label})",
                    message=stripped,
                    context=sig_label,
                )
            )
            return

        # 9b. Runtime Sanitizers (TSan / ASan / UBSan).
        m_ubsan = UBSAN_RUNTIME_RE.match(line)
        if m_ubsan:
            raw_file, line_s, col_s, msg = m_ubsan.groups()
            resolved = self._resolve(raw_file)
            # Suppress non-fatal upstream checkout UBSan noise (e.g. third-party C libs under .build/checkouts).
            if resolved is None:
                return
            self.diagnostics.append(
                Diagnostic(
                    level="error",
                    kind="UBSan",
                    title="UndefinedBehaviorSanitizer",
                    message=f"runtime error: {msg.strip()}",
                    file=resolved,
                    raw_file=raw_file,
                    line=int(line_s),
                    col=int(col_s) if col_s else None,
                    context="UBSan",
                )
            )
            return

        m_san_sum = SANITIZER_SUMMARY_RE.match(line)
        if m_san_sum:
            san_name, summary_kind, raw_file, line_s, col_s = m_san_sum.groups()
            resolved = self._resolve(raw_file) if raw_file else None
            # Suppress non-fatal upstream checkout UBSan summary lines (e.g. CNIOLLHTTP).
            if (
                san_name == "UndefinedBehaviorSanitizer"
                and summary_kind.strip() == "undefined-behavior"
                and raw_file
                and resolved is None
            ):
                return
            short_kind = {
                "ThreadSanitizer": "TSan",
                "AddressSanitizer": "ASan",
                "UndefinedBehaviorSanitizer": "UBSan",
            }[san_name]
            self.diagnostics.append(
                Diagnostic(
                    level="error",
                    kind=short_kind,
                    title=f"{san_name}: {truncate(summary_kind.strip(), 120)}",
                    message=stripped,
                    file=resolved,
                    raw_file=raw_file,
                    line=int(line_s) if line_s else None,
                    col=int(col_s) if col_s else None,
                    context=short_kind,
                )
            )
            return

        m_san_hdr = SANITIZER_HEADER_RE.match(line)
        if m_san_hdr:
            san_name = m_san_hdr.group(1) or m_san_hdr.group(2) or "Sanitizer"
            detail = m_san_hdr.group(3).strip()
            short_kind = {
                "ThreadSanitizer": "TSan",
                "AddressSanitizer": "ASan",
                "UndefinedBehaviorSanitizer": "UBSan",
            }.get(san_name, "Sanitizer")
            self.diagnostics.append(
                Diagnostic(
                    level="error",
                    kind=short_kind,
                    title=f"{san_name}: {truncate(detail, 120)}",
                    message=stripped,
                    context=short_kind,
                )
            )
            return

        # 10. Swift / C / C++ / Obj-C compiler errors & warnings.
        m_comp = COMPILER_DIAG_RE.match(line)
        if m_comp:
            raw_file, line_s, col_s, severity, msg = m_comp.groups()
            resolved = self._resolve(raw_file)
            # Suppress noisy compiler warnings from external checkouts/system headers.
            if severity == "warning" and resolved is None:
                return
            self.diagnostics.append(
                Diagnostic(
                    level=severity,
                    kind="Compiler",
                    title="Compiler warning" if severity == "warning" else "Compiler error",
                    message=msg.strip(),
                    file=resolved,
                    raw_file=raw_file,
                    line=int(line_s),
                    col=int(col_s) if col_s else None,
                    context="Compiler",
                )
            )
            return

        # 11. Node / WASI proof lines.
        if WASI_PASS_RE.match(line):
            self.stats.proof_passes += 1
            return

        m_wasi_fail = WASI_FAIL_RE.match(line)
        if m_wasi_fail:
            step_label, msg = m_wasi_fail.groups()
            self.stats.proof_fails += 1
            self.diagnostics.append(
                Diagnostic(
                    level="error",
                    kind="WASI Proof",
                    title=f"WASI Proof: {truncate(step_label, 140)}",
                    message=msg.strip(),
                    context=step_label,
                )
            )
            self._pending_node_fail_idx = len(self.diagnostics) - 1
            self._pending_node_error_idx = None
            return

        m_wasm_size = WASM_SIZE_ERROR_RE.match(line)
        if m_wasm_size:
            self.stats.proof_fails += 1
            self.diagnostics.append(
                Diagnostic(
                    level="error",
                    kind="WASI Build",
                    title="WASM binary size check failed",
                    message=m_wasm_size.group(1),
                    file=self._resolve("scripts/build-wasm.sh"),
                    raw_file="scripts/build-wasm.sh",
                    context="AfterTalkEmbed.wasm",
                )
            )
            return

        # Standalone NodeJS assertion/syntax error (only promoted on non-zero exit
        # so passing test logs mentioning AssertionError never cause false positives).
        m_node_err = NODE_ERROR_LINE_RE.match(line)
        if m_node_err and self._pending_node_fail_idx is None:
            err_type, msg = m_node_err.groups()
            raw_file: str | None = None
            resolved: str | None = None
            line_no: int | None = None
            if self._recent_node_loc and (self._line_counter - self._recent_node_loc[2]) <= 6:
                raw_file = self._recent_node_loc[0]
                line_no = self._recent_node_loc[1]
                resolved = self._resolve(raw_file)
            self._node_errors.append(
                Diagnostic(
                    level="error",
                    kind="Node / Proof",
                    title=err_type,
                    message=f"{err_type}: {msg.strip()}",
                    file=resolved,
                    raw_file=raw_file,
                    line=line_no,
                    context=err_type,
                )
            )
            self._pending_node_error_idx = len(self._node_errors) - 1
            return

        # 12. Headless Wayland (Sway) proof lines.
        if WAYLAND_PASS_RE.match(line):
            self.stats.proof_passes += 1
            return

        m_wl_fail = WAYLAND_FAIL_RE.match(line)
        if m_wl_fail:
            self.stats.proof_fails += 1
            self.diagnostics.append(
                Diagnostic(
                    level="error",
                    kind="Wayland Proof",
                    title="Wayland verification failed",
                    message=m_wl_fail.group(1).strip(),
                    file=self._resolve("scripts/test-wayland-headless.sh"),
                    raw_file="scripts/test-wayland-headless.sh",
                    context="Sway headless",
                )
            )
            return

        m_script_err = SCRIPT_ERROR_RE.match(line)
        if m_script_err:
            # Deferred until finalize(): only promoted if the command exits non-zero.
            self._script_errors.append(
                Diagnostic(
                    level="error",
                    kind="Script Error",
                    title="Command error",
                    message=m_script_err.group(1).strip(),
                    context="Script",
                )
            )
            return

    def finalize(self, exit_code: int, title: str) -> list[Diagnostic]:
        """Flush pending state, add fallback failure diagnostic if needed, and deduplicate."""
        self._flush_pending_swift_testing()

        # Promote deferred Node/script errors only when the command actually failed.
        if exit_code != 0:
            self.diagnostics.extend(self._node_errors)
            if not any(d.level == "error" for d in self.diagnostics):
                self.diagnostics.extend(self._script_errors)

        # If process died by negative signal (POSIX subprocess returncode < 0).
        if exit_code < 0:
            sig_num = -exit_code
            try:
                sig_name = signal.Signals(sig_num).name
            except ValueError:
                sig_name = f"SIG{sig_num}"
            self.diagnostics.append(
                Diagnostic(
                    level="error",
                    kind="Crash",
                    title=f"{title}: terminated by {sig_name}",
                    message=f"Process terminated by signal {sig_num} ({sig_name}).",
                    context=sig_name,
                )
            )

        # Deduplicate while preserving order.
        deduped: list[Diagnostic] = []
        seen: set[tuple[str, str | None, int | None, int | None, str, str]] = set()
        for diag in self.diagnostics:
            key = diag.dedupe_key()
            if key not in seen:
                seen.add(key)
                deduped.append(diag)

        # Fallback: non-zero exit with zero error diagnostics.
        has_error = any(d.level == "error" for d in deduped)
        if exit_code != 0 and not has_error:
            snippet = " | ".join(list(self.tail_lines)[-3:]) if self.tail_lines else "No output captured."
            deduped.append(
                Diagnostic(
                    level="error",
                    kind="Failure",
                    title=f"{title} failed (exit code {exit_code})",
                    message=truncate(snippet, 500),
                    context=title,
                )
            )

        self.diagnostics = deduped
        return deduped


# ---------------------------------------------------------------------------
# Summary Rendering
# ---------------------------------------------------------------------------

def render_step_summary(
    *,
    title: str,
    exit_code: int,
    stats: RunStats,
    diagnostics: Sequence[Diagnostic],
    tail_lines: Sequence[str] = (),
    max_rows: int = 50,
) -> str:
    """Render a clean Markdown report suitable for `$GITHUB_STEP_SUMMARY`."""
    errors = [d for d in diagnostics if d.level == "error"]
    warnings = [d for d in diagnostics if d.level == "warning"]
    passed = exit_code == 0 and len(errors) == 0

    lines: list[str] = []
    if passed:
        lines.append(f"### ✅ {title} — Passed")
    else:
        code_note = f" (exit code {exit_code})" if exit_code != 0 else ""
        lines.append(f"### ❌ {title} — Failed{code_note}")
    lines.append("")

    bullets: list[str] = []
    if stats.swift_testing_total is not None:
        suite_part = f" across {stats.swift_testing_suites} suites" if stats.swift_testing_suites is not None else ""
        dur_part = f" in {stats.swift_testing_duration}s" if stats.swift_testing_duration else ""
        if stats.swift_testing_issues > 0 or stats.swift_testing_passed_flag is False:
            bullets.append(
                f"- **Swift Testing:** {stats.swift_testing_total:,} tests{suite_part}, "
                f"**{stats.swift_testing_issues} issue(s)**{dur_part}"
            )
        else:
            bullets.append(
                f"- **Swift Testing:** {stats.swift_testing_total:,} passed{suite_part}{dur_part}"
            )
    elif stats.swift_testing_case_passes or stats.swift_testing_case_fails:
        bullets.append(
            f"- **Swift Testing:** {stats.swift_testing_case_passes:,} passed, "
            f"{stats.swift_testing_case_fails:,} failed"
        )

    if stats.swift_testing_known_issues > 0:
        bullets.append(f"- **Known issues:** {stats.swift_testing_known_issues}")

    if stats.xctest_case_passes or stats.xctest_case_fails:
        if stats.xctest_case_fails:
            bullets.append(
                f"- **XCTest:** {stats.xctest_case_passes:,} passed, **{stats.xctest_case_fails:,} failed**"
            )
        else:
            bullets.append(f"- **XCTest:** {stats.xctest_case_passes:,} passed")

    if stats.proof_passes or stats.proof_fails:
        if stats.proof_fails:
            bullets.append(
                f"- **Proof checks:** {stats.proof_passes:,} passed, **{stats.proof_fails:,} failed**"
            )
        else:
            bullets.append(f"- **Proof checks:** {stats.proof_passes:,} passed")

    if errors:
        bullets.append(f"- **Errors:** {len(errors)}")
    if warnings:
        bullets.append(f"- **Warnings:** {len(warnings)}")

    if not bullets:
        bullets.append("- Completed with exit code 0." if passed else f"- Exited with code {exit_code}.")

    lines.extend(bullets)
    lines.append("")

    if errors:
        lines.append("| Kind | Location | Test / Context | Message |")
        lines.append("| --- | --- | --- | --- |")
        for diag in errors[:max_rows]:
            loc = diag.location_display()
            loc_md = f"`{escape_md_cell(loc, max_len=140)}`" if loc != "—" else "—"
            ctx = escape_md_cell(diag.context or diag.title, max_len=140)
            msg = escape_md_cell(diag.message, max_len=300)
            lines.append(f"| {escape_md_cell(diag.kind, 40)} | {loc_md} | {ctx} | {msg} |")
        if len(errors) > max_rows:
            lines.append("")
            lines.append(f"_… and {len(errors) - max_rows} more error(s); see full job log._")
        lines.append("")

        has_crash_or_fallback = any(d.kind in ("Crash", "Failure") for d in errors)
        if has_crash_or_fallback and tail_lines:
            lines.append("<details>")
            lines.append("<summary>Last output lines</summary>")
            lines.append("")
            lines.append("```text")
            lines.extend(list(tail_lines)[-20:])
            lines.append("```")
            lines.append("</details>")
            lines.append("")

    return "\n".join(lines)


def write_step_summary(summary_path: str | None, content: str) -> None:
    if not summary_path:
        return
    try:
        with open(summary_path, "a", encoding="utf-8") as fh:
            fh.write(content)
            if not content.endswith("\n"):
                fh.write("\n")
    except OSError as exc:
        print(f"annotate-swift-test: warning: could not write summary to {summary_path}: {exc}", file=sys.stderr)


# ---------------------------------------------------------------------------
# Subprocess Streaming & CLI Entrypoint
# ---------------------------------------------------------------------------

def emit_annotations(
    diagnostics: Sequence[Diagnostic],
    *,
    max_annotations: int = 50,
    include_warnings: bool = True,
    stream=None,
) -> int:
    """Write GitHub Actions workflow commands to `stream` (default stdout)."""
    out = stream if stream is not None else sys.stdout
    emitted = 0
    # Always prioritize errors ahead of warnings if capped.
    ordered = [d for d in diagnostics if d.level == "error"]
    if include_warnings:
        ordered.extend(d for d in diagnostics if d.level == "warning")

    for diag in ordered[:max_annotations]:
        out.write(format_gha_command(diag) + "\n")
        emitted += 1
    out.flush()
    return emitted


def run_command_and_annotate(
    command: Sequence[str],
    *,
    title: str,
    repo_root: Path | None = None,
    summary_file: str | None = None,
    max_annotations: int = 50,
    include_warnings: bool = True,
) -> int:
    """Spawn `command`, stream stdout+stderr live, emit annotations & summary, return exact exit code."""
    path_index = RepoPathIndex.from_repo(repo_root)
    parser = OutputParser(path_index)

    proc = subprocess.Popen(
        list(command),
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )

    def _forward_term(signum: int, _frame) -> None:
        if proc.poll() is None:
            proc.terminate()

    prev_sigterm = signal.signal(signal.SIGTERM, _forward_term)
    # Decouple draining `proc.stdout` from writing `sys.stdout`!
    # On macOS CI (`LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`, 3-core runner),
    # GitHub Actions' `Runner.Worker` can briefly throttle stdout ingestion
    # (~10 ms/line). If this wrapper reads `proc.stdout` synchronously on the
    # same thread that calls `sys.stdout.buffer.write(...)`, the 64 KiB kernel
    # pipe fills and pins Swift Testing's cooperative worker threads inside
    # blocking `write(2)` calls for 20+ seconds, tripping wall-clock timeouts.
    # A dedicated reader thread drains `proc.stdout` in 64 KiB chunks into an
    # unbounded in-memory queue so the child process never experiences pipe
    # backpressure regardless of downstream stdout speed.
    chunk_queue: queue.Queue[bytes | None] = queue.Queue()

    def _drain_child_stdout() -> None:
        assert proc.stdout is not None
        fd = proc.stdout.fileno()
        try:
            while True:
                chunk = os.read(fd, 65536)
                if not chunk:
                    break
                chunk_queue.put(chunk)
        finally:
            try:
                proc.stdout.close()
            except OSError:
                pass
            chunk_queue.put(None)

    reader = threading.Thread(
        target=_drain_child_stdout,
        name="annotate-swift-test-reader",
        daemon=True,
    )
    reader.start()

    try:
        out_buf = sys.stdout.buffer
        pending_line = bytearray()
        eof = False
        while not eof:
            first = chunk_queue.get()
            if first is None:
                break
            batch = [first]
            # Coalesce any already-buffered chunks so downstream stdout writes
            # stay fast even when `Runner.Worker` backpressures per-write.
            while True:
                try:
                    nxt = chunk_queue.get_nowait()
                except queue.Empty:
                    break
                if nxt is None:
                    eof = True
                    break
                batch.append(nxt)

            payload = b"".join(batch)
            out_buf.write(payload)
            out_buf.flush()

            pending_line.extend(payload)
            start = 0
            while True:
                nl = pending_line.find(b"\n", start)
                if nl == -1:
                    break
                line_bytes = bytes(pending_line[start : nl + 1])
                parser.feed_line(line_bytes.decode("utf-8", errors="replace"))
                start = nl + 1
            if start:
                del pending_line[:start]

        if pending_line:
            parser.feed_line(bytes(pending_line).decode("utf-8", errors="replace"))
        returncode = proc.wait()
    finally:
        reader.join(timeout=5.0)
        signal.signal(signal.SIGTERM, prev_sigterm)

    diagnostics = parser.finalize(returncode, title)
    # UBSan reports a problem and lets the program go on, so the tests can still pass. Halting on it
    # (`halt_on_error`) would also stop at problems in dependencies, which the parser leaves out.
    if returncode == 0 and any(d.kind in SANITIZER_KINDS for d in diagnostics):
        returncode = 1
    emit_annotations(
        diagnostics,
        max_annotations=max_annotations,
        include_warnings=include_warnings,
    )

    summary_md = render_step_summary(
        title=title,
        exit_code=returncode,
        stats=parser.stats,
        diagnostics=diagnostics,
        tail_lines=list(parser.tail_lines),
    )
    write_step_summary(summary_file, summary_md)

    if returncode < 0:
        return 128 + (-returncode)
    return returncode


def parse_args(argv: Sequence[str]) -> argparse.Namespace:
    ap = argparse.ArgumentParser(
        description="Run a command, stream output live, and emit GitHub Actions annotations & step summary.",
    )
    ap.add_argument("--title", default="Tests", help="Heading shown in $GITHUB_STEP_SUMMARY.")
    ap.add_argument(
        "--summary-file",
        default=os.environ.get("GITHUB_STEP_SUMMARY"),
        help="Path to append Markdown summary (defaults to $GITHUB_STEP_SUMMARY).",
    )
    ap.add_argument("--repo-root", type=Path, default=None, help="Repository root for path resolution.")
    ap.add_argument("--max-annotations", type=int, default=50, help="Maximum ::error/::warning commands to emit.")
    ap.add_argument("--no-warnings", action="store_true", help="Do not emit ::warning workflow commands.")
    ap.add_argument(
        "--stdin",
        action="store_true",
        help="Read log output from stdin instead of running a subprocess (useful for testing).",
    )
    ap.add_argument(
        "--exit-code",
        type=int,
        default=0,
        help="Simulated exit code when using --stdin (default: 0).",
    )
    ap.add_argument("command", nargs=argparse.REMAINDER, help="Command to execute (prefix with `--`).")
    args = ap.parse_args(argv)
    if args.command and args.command[0] == "--":
        args.command = args.command[1:]
    if not args.stdin and not args.command:
        ap.error("Provide a command after `--`, or pass `--stdin`.")
    return args


def main(argv: Sequence[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    if args.stdin:
        path_index = RepoPathIndex.from_repo(args.repo_root)
        parser = OutputParser(path_index)
        for line in sys.stdin:
            sys.stdout.write(line)
            sys.stdout.flush()
            parser.feed_line(line)
        diagnostics = parser.finalize(args.exit_code, args.title)
        emit_annotations(
            diagnostics,
            max_annotations=args.max_annotations,
            include_warnings=not args.no_warnings,
        )
        summary_md = render_step_summary(
            title=args.title,
            exit_code=args.exit_code,
            stats=parser.stats,
            diagnostics=diagnostics,
            tail_lines=list(parser.tail_lines),
        )
        write_step_summary(args.summary_file, summary_md)
        return args.exit_code

    return run_command_and_annotate(
        args.command,
        title=args.title,
        repo_root=args.repo_root,
        summary_file=args.summary_file,
        max_annotations=args.max_annotations,
        include_warnings=not args.no_warnings,
    )


if __name__ == "__main__":
    sys.exit(main())
