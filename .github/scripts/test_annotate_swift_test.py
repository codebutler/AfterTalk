#!/usr/bin/env python3
"""Unit tests for `.github/scripts/annotate-swift-test.py` and `swift-compiler.json`."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPTS_DIR.parent.parent
SCRIPT_PATH = SCRIPTS_DIR / "annotate-swift-test.py"
MATCHER_PATH = REPO_ROOT / ".github" / "problem-matchers" / "swift-compiler.json"


def _load_module():
    spec = importlib.util.spec_from_file_location("annotate_swift_test", SCRIPT_PATH)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


mod = _load_module()


SAMPLE_FILES = [
    "Tests/AFPSessionTests/ConcurrentSessionTests.swift",
    "Tests/PAPProtocolTests/PAPProtocolTests.swift",
    "Tests/UtilitiesTests/UtilitiesTests.swift",
    "Sources/AppleTalkCore/DDP.swift",
    "Sources/AFPClient/Session.swift",
    "Sources/AfterTalkGUI/Models/DiscoveredServer.swift",
    "Sources/AppleTalkCore/Discovery/DiscoveredServer.swift",
    "Tests/AmbiguousA/SharedHelper.swift",
    "Sources/Core/SharedHelper.swift",
    "scripts/build-wasm.sh",
    "scripts/wasm/web/p2p-client.js",
    "scripts/wasm/test/harness.mjs",
    "scripts/wasm/test/two-stations.mjs",
    "scripts/test-wayland-headless.sh",
]


def make_index() -> mod.RepoPathIndex:
    return mod.RepoPathIndex(Path("/repo"), SAMPLE_FILES)


class PathResolutionTests(unittest.TestCase):
    def test_resolves_unique_basenames(self) -> None:
        idx = make_index()
        self.assertEqual(
            idx.resolve("ConcurrentSessionTests.swift", prefer_tests=True),
            "Tests/AFPSessionTests/ConcurrentSessionTests.swift",
        )
        self.assertEqual(
            idx.resolve("PAPProtocolTests.swift", prefer_tests=True),
            "Tests/PAPProtocolTests/PAPProtocolTests.swift",
        )

    def test_real_repo_index_resolves_actual_test_files(self) -> None:
        idx = mod.RepoPathIndex.from_repo(REPO_ROOT)
        self.assertEqual(
            idx.resolve("ConcurrentSessionTests.swift", prefer_tests=True),
            "Tests/AFPSessionTests/ConcurrentSessionTests.swift",
        )
        self.assertEqual(
            idx.resolve("PAPProtocolTests.swift", prefer_tests=True),
            "Tests/PAPProtocolTests/PAPProtocolTests.swift",
        )

    def test_strips_github_actions_workspace_prefixes(self) -> None:
        idx = make_index()
        self.assertEqual(
            idx.resolve("/Users/runner/work/AfterTalk/AfterTalk/Sources/AppleTalkCore/DDP.swift"),
            "Sources/AppleTalkCore/DDP.swift",
        )
        self.assertEqual(
            idx.resolve("/__w/AfterTalk/AfterTalk/Tests/PAPProtocolTests/PAPProtocolTests.swift"),
            "Tests/PAPProtocolTests/PAPProtocolTests.swift",
        )
        self.assertEqual(
            idx.resolve("/home/runner/work/AfterTalk/AfterTalk/scripts/wasm/test/two-stations.mjs"),
            "scripts/wasm/test/two-stations.mjs",
        )
        self.assertEqual(
            idx.resolve("file:///__w/AfterTalk/AfterTalk/scripts/wasm/test/two-stations.mjs"),
            "scripts/wasm/test/two-stations.mjs",
        )
        self.assertEqual(
            idx.resolve("/custom/ws/Sources/AFPClient/Session.swift", workspace_env="/custom/ws"),
            "Sources/AFPClient/Session.swift",
        )

    def test_ambiguous_and_external_paths_fall_back_gracefully(self) -> None:
        idx = make_index()
        # Two non-test files with same basename: ambiguous without hint.
        self.assertIsNone(idx.resolve("DiscoveredServer.swift"))
        # Disambiguated with hint.
        self.assertEqual(
            idx.resolve("DiscoveredServer.swift", hint="AppleTalkCore"),
            "Sources/AppleTalkCore/Discovery/DiscoveredServer.swift",
        )
        # prefer_tests disambiguates test vs library file.
        self.assertEqual(
            idx.resolve("SharedHelper.swift", prefer_tests=True),
            "Tests/AmbiguousA/SharedHelper.swift",
        )
        # External / stdlib / build checkout paths return None.
        self.assertIsNone(idx.resolve("Swift/ContiguousArrayBuffer.swift"))
        self.assertIsNone(idx.resolve("/__w/AfterTalk/AfterTalk/.build/checkouts/foo/Bar.swift"))
        self.assertIsNone(idx.resolve("/usr/include/stdio.h"))
        self.assertIsNone(idx.resolve("DoesNotExistAnywhere.swift"))


class EscapingAndFormattingTests(unittest.TestCase):
    def test_gha_escaping_for_percent_crlf_colon_comma(self) -> None:
        self.assertEqual(
            mod.escape_gha_data("100% failed\r\nsecond line\nthird"),
            "100%25 failed%0D%0Asecond line%0Athird",
        )
        self.assertEqual(
            mod.escape_gha_property("Swift Testing: a, b: 50%\nline2"),
            "Swift Testing%3A a%2C b%3A 50%25%0Aline2",
        )

    def test_format_gha_command_with_and_without_file(self) -> None:
        pinned = mod.Diagnostic(
            level="error",
            kind="Swift Testing",
            title='Swift Testing: Binding verification: fails, 100%',
            message="Expectation failed: 50%\n↳ expected == true",
            file="Tests/AFPSessionTests/ConcurrentSessionTests.swift",
            raw_file="ConcurrentSessionTests.swift",
            line=527,
            col=9,
        )
        cmd = mod.format_gha_command(pinned)
        self.assertEqual(
            cmd,
            "::error file=Tests/AFPSessionTests/ConcurrentSessionTests.swift,"
            "line=527,col=9,"
            "title=Swift Testing%3A Binding verification%3A fails%2C 100%25"
            "::Expectation failed: 50%25%0A↳ expected == true",
        )

        unpinned = mod.Diagnostic(
            level="error",
            kind="Crash",
            title="Fatal error",
            message="Fatal error: Index out of range",
            file=None,
            raw_file="Swift/ContiguousArrayBuffer.swift",
            line=690,
        )
        cmd_unpinned = mod.format_gha_command(unpinned)
        self.assertNotIn("file=", cmd_unpinned)
        self.assertEqual(
            cmd_unpinned,
            "::error title=Fatal error::Swift/ContiguousArrayBuffer.swift:690: Fatal error: Index out of range",
        )


class SwiftTestingParsingTests(unittest.TestCase):
    def test_swift_testing_basenames_and_multiline_details(self) -> None:
        log = """\
◇ Test run started.
↳ Testing Library Version: 102
\x1b[31m✘ Test "Binding verification fails closed: no answer or conflicting answers are refused" recorded an issue at ConcurrentSessionTests.swift:527:9: Expectation failed: (result → true) == false\x1b[0m
↳ result → true
✘ Test "Binding verification fails closed: no answer or conflicting answers are refused" failed after 0.014 seconds with 1 issue.
✘ Test "PAP status timeout returns error" with 1 argument x → 5 recorded an issue at PAPProtocolTests.swift:1002:9: Expectation failed: status == .timedOut
✘ Test "PAP status timeout returns error" with 1 argument x → 5 failed after 0.021 seconds with 1 issue.
✔ Test "Known quirk" recorded a known issue at PAPProtocolTests.swift:42:5: Known issue recorded
✔ Test "Known quirk" passed after 0.001 seconds.
✘ Test unquotedCrash() failed after 0.050 seconds with 1 issue.
✘ Test run with 120 tests in 12 suites failed after 3.456 seconds with 3 issues.
"""
        parser = mod.OutputParser(make_index())
        for line in log.splitlines():
            parser.feed_line(line)
        diags = parser.finalize(1, "macOS Tests")

        self.assertEqual(len(diags), 3)

        # 1. ConcurrentSessionTests.swift resolved + continuation captured + ANSI stripped.
        d0 = diags[0]
        self.assertEqual(d0.file, "Tests/AFPSessionTests/ConcurrentSessionTests.swift")
        self.assertEqual(d0.line, 527)
        self.assertEqual(d0.col, 9)
        self.assertIn("Expectation failed: (result → true) == false", d0.message)
        self.assertIn("result → true", d0.message)

        # 2. PAPProtocolTests.swift parameterized test resolved.
        d1 = diags[1]
        self.assertEqual(d1.file, "Tests/PAPProtocolTests/PAPProtocolTests.swift")
        self.assertEqual(d1.line, 1002)
        self.assertEqual(d1.col, 9)

        # 3. Failed test without preceding `recorded an issue` still produces a diagnostic.
        d2 = diags[2]
        self.assertIsNone(d2.file)
        self.assertIn("unquotedCrash()", d2.message)

        # Known issue did NOT produce an error, only incremented stats.
        self.assertEqual(parser.stats.swift_testing_known_issues, 1)
        self.assertEqual(parser.stats.swift_testing_total, 120)
        self.assertEqual(parser.stats.swift_testing_suites, 12)
        self.assertEqual(parser.stats.swift_testing_issues, 3)

        summary = mod.render_step_summary(
            title="macOS Tests",
            exit_code=1,
            stats=parser.stats,
            diagnostics=diags,
        )
        self.assertIn("### ❌ macOS Tests — Failed (exit code 1)", summary)
        self.assertIn("`Tests/AFPSessionTests/ConcurrentSessionTests.swift:527:9`", summary)
        self.assertIn("`Tests/PAPProtocolTests/PAPProtocolTests.swift:1002:9`", summary)
        self.assertIn("120 tests across 12 suites, **3 issue(s)** in 3.456s", summary)

    def test_summaries_of_several_test_targets_are_added_up(self) -> None:
        log = """\
✔ Test run with 42 tests in 5 suites passed after 0.812 seconds.
✘ Test run with 10 tests in 2 suites failed after 1.100 seconds with 3 issues.
✔ Test run with 8 tests in 1 suite passed after 0.100 seconds.
"""
        parser = mod.OutputParser(make_index())
        for line in log.splitlines():
            parser.feed_line(line)
        diags = parser.finalize(1, "Linux Tests")
        summary = mod.render_step_summary(
            title="Linux Tests", exit_code=1, stats=parser.stats, diagnostics=diags
        )
        self.assertIn("60 tests across 8 suites, **3 issue(s)** in 2.012s", summary)
        self.assertIs(parser.stats.swift_testing_passed_flag, False)

    def test_swift_testing_passing_summary_is_concise(self) -> None:
        log = """\
◇ Test run started.
✔ Test "Fast check" passed after 0.001 seconds.
✔ Test run with 42 tests in 5 suites passed after 0.812 seconds.
"""
        parser = mod.OutputParser(make_index())
        for line in log.splitlines():
            parser.feed_line(line)
        diags = parser.finalize(0, "Linux Tests")

        self.assertEqual(diags, [])
        summary = mod.render_step_summary(
            title="Linux Tests",
            exit_code=0,
            stats=parser.stats,
            diagnostics=diags,
        )
        self.assertIn("### ✅ Linux Tests — Passed", summary)
        self.assertIn("42 passed across 5 suites in 0.812s", summary)
        self.assertNotIn("| Kind | Location |", summary)

    def test_swift_testing_macos_sf_symbols_passing_and_failing(self) -> None:
        log = (
            "\U001007c8  Test run started.\n"
            "\U00100135  Testing Library Version: 2503\n"
            '\U0010105c  Test "SF symbol failure" recorded an issue at ConcurrentSessionTests.swift:527:9: Expectation failed: a == b\n'
            "\U00100135  a → 1, b → 2\n"
            '\U0010105c  Test "SF symbol failure" failed after 0.010 seconds with 1 issue.\n'
            "\U0010105b  Test fastPass() passed after 0.001 seconds.\n"
            "\U0010105c  Test run with 755 tests in 21 suites failed after 0.656 seconds with 1 issue.\n"
        )
        parser = mod.OutputParser(make_index())
        for line in log.splitlines():
            parser.feed_line(line)
        diags = parser.finalize(1, "macOS Tests")
        self.assertEqual(len(diags), 1)
        self.assertEqual(diags[0].file, "Tests/AFPSessionTests/ConcurrentSessionTests.swift")
        self.assertEqual(diags[0].line, 527)
        self.assertEqual(diags[0].col, 9)
        self.assertIn("a → 1, b → 2", diags[0].message)
        self.assertEqual(parser.stats.swift_testing_total, 755)
        self.assertEqual(parser.stats.swift_testing_suites, 21)
        self.assertEqual(parser.stats.swift_testing_issues, 1)
        self.assertFalse(parser.stats.swift_testing_passed_flag)


class XCTestParsingTests(unittest.TestCase):
    def test_macos_and_linux_xctest_failures_and_passes(self) -> None:
        log = """\
Test Case '-[UtilitiesTests.UtilitiesTests testAlpha]' passed (0.001 seconds).
/Users/runner/work/AfterTalk/AfterTalk/Tests/UtilitiesTests/UtilitiesTests.swift:88: error: -[UtilitiesTests.UtilitiesTests testBeta] : XCTAssertEqual failed: ("1") is not equal to ("2")
Test Case '-[UtilitiesTests.UtilitiesTests testBeta]' failed (0.012 seconds).
/__w/AfterTalk/AfterTalk/Tests/PAPProtocolTests/PAPProtocolTests.swift:120: error: PAPProtocolTests.testLinux : XCTAssertTrue failed - expected status
Test Case 'PAPProtocolTests.testLinux' failed (0.005 seconds)
Test Case 'UtilitiesTests.testUnexplained' failed (0.002 seconds)
"""
        parser = mod.OutputParser(make_index())
        for line in log.splitlines():
            parser.feed_line(line)
        diags = parser.finalize(1, "XCTest Suite")

        self.assertEqual(len(diags), 3)
        self.assertEqual(diags[0].kind, "XCTest")
        self.assertEqual(diags[0].file, "Tests/UtilitiesTests/UtilitiesTests.swift")
        self.assertEqual(diags[0].line, 88)
        self.assertEqual(diags[1].file, "Tests/PAPProtocolTests/PAPProtocolTests.swift")
        self.assertEqual(diags[1].line, 120)
        self.assertIsNone(diags[2].file)
        self.assertIn("UtilitiesTests.testUnexplained", diags[2].message)
        self.assertEqual(parser.stats.xctest_case_passes, 1)
        self.assertEqual(parser.stats.xctest_case_fails, 3)


class CompilerAndCrashParsingTests(unittest.TestCase):
    def test_compiler_errors_and_warnings_strip_workspace_and_filter_external_warnings(self) -> None:
        log = """\
/Users/runner/work/AfterTalk/AfterTalk/Sources/AppleTalkCore/DDP.swift:44:12: error: cannot find 'missingSymbol' in scope
/__w/AfterTalk/AfterTalk/Sources/AFPClient/Session.swift:91:5: warning: immutable value 'x' was never used
/__w/AfterTalk/AfterTalk/.build/checkouts/swift-nio/Sources/Foo.swift:10:1: warning: external dependency warning
/__w/AfterTalk/AfterTalk/Sources/AppleTalkCore/DDP.swift:100:1: fatal error: could not build module
"""
        parser = mod.OutputParser(make_index())
        for line in log.splitlines():
            parser.feed_line(line)
        diags = parser.finalize(1, "Build")

        # External checkout warning is filtered out; 2 errors + 1 in-repo warning remain.
        self.assertEqual(len(diags), 3)
        self.assertEqual(diags[0].level, "error")
        self.assertEqual(diags[0].file, "Sources/AppleTalkCore/DDP.swift")
        self.assertEqual(diags[0].line, 44)
        self.assertEqual(diags[0].col, 12)
        self.assertEqual(diags[1].level, "warning")
        self.assertEqual(diags[1].file, "Sources/AFPClient/Session.swift")
        self.assertEqual(diags[2].level, "error")
        self.assertEqual(diags[2].line, 100)

    def test_fatal_errors_and_signal_crashes(self) -> None:
        log = """\
Sources/AppleTalkCore/DDP.swift:123: Fatal error: Index out of range
Swift/ContiguousArrayBuffer.swift:690: Fatal error: Index out of range
Fatal error: Unexpectedly found nil: file Sources/AFPClient/Session.swift, line 88
error: Exited with unexpected signal code 11
"""
        parser = mod.OutputParser(make_index())
        for line in log.splitlines():
            parser.feed_line(line)
        diags = parser.finalize(139, "Crash Test")

        self.assertEqual(len(diags), 4)
        self.assertEqual(diags[0].file, "Sources/AppleTalkCore/DDP.swift")
        self.assertEqual(diags[0].line, 123)
        self.assertIsNone(diags[1].file)
        self.assertEqual(diags[1].raw_file, "Swift/ContiguousArrayBuffer.swift")
        self.assertEqual(diags[2].file, "Sources/AFPClient/Session.swift")
        self.assertEqual(diags[2].line, 88)
        self.assertEqual(diags[3].kind, "Crash")
        self.assertIn("Signal 11", diags[3].title)

        summary = mod.render_step_summary(
            title="Crash Test",
            exit_code=139,
            stats=parser.stats,
            diagnostics=diags,
            tail_lines=list(parser.tail_lines),
        )
        self.assertIn("<details>", summary)
        self.assertIn("Last output lines", summary)


class WasiAndWaylandProofTests(unittest.TestCase):
    def test_wasi_proof_failure_resolves_script_stack_frame(self) -> None:
        log = """\
    45ms PASS S serverStart "Test Server" (12 ms)
   210ms FAIL C discover =:AFPServer@*: AssertionError [ERR_ASSERTION]: Expected values to be strictly equal: 0 !== 1
    at Object.ok (file:///__w/AfterTalk/AfterTalk/scripts/wasm/test/harness.mjs:537:22)
    at async file:///__w/AfterTalk/AfterTalk/scripts/wasm/test/two-stations.mjs:59:5
"""
        parser = mod.OutputParser(make_index())
        for line in log.splitlines():
            parser.feed_line(line)
        diags = parser.finalize(1, "WebAssembly Embed Proofs")

        self.assertEqual(parser.stats.proof_passes, 1)
        self.assertEqual(parser.stats.proof_fails, 1)
        self.assertEqual(len(diags), 1)
        self.assertEqual(diags[0].kind, "WASI Proof")
        # Must prefer two-stations.mjs over harness.mjs.
        self.assertEqual(diags[0].file, "scripts/wasm/test/two-stations.mjs")
        self.assertEqual(diags[0].line, 59)
        self.assertEqual(diags[0].col, 5)

    def test_node_check_syntax_error_captures_file_and_line(self) -> None:
        log = """\
/__w/AfterTalk/AfterTalk/scripts/wasm/web/p2p-client.js:42
const broken = ;
               ^

SyntaxError: Unexpected token ';'
"""
        parser = mod.OutputParser(make_index())
        for line in log.splitlines():
            parser.feed_line(line)
        diags = parser.finalize(1, "WebAssembly Embed Proofs")
        self.assertEqual(len(diags), 1)
        self.assertEqual(diags[0].file, "scripts/wasm/web/p2p-client.js")
        self.assertEqual(diags[0].line, 42)

    def test_wayland_proof_pass_and_fail_and_no_false_positive_on_passing_error_text(self) -> None:
        passing_log = """\
Error: simulated error message inside a passing test
PASS: Native Wayland xdg_shell multi-window & zero-config Sway auto-float verified!
PASS: Captured live Wayland screenshot /tmp/wayland-sway-multiwindow.png (1280x800, 42000 bytes)
"""
        p_ok = mod.OutputParser(make_index())
        for line in passing_log.splitlines():
            p_ok.feed_line(line)
        self.assertEqual(p_ok.finalize(0, "Wayland"), [])
        self.assertEqual(p_ok.stats.proof_passes, 2)

        failing_log = """\
FAIL: Fixed-size window 'AfterTalk' did not auto-float in Sway!
"""
        p_fail = mod.OutputParser(make_index())
        for line in failing_log.splitlines():
            p_fail.feed_line(line)
        diags = p_fail.finalize(1, "Wayland")
        self.assertEqual(len(diags), 1)
        self.assertEqual(diags[0].file, "scripts/test-wayland-headless.sh")
        self.assertIn("auto-float", diags[0].message)

    def test_unknown_nonzero_failure_emits_fallback_annotation(self) -> None:
        parser = mod.OutputParser(make_index())
        parser.feed_line("some unexpected tool failure output")
        diags = parser.finalize(2, "Custom Step")
        self.assertEqual(len(diags), 1)
        self.assertEqual(diags[0].kind, "Failure")
        self.assertIn("exit code 2", diags[0].title)
        self.assertIn("some unexpected tool failure output", diags[0].message)


class ProblemMatcherTests(unittest.TestCase):
    def test_swift_compiler_problem_matcher_json_and_regex(self) -> None:
        data = json.loads(MATCHER_PATH.read_text(encoding="utf-8"))
        self.assertIn("problemMatcher", data)
        matchers = data["problemMatcher"]
        self.assertGreaterEqual(len(matchers), 1)
        matcher = matchers[0]
        self.assertEqual(matcher["owner"], "swift-compiler")
        pat = re.compile(matcher["pattern"][0]["regexp"])

        samples = [
            (
                "/Users/runner/work/AfterTalk/AfterTalk/Sources/AFPClient/Session.swift:42:9: error: cannot find 'x'",
                ("Sources/AFPClient/Session.swift", "42", "9", "error", "cannot find 'x'"),
            ),
            (
                "/__w/AfterTalk/AfterTalk/Packages/SwiftImGui/Sources/CImGui/imgui/imgui.cpp:100:5: warning: unused variable",
                ("Packages/SwiftImGui/Sources/CImGui/imgui/imgui.cpp", "100", "5", "warning", "unused variable"),
            ),
            (
                "/src/Sources/Core/Bridge.h:12: fatal error: 'missing.h' file not found",
                ("Sources/Core/Bridge.h", "12", None, "error", "'missing.h' file not found"),
            ),
        ]
        for line, (path_suffix, exp_line, exp_col, exp_sev, exp_msg) in samples:
            m = pat.match(line)
            self.assertIsNotNone(m, f"Matcher did not match: {line}")
            assert m is not None
            self.assertTrue(m.group(1).endswith(path_suffix))
            self.assertEqual(m.group(2), exp_line)
            self.assertEqual(m.group(3), exp_col)
            self.assertEqual(m.group(4), exp_sev)
            self.assertEqual(m.group(5), exp_msg)

        # Must not match `note:` lines.
        self.assertIsNone(
            pat.match("/src/Sources/AFPClient/Session.swift:42:9: note: did you mean 'y'?")
        )


class EndToEndSubprocessTests(unittest.TestCase):
    def test_cli_preserves_exit_code_emits_annotations_and_writes_summary(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            summary_path = Path(tmpdir) / "summary.md"
            child_code = (
                'print(\'✘ Test "Binding verification fails closed" recorded an issue '
                'at ConcurrentSessionTests.swift:527:9: Expectation failed: a | b\'); '
                "import sys; sys.exit(42)"
            )
            proc = subprocess.run(
                [
                    sys.executable,
                    str(SCRIPT_PATH),
                    "--title",
                    "E2E Smoke",
                    "--summary-file",
                    str(summary_path),
                    "--repo-root",
                    str(REPO_ROOT),
                    "--",
                    sys.executable,
                    "-c",
                    child_code,
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 42)
            self.assertIn(
                "::error file=Tests/AFPSessionTests/ConcurrentSessionTests.swift,line=527,col=9,"
                "title=Swift Testing%3A Binding verification fails closed::Expectation failed: a | b",
                proc.stdout,
            )
            summary = summary_path.read_text(encoding="utf-8")
            self.assertIn("### ❌ E2E Smoke — Failed (exit code 42)", summary)
            self.assertIn("Expectation failed: a \\| b", summary)

    def test_sanitizer_diagnostics_tsan_asan_ubsan(self) -> None:
        index = mod.RepoPathIndex(
            Path("/Users/runner/work/AfterTalk/AfterTalk"),
            [
                "Sources/AppleTalkCore/AEP.swift",
                "Sources/AFPServer/AFPSessionHandler+FileOps.swift",
            ],
        )
        parser = mod.OutputParser(index)
        lines = [
            "WARNING: ThreadSanitizer: data race (pid=4242)\n",
            "SUMMARY: ThreadSanitizer: data race /Users/runner/work/AfterTalk/AfterTalk/Sources/AppleTalkCore/AEP.swift:865 in AEPPingClient.pingOnce\n",
            "==5555==ERROR: AddressSanitizer: heap-buffer-overflow on address 0x602000000014\n",
            "SUMMARY: AddressSanitizer: heap-buffer-overflow /Users/runner/work/AfterTalk/AfterTalk/Sources/AFPServer/AFPSessionHandler+FileOps.swift:295:12 in handleRead\n",
            "/Users/runner/work/AfterTalk/AfterTalk/Sources/AFPServer/AFPSessionHandler+FileOps.swift:296:18: runtime error: load of misaligned address\n",
            # Upstream third-party checkout UBSan noise must be suppressed cleanly.
            "/private/tmp/build/checkouts/swift-nio/Sources/CNIOLLHTTP/c_nio_llhttp.c:2657:37: runtime error: passing zero to __builtin_ctz()\n",
            "SUMMARY: UndefinedBehaviorSanitizer: undefined-behavior /private/tmp/build/checkouts/swift-nio/Sources/CNIOLLHTTP/c_nio_llhttp.c:2657:37\n",
        ]
        for line in lines:
            parser.feed_line(line)
        diags = parser.finalize(exit_code=1, title="Sanitizers")

        # 5 repo diagnostics (TSan hdr+summary, ASan hdr+summary, repo UBSan runtime error), 0 upstream CNIOLLHTTP noise.
        self.assertEqual(len(diags), 5)
        self.assertFalse(any("c_nio_llhttp" in d.message for d in diags))

        tsan_sum = next(d for d in diags if d.kind == "TSan" and d.file is not None)
        self.assertEqual(tsan_sum.file, "Sources/AppleTalkCore/AEP.swift")
        self.assertEqual(tsan_sum.line, 865)

        asan_sum = next(d for d in diags if d.kind == "ASan" and d.file is not None)
        self.assertEqual(asan_sum.file, "Sources/AFPServer/AFPSessionHandler+FileOps.swift")
        self.assertEqual(asan_sum.line, 295)
        self.assertEqual(asan_sum.col, 12)

        ubsan = next(d for d in diags if d.kind == "UBSan")
        self.assertEqual(ubsan.file, "Sources/AFPServer/AFPSessionHandler+FileOps.swift")
        self.assertEqual(ubsan.line, 296)
        self.assertEqual(ubsan.col, 18)

    def test_undefined_behavior_fails_a_run_that_exits_with_zero(self) -> None:
        for path, expected in [
            ("Sources/AppleTalkCore/AEP.swift", 1),
            ("/tmp/build/checkouts/swift-nio/Sources/CNIOLLHTTP/c_nio_llhttp.c", 0),
        ]:
            line = f"{path}:12:3: runtime error: signed integer overflow"
            with contextlib.redirect_stdout(io.TextIOWrapper(io.BytesIO())):
                code = mod.run_command_and_annotate(["echo", line], title="UBSan", repo_root=REPO_ROOT)
            self.assertEqual(code, expected, path)

    def test_slow_downstream_stdout_never_backpressures_child_pipe(self) -> None:
        """Child emitting >256 KiB (>4x macOS pipe size) must finish immediately even if sys.stdout stalls."""
        import time

        class _SlowStdoutBuffer:
            def __init__(self) -> None:
                self.captured = bytearray()
                self.write_calls = 0

            def write(self, b: bytes) -> int:
                self.write_calls += 1
                time.sleep(0.05)
                self.captured.extend(b)
                return len(b)

            def flush(self) -> None:
                pass

        class _FakeStdout:
            def __init__(self) -> None:
                self.buffer = _SlowStdoutBuffer()
                self.text_parts: list[str] = []

            def write(self, s: str) -> int:
                self.text_parts.append(s)
                return len(s)

            def flush(self) -> None:
                pass

        with tempfile.TemporaryDirectory() as tmpdir:
            timing_file = Path(tmpdir) / "child_elapsed.txt"
            summary_path = Path(tmpdir) / "summary.md"
            # Emit 300 KiB of UTF-8 Swift Testing lines (>> 64 KiB macOS pipe buffer)
            # and record how long the child spent writing to stdout.
            child_code = (
                "import sys, time\n"
                "t0 = time.monotonic()\n"
                "line = '✔ Test \"Slow stdout burst check — café\" passed after 0.001 seconds.\\n'\n"
                "for _ in range(4200):\n"
                "    sys.stdout.write(line)\n"
                "sys.stdout.flush()\n"
                f"open({str(timing_file)!r}, 'w').write(f'{{time.monotonic() - t0:.4f}}')\n"
            )
            fake_out = _FakeStdout()
            orig_stdout = sys.stdout
            try:
                sys.stdout = fake_out  # type: ignore[assignment]
                rc = mod.run_command_and_annotate(
                    [sys.executable, "-c", child_code],
                    title="Backpressure Smoke",
                    repo_root=REPO_ROOT,
                    summary_file=str(summary_path),
                )
            finally:
                sys.stdout = orig_stdout

            self.assertEqual(rc, 0)
            child_elapsed = float(timing_file.read_text(encoding="utf-8"))
            # With the dedicated reader thread draining 64 KiB chunks into RAM,
            # the child finishes writing 300 KiB well under 1s despite slow downstream writes.
            self.assertLess(child_elapsed, 1.0, f"Child blocked on stdout pipe for {child_elapsed:.3f}s")
            # Every single UTF-8 line must pass through intact.
            self.assertEqual(fake_out.buffer.captured.count(b"\n"), 4200)
            self.assertIn("café".encode("utf-8"), fake_out.buffer.captured)


if __name__ == "__main__":
    unittest.main(verbosity=2)
