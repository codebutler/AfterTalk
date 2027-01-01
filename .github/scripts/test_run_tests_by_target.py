import importlib.util
import sys
import time
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location("by_target", Path(__file__).with_name("run-tests-by-target.py"))
by_target = importlib.util.module_from_spec(spec)
spec.loader.exec_module(by_target)


class RunTestsByTarget(unittest.TestCase):
    def test_finds_every_target_slow_ones_first(self):
        listing = "\n".join(
            [
                "Building for debugging...",
                "UtilitiesTests.FooTests/bar()",
                "SharedTests.topLevel()",
                "SharedTests.Names/one()",
                "PAPProtocolTests.Jobs/print(copies:)",
                "[1/1] Planning build",
            ]
        )
        self.assertEqual(by_target.targets_in(listing), ["PAPProtocolTests", "SharedTests", "UtilitiesTests"])

    def test_filter_does_not_match_a_longer_name(self):
        command = by_target.command_for(["swift", "test"], "AFPTests")
        self.assertRegex("AFPTests.Suite/test()", command[-1])
        self.assertNotRegex("OldAFPTests.Suite/test()", command[-1])

    def test_a_target_that_runs_nothing_fails(self):
        self.assertIsNone(by_target.problem("A", 0, "✔ Test run with 12 tests in 2 suites passed after 1 seconds."))
        self.assertIn("no test ran", by_target.problem("A", 0, "✔ Test run with 0 tests passed after 0.001 seconds."))
        self.assertIn("exit code 5", by_target.problem("A", 5, "Test run with 12 tests"))

    def test_a_target_that_hangs_is_ended_and_its_open_tests_are_named(self):
        # Like `swift test`: the test program has a process group of its own, and the output is held back until it ends.
        script = """
import subprocess, sys
print('◇ Test "One (a)" started.')
print('◇ Test two() started.')
print('◇ Test "Three" started.')
print('✔ Test "One (a)" passed after 0.1 seconds.')
print('✔ Test "Three" with 2 test cases passed after 0.1 seconds.')
program = subprocess.Popen(["sleep", "60"], start_new_session=True)
program.wait()
print("the test program has ended")
"""
        start = time.monotonic()
        _, output, ended = by_target.run_limited([sys.executable, "-c", script], timeout=2)
        self.assertLess(time.monotonic() - start, 25)
        self.assertIn("the test program has ended", output)
        self.assertIn("Three", output)
        self.assertEqual(ended, "ended after 2 s, tests that had not finished: two()")

    def test_a_target_in_time_keeps_its_exit_code(self):
        self.assertEqual(by_target.run_limited(["sh", "-c", "echo a; exit 3"], timeout=30), (3, "a\n", None))


if __name__ == "__main__":
    unittest.main()
