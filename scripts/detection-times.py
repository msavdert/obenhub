#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Print how long each alert took to arrive in the lab runs, and hold critical alerts to an upper bound.

    detection-times.py [--check] [--root DIR]

Reads lab/*/results/runs.jsonl (not the managed and adb labs, which keep one file per provider): the passing records,
from a clean tree, of the scenarios still in the lab's suite.txt or long.txt. The time of an alert is that of its first
firing notification (`detected_at`) minus the start of the fault (`inject`), or minus the end of inject() for the
entries of FROM_INJECT_END, or minus the moment the victim's PostgreSQL stopped for those of FROM_VICTIM_DOWN. An alert with two tiers (one name, two severities) counts from whichever tier was delivered
first: the record does not say which one it was.

Without --check: one line per alert, lab and scenario with the number of runs, the median, the longest and the newest.
With --check: exit 1 when, in the newest run of a scenario, a critical alert took longer than its bound (BOUND_OF, else
BOUND) or an alert is one that no pack has, and when an entry of FROM_INJECT_END or NO_BOUND matches nothing in the newest runs. Older runs are
history and do not count.
"""

import argparse
import datetime as dt
import fnmatch
import json
import re
import statistics
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import packalerts  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
# Seconds. A target that vanished is the slowest by construction: for most targets a 2 minute window, a 1 minute hold,
# then the scrape, the evaluation and the delivery (about 230 s in the labs). The rest is margin.
BOUND = 300
# These two are held to less: PostgreSQL is down, or the cluster takes no writes.
BOUND_OF = {"PostgresTargetAbsent": 120, "PatroniNoWritablePrimary": 120}
# (lab, scenario, pattern of the EXPECT entry): the fault itself is the last step of inject(), after waits that have
# nothing to do with detection, so the time counts from the end of inject().
FROM_INJECT_END = {
    # waits for a timed checkpoint and writes WAL first; the CHECKPOINT that invalidates the slot comes last
    ("slice1", "slot-invalidated", "PostgresReplicationSlotInvalidated:*"),
    # both wait for headroom under PostgresCheckpointsRequested before the page is damaged
    ("slice1", "backup-checksum-error", "PgBackRestBackupChecksumError:*"),
    ("slice1", "data-corrupted", "PostgresDataCorruption:*"),
    # turns failsafe_mode on and waits until every node has it; the two etcd members are stopped last
    ("pgha", "failsafe-active", "*"),
    ("stage3", "failsafe-active", "*"),
    # the leader loses its last standby in step 2, the end of inject(). The first standby is cut in step 1, some 35 s
    # or more earlier: its PostgresStandbyNotStreaming reads that much too short, the entry does not say which is which
    ("pgha", "synchronous-standby-cut", "PostgresSynchronousStandbyMissing:*"),
    ("pgha", "synchronous-standby-cut", "PostgresStandbyNotStreaming:*"),
    # the standby is shut down only after the alerts of the primary were delivered
    ("oracle", "pair-down", "OracleTargetAbsent:CDB19_STBY"),
}
# (lab, scenario, pattern of the EXPECT entry): what the alert reports is a consequence of the fault that comes at a time
# the scenario does not control, so the time counts from the stop of the victim's PostgreSQL as extra.member_states has
# it (victim_down). Which alerts the scenario expects depends on the outcome, so a row may match none.
FROM_VICTIM_DOWN = {
    # PostgreSQL stays up on a full disk for seconds to minutes (300 s in suite pgha-20261227T085935Z-00895a0)
    ("pgha", "filesystem-full", "PatroniPrimaryNotRunning:*"),
}
# (lab, scenario, pattern of the EXPECT entry): critical alerts that are printed but not held to BOUND.
NO_BOUND = {
    # Oracle lists a new tablespace in DBA_TABLESPACE_USAGE_METRICS only minutes after its creation (see the scenario)
    ("oracle", "temp-exhausted", "OracleTablespaceUsageHigh:*"),
}


def matching(table, lab, scenario, entry):
    """The rows of a table above that name this EXPECT entry."""
    return {row for row in table if row[:2] == (lab, scenario) and fnmatch.fnmatchcase(entry, row[2])}


def parse_time(text):
    # nanoseconds: datetime reads at most six digits
    return dt.datetime.fromisoformat(re.sub(r"(\.\d{6})\d+", r"\1", text).replace("Z", "+00:00"))


def victim_down(record, seen):
    """Start of the last stretch, begun before the alert was seen, in which the victim's PostgreSQL did not run or the
    victim was not listed; the start of the fault when the record has none."""
    extra = record.get("extra") or {}
    since, was_down = parse_time(record["inject"]), False
    for state in extra.get("member_states") or []:
        at = parse_time(extra["fault_start"]) + dt.timedelta(seconds=state["seconds"])
        if at > seen:
            break
        mine = [m for m in state["members"].split(", ") if m.startswith(f"{extra['victim']} ")]
        down = not (mine and mine[0].endswith((" running", " streaming")))
        if down and not was_down:
            since = at
        was_down = down
    return since


def severities(root):
    """{alert name: set of severities} of every pack."""
    found = {}
    for path in sorted([*root.glob("packs/*/rules.yml"), *root.glob("packs/*/log-rules.yml")]):
        for alert in packalerts.parse_rules(path):
            found.setdefault(alert["name"], set()).add(alert["severity"])
    return found


def read_runs(root):
    """({(lab, scenario, EXPECT entry): [seconds, oldest run first]}, the keys the newest run of each scenario has)"""
    times, newest = {}, {}
    for path in sorted(root.glob("lab/*/results/runs.jsonl")):
        lab = path.parent.parent
        lists = [lab / "scenarios" / name for name in ("suite.txt", "long.txt")]
        current = {line.strip() for f in lists if f.exists() for line in f.read_text(encoding="utf-8").splitlines()}
        records = [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]
        for r in sorted((r for r in records if r.get("inject")), key=lambda r: parse_time(r["inject"])):
            if r["pass"] is not True or r.get("git_dirty") or r["scenario"] not in current:
                continue
            if "detected_at" not in r:  # written before the field existed
                continue
            entries = {entry: seen for entry, seen in r["detected_at"].items() if seen is not None}
            newest[lab.name, r["scenario"]] = {(lab.name, r["scenario"], entry) for entry in entries}
            for entry, seen in entries.items():
                key = (lab.name, r["scenario"], entry)
                seconds = (parse_time(seen) - parse_time(r["inject"])).total_seconds()
                if matching(FROM_INJECT_END, *key):
                    seconds -= r["inject_seconds"]
                if matching(FROM_VICTIM_DOWN, *key):
                    seconds = (parse_time(seen) - victim_down(r, parse_time(seen))).total_seconds()
                times.setdefault(key, []).append(seconds)
    return times, set().union(*newest.values())


def problems(times, newest, tiers):
    out, used = [], set()
    for key in sorted(newest):
        lab, scenario, entry = key
        name, seconds = entry.split(":")[0], times[key][-1]
        unbounded = matching(NO_BOUND, *key)
        used |= unbounded | matching(FROM_INJECT_END, *key)
        start = "the victim stopped" if matching(FROM_VICTIM_DOWN, *key) else "the fault"
        if name not in tiers:
            out.append(f"{lab} {scenario}: no pack has an alert {name}")
        elif "critical" in tiers[name] and seconds > (bound := BOUND_OF.get(name, BOUND)) and not unbounded:
            out.append(f"{lab} {scenario}: {entry} arrived {seconds:.0f} s after {start}, bound {bound} s")
    for name in sorted(BOUND_OF.keys() - tiers.keys()):
        out.append(f"{name}: has a bound in detection-times.py, but no pack has the alert")
    for row in sorted((FROM_INJECT_END | NO_BOUND) - used):
        out.append(f"{' '.join(row)}: listed in detection-times.py, but the newest passing runs have no such alert")
    return out


def table(times, tiers):
    rows = [("alert", "severity", "lab", "scenario", "runs", "median", "longest", "newest")]
    for (lab, scenario, entry), s in sorted(times.items(), key=lambda kv: (kv[0][2], kv[0])):
        severity = "/".join(sorted(tiers.get(entry.split(":")[0], {"unknown"})))
        numbers = (f"{x:.0f}" for x in (statistics.median(s), max(s), s[-1]))
        rows.append((entry, severity, lab, scenario, str(len(s)), *numbers))
    widths = [max(len(r[i]) for r in rows) for i in range(len(rows[0]))]
    return [
        "  ".join(c.ljust(w) if i < 4 else c.rjust(w) for i, (c, w) in enumerate(zip(r, widths, strict=True)))
        for r in rows
    ]


def main(argv=None):
    p = argparse.ArgumentParser(description="time to detect per alert, from the lab records")
    p.add_argument("--check", action="store_true", help="exit 1 when a critical alert arrived later than its bound")
    p.add_argument("--root", type=Path, default=ROOT)
    args = p.parse_args(argv)
    (times, newest), tiers = read_runs(args.root), severities(args.root)
    if not times:
        sys.exit(f"{args.root}: no passing record with detected_at under lab/*/results/runs.jsonl")
    if not args.check:
        print("\n".join(table(times, tiers)))
        return 0
    found = problems(times, newest, tiers)
    for line in found:
        print(line, file=sys.stderr)
    held = sum("critical" in tiers.get(k[2].split(":")[0], ()) and not matching(NO_BOUND, *k) for k in newest)
    print(f"detection times: {held} critical alerts of the newest runs checked, {len(found)} problem(s)")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
