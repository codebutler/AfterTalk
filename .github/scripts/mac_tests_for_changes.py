#!/usr/bin/env python3
"""Name the test targets that a pull request has to run on macOS.

Linux runs every test for every pull request, and main runs them all on macOS. What is left is code
that only a Mac compiles: for a changed file with a `#if os(macOS)` part, and for the helper, the tests
of its module run. A changed test file with such a part runs its own target.

Usage: CHANGED_FILES='["Sources/AppleTalkCore/BPFDevice.swift"]' mac_tests_for_changes.py
"""

from __future__ import annotations

import json
import os
import re
from pathlib import Path
from typing import Iterable

MAC_ONLY = re.compile(r"^\s*#(?:if|elseif)\b.*\bos\(macOS\)", re.MULTILINE)
MAC_MODULES = ("AfterTalkHelper",)


def test_targets(changed: Iterable[str], root: Path) -> list[str]:
    targets = set()
    for name in changed:
        parts = Path(name).parts
        if len(parts) < 3 or parts[0] not in ("Sources", "Tests") or not name.endswith(".swift"):
            continue
        module = parts[1]
        file = root / name
        if module in MAC_MODULES or (file.is_file() and MAC_ONLY.search(file.read_text(errors="replace"))):
            targets.add(module if parts[0] == "Tests" else f"{module}Tests")
    # Some modules have no tests, and TestSupport is not a test target.
    return sorted(name for name in targets if name.endswith("Tests") and (root / "Tests" / name).is_dir())


if __name__ == "__main__":
    print(" ".join(test_targets(json.loads(os.environ["CHANGED_FILES"] or "[]"), Path.cwd())))
