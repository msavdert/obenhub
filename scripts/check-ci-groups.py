#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""`mise run check` is a list of groups that CI runs as separate jobs. Fails when check or a group
runs something itself instead of only depending on tasks, when a task is in two groups or twice
in one, when a check task is in no group (a lint:*, *-test, *:test, *-check or *:check task, or
one of check:evidence, that NOT_IN_CHECK does not name; an entry there that is stale fails too),
and when the matrix of .github/workflows/ci.yml does not name exactly the groups.

usage: check-ci-groups.py [ROOT]  (needs yq)
"""

import json
import subprocess
import sys
import tomllib
from collections import Counter
from pathlib import Path

# tasks that look like checks and are not part of `mise run check`; their descriptions say what they need
NOT_IN_CHECK = {
    "agent:event-runbook-test",  # part of agent:event-test
    "deploy:install-test",
    "deploy:k8s-test",
    "deploy:managed-test",
    "deploy:oracle-test",
    "deploy:vm-test",
    "lab:oracle:cdb26-check",
    "packs:oracle-lock-sql-test",
    "packs:oracle-sql-test",
    "target:box:windows:check",  # the 1.0 criterion, not a check of the code
    "target:homelab:windows:check",
}
CHECK_SUFFIXES = ("-test", ":test", "-check", ":check")


def gate_problems(jobs):
    """What would let the status `check` pass although a part did not run or failed."""
    part, gate = jobs.get("check-part", {}), jobs.get("check", {})
    found = []
    if set(part.get("strategy", {}).get("matrix", {})) != {"group"}:
        found.append("ci.yml, check-part: the matrix has more or less than the key group")
    if any("continue-on-error" in x for x in (part, *part.get("steps", []))):
        found.append("ci.yml, check-part: continue-on-error hides a failure from the gate")
    if gate.get("needs") != "check-part" or gate.get("if") != "always()" or gate.get("name", "check") != "check":
        found.append("ci.yml: the job check must need check-part, run always() and keep its name")
    return found


def problems(tasks, matrix):
    found = []
    groups = tasks["check"].get("depends", [])
    for name in ["check", *groups]:
        task = tasks.get(name)
        if task is None:
            found.append(f"{name}: no such task")
        elif "run" in task or "file" in task:
            found.append(f"{name}: runs something itself; it must only depend on tasks")
    bad = [g for g in groups if not g.startswith("check:")]
    if bad:
        found.append(f"check depends on {', '.join(bad)}: put a task into one of the groups, not into check")

    members = Counter(n for g in groups for n in tasks.get(g, {}).get("depends", []))
    for name, count in sorted(members.items()):
        if count > 1:
            found.append(f"{name}: {count} times in the groups of check")
        if name not in tasks:
            found.append(f"{name}: in a group of check, but no such task")

    wanted = {n for n in tasks if n.startswith("lint:") or n.endswith(CHECK_SUFFIXES)}
    wanted |= set(tasks.get("check:evidence", {}).get("depends", []))
    for name in sorted(wanted - set(members) - NOT_IN_CHECK):
        found.append(f"{name}: in no group of check (add it to one, or to NOT_IN_CHECK of scripts/check-ci-groups.py)")
    for name in sorted(NOT_IN_CHECK):
        if name not in tasks or name in members:
            found.append(f"{name}: stale entry of NOT_IN_CHECK")

    names = sorted(g.removeprefix("check:") for g in groups)
    if sorted(matrix) != names:
        found.append(f"ci.yml runs the groups {sorted(matrix)}, check has {names}")
    return found


def main():
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent
    with (root / "mise.toml").open("rb") as f:
        tasks = tomllib.load(f)["tasks"]
    query = ".jobs"
    workflow = subprocess.run(
        ["yq", "-o=json", query, str(root / ".github/workflows/ci.yml")], capture_output=True, text=True, check=True
    )
    jobs = json.loads(workflow.stdout)
    groups = jobs.get("check-part", {}).get("strategy", {}).get("matrix", {}).get("group", [])
    found = problems(tasks, groups) + gate_problems(jobs)
    for line in found:
        print(line, file=sys.stderr)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
