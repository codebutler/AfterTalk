#!/usr/bin/env python3
"""Keep one open issue for each workflow that fails on main, and close it when main passes again.

Some checks run only after a merge, so nobody is looking at the pull request any more when they fail.
Nobody is assigned: whoever works on the repository looks for the label before merging.

Run by `.github/workflows/main-health.yml` with RUN set to the finished run as JSON.
"""

from __future__ import annotations

import json
import os
import subprocess
from typing import Any, Callable

LABEL = "main-broken"
FAILED = ("failure", "timed_out", "startup_failure")


def gh(path: str, method: str = "GET", **fields: Any) -> Any:
    command = ["gh", "api", "-X", method, path]
    if fields:
        command += ["--input", "-"]
    done = subprocess.run(command, input=json.dumps(fields), stdout=subprocess.PIPE, text=True, check=True)
    return json.loads(done.stdout) if done.stdout.strip() else None


def report(run: dict[str, Any], repository: str, api: Callable[..., Any] = gh) -> str:
    """What was done."""
    nightly = run["event"] == "schedule"
    path = f"repos/{repository}"
    # An older run that is started again says nothing about main as it is now.
    runs = f"{path}/actions/workflows/{run['workflow_id']}/runs?branch=main&event={run['event']}&status=completed&per_page=50"
    newer = [other for other in api(runs)["workflow_runs"] if other["run_number"] > run["run_number"]]
    if any(other["conclusion"] in (*FAILED, "success") for other in newer):
        return "nothing to do"

    title = f"Main is broken: {run['name']}{' (nightly)' if nightly else ''}"
    found = [i for i in api(f"{path}/issues?labels={LABEL}&state=open&per_page=100") if i["title"] == title]
    # As code, so that an `@name` in the message calls nobody.
    message = run["head_commit"]["message"].splitlines()[0].replace("`", "'")
    commit = f"{run['head_sha'][:7]} (`{message}`)"

    if run["conclusion"] == "success":
        for issue in found:
            number = issue["number"]
            api(f"{path}/issues/{number}/comments", "POST", body=f"Main passes again: {commit}, {run['html_url']}")
            api(f"{path}/issues/{number}", "PATCH", state="closed", state_reason="completed")
        return "closed" if found else "nothing to do"
    if run["conclusion"] not in FAILED:
        return "nothing to do"  # A cancelled run says nothing about main.

    jobs = api(f"{path}/actions/runs/{run['id']}/jobs?per_page=100")["jobs"]
    failed = [f"- [{job['name']}]({job['html_url']})" for job in jobs if job["conclusion"] in FAILED]
    body = "\n".join([f"{run['name']} failed on {commit}: {run['html_url']}", "", *failed])
    if found:
        api(f"{path}/issues/{found[0]['number']}/comments", "POST", body=body)
        return "commented"
    body += (
        "\n\nThe cause may be in an earlier merge too: this check runs on main only, and only for the newest commit when "
        "merges come close together.\n\nFix this before other pull requests are merged. If the failure looks random, run "
        "the failed jobs again once. This issue closes by itself when the same workflow passes on main."
    )
    api(f"{path}/issues", "POST", title=title, body=body, labels=[LABEL])
    return "opened"


if __name__ == "__main__":
    print(report(json.loads(os.environ["RUN"]), os.environ["GITHUB_REPOSITORY"]))
