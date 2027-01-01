#!/usr/bin/env python3
"""Keep the two newest saved builds of each kind and delete the older ones.

Every run on main saves its builds under a name of its own, because a saved one can't be replaced. GitHub keeps 10 GB
for the repository and then deletes what was used longest ago, which can be another job's only copy. Two stay, because
a pull request may be loading the second newest right now.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
from typing import Iterable

# The end of the names in swift.yml and pages.yml: the kind, then the run and its attempt.
KEY = re.compile(r"^(.+-(?:build|xcode|wasm-embed|wasm-gui)-v\d+-)\d+-\d+$")


def outdated(caches: Iterable[dict], keep: int = 2) -> list[dict]:
    kept: dict[str, int] = {}
    old = []
    for cache in sorted(caches, key=lambda cache: cache["created_at"], reverse=True):
        kind = KEY.match(cache["key"])
        if not kind or cache["ref"] != "refs/heads/main":
            continue
        kept[kind[1]] = kept.get(kind[1], 0) + 1
        if kept[kind[1]] > keep:
            old.append(cache)
    return old


def main() -> None:
    path = f"repos/{os.environ['GITHUB_REPOSITORY']}/actions/caches"
    caches, page = [], 1
    while True:
        answer = subprocess.run(["gh", "api", f"{path}?per_page=100&page={page}"], check=True, stdout=subprocess.PIPE)
        found = json.loads(answer.stdout)["actions_caches"]
        caches += found
        if len(found) < 100:
            break
        page += 1
    print(f"{len(caches)} caches, {sum(cache['size_in_bytes'] for cache in caches) / 1e9:.1f} GB")
    for cache in outdated(caches):
        print(f"Delete {cache['key']}, {cache['size_in_bytes'] / 1e6:.0f} MB")
        # Another run may have deleted it already.
        subprocess.run(["gh", "api", "-X", "DELETE", f"{path}/{cache['id']}"], check=False)


if __name__ == "__main__":
    main()
