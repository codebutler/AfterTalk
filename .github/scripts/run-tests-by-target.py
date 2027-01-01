#!/usr/bin/env python3
"""Run `swift test` once per test target, several targets at a time.

On macOS SwiftPM puts every test target into one bundle, so all tests share one process
and with it Swift's cooperative thread pool, which has one thread per core: three on
GitHub's runners. A test that computes for 20 seconds keeps one of the three for all that
time, and three of them leave none. Tests that wait for a network answer then miss their
deadlines, a different one on every run.

With a process per target each target has a pool of its own, and the system shares the
cores between the processes many times a second. Linux has always worked this way.

Usage:
  run-tests-by-target.py [--jobs 3] [--only PAPProtocolTests ...] -- swift test --skip-build ...

The tests are built first unless `--skip-build` is given. Each target's output is printed in one piece when it has
finished, so the lines of two targets never mix.
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
import threading
import time
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from typing import Iterable, Sequence

# These take longest, mostly because they wait. Starting them first keeps the end short.
SLOW_FIRST = ("AfterTalkCLITests", "AfterTalkMCPTests", "PAPProtocolTests", "AppleTalkCoreTests", "AFPSessionTests")

# `swift test list` prints `Target.Suite/test()`, or `Target.test()` for a test without a suite.
TEST_ID = re.compile(r"^([A-Za-z_]\w*)\.\S")

# Swift Testing's last line; macOS draws the mark with a private symbol.
RAN = re.compile(r"Test run with (\d+) tests?\b")


def targets_in(listing: str) -> list[str]:
    """The test targets in the output of `swift test list`, the slow ones first."""
    counts = Counter(m[1] for m in map(TEST_ID.match, listing.splitlines()) if m)
    slow = [name for name in SLOW_FIRST if name in counts]
    return slow + sorted(counts.keys() - set(slow), key=lambda name: (-counts[name], name))


def command_for(command: Sequence[str], target: str) -> list[str]:
    # `swift test list` has built everything. Without --ignore-lock the second `swift test`
    # waits for the first one to end.
    built = command if "--skip-build" in command else [*command, "--skip-build"]
    return [*built, "--ignore-lock", "--filter", rf"^{re.escape(target)}\."]


def problem(target: str, exit_code: int, output: str) -> str | None:
    """Why this target failed, if it did."""
    if exit_code != 0:
        return f"{target}: exit code {exit_code}"
    if not any(int(count) for count in RAN.findall(output)):
        return f"{target}: no test ran"
    return None


def run(command: Sequence[str], targets: Iterable[str], jobs: int) -> list[str]:
    printing = threading.Lock()

    def one(target: str) -> str | None:
        start = time.monotonic()
        done = subprocess.run(
            command_for(command, target), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace"
        )
        with printing:
            print(f"=== {target}, {time.monotonic() - start:.0f} s", flush=True)
            sys.stdout.write(done.stdout)
            sys.stdout.flush()
        return problem(target, done.returncode, done.stdout)

    with ThreadPoolExecutor(jobs) as pool:
        return [found for found in pool.map(one, targets) if found]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--jobs", type=int, default=3, help="test targets that run at the same time")
    parser.add_argument("--only", nargs="+", metavar="TARGET", help="run only these test targets")
    parser.add_argument("command", nargs=argparse.REMAINDER, help="-- swift test and its options")
    arguments = parser.parse_args()
    command = arguments.command[1:] if arguments.command[:1] == ["--"] else arguments.command
    if command[:2] != ["swift", "test"]:
        parser.error("expected `-- swift test ...`")

    listing = subprocess.run(["swift", "test", "list", *command[2:]], stdout=subprocess.PIPE, text=True)
    if listing.returncode != 0:
        # It says there why it can't load the tests.
        print(f"{listing.stdout}error: swift test list: exit code {listing.returncode}", flush=True)
        return listing.returncode
    targets = targets_in(listing.stdout)
    if arguments.only:
        missing = set(arguments.only) - set(targets)
        if missing:
            parser.error(f"no such test target: {', '.join(sorted(missing))}")
        targets = [name for name in targets if name in arguments.only]
    if not targets:
        print("error: found no tests", flush=True)
        return 1

    problems = run(command, targets, arguments.jobs)
    for found in problems:
        print(f"error: {found}", flush=True)
    print(f"{len(targets) - len(problems)} of {len(targets)} test targets passed", flush=True)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
