#!/usr/bin/env python3
"""Give every source file a date that depends only on its content, so a saved build can be used again.

Swift's incremental build compiles a file again when its date differs from the one in the last build. A checkout
gives all files today's date, so everything was compiled again although the cache had main's build. With a date made
from the content, a file has the same date in every checkout until it changes.

Two different versions of a file get the same date once in 200 million cases. The nightly run builds from scratch.

Usage: dates_from_content.py [folder ...]

A folder that is named is done even if its name is skipped elsewhere, such as `.build/checkouts`, the packages.
"""

from __future__ import annotations

import hashlib
import os
import sys

# Dates from 2017 to 2023: never in the future, and plain whole seconds, which every archive keeps.
FIRST, COUNT = 1_500_000_000, 200_000_000

# What a build makes.
SKIPPED = (".git", ".build", "DerivedData", "node_modules")


def date_for(content: bytes) -> int:
    return FIRST + int.from_bytes(hashlib.sha256(content).digest()[:8], "big") % COUNT


def set_dates(root: str) -> int:
    """Sets the date of every file under `root`, and returns how many there are."""
    count = 0
    for folder, folders, files in os.walk(root):
        folders[:] = [name for name in folders if name not in SKIPPED and not name.startswith(".build")]
        for name in files:
            path = os.path.join(folder, name)
            if os.path.islink(path):
                continue
            with open(path, "rb") as file:
                date = date_for(file.read())
            os.utime(path, (date, date))
            count += 1
    return count


if __name__ == "__main__":
    print(f"Set the dates of {sum(map(set_dates, sys.argv[1:] or ['.']))} files")
