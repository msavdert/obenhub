#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Build the weekly observation record of a target (ADR 0011, decision 5).

    target-window.py [--target homelab|box] [--week 2026-W50] [--append] [--vm URL] [--vl URL] [--expected CLUSTER=N ...]

One JSON object for one ISO week (Monday 00:00 UTC to the next Monday), from the
stack's VictoriaMetrics and VictoriaLogs (targets/homelab/mon, ports in
config.sh). Printed to stdout; with --append added as a line to
targets/<target>/results/windows.jsonl, which refuses a week that is already
there. The default week is the last complete one; a week that has not ended is
refused.

The stack holds two targets (ADR 0011, addendum of 2026-12-31): the homelab
(default) and the box that hosts the labs (--target box, targets/box). An alert
is the box's when its service.instance.id is one of the box's two (BOX_HOST,
BOX_COLLECTOR); every other alert is the homelab's. The box's record has the
same fields, with these differences: commits are those that touch what its
Collector and the stack load for it; expected is {"<host>": 1}; a minute is
covered when the host reported system.uptime, the heartbeat of its series, and
vmalert recorded the box's inventory entry (obenhub.expected_target), which it
does only with the box's configuration loaded; rules_minutes counts the latter.
No series shows that the host rules were evaluated, so a record of the box is
refused when vmalert has no rule group "host" at record time (that says nothing
about the minutes of the week).

Fields:

- week, start, end: the week, ISO 8601 UTC.
- commits: short hashes of the commits on main in the week that touch what the
    target runs (homelab: targets/homelab, packs, lab/mon, lab/k8s/otel; box:
    TARGETS below). The repository's
    record of changes, not a deploy log: take out by hand what the stack had not
    loaded (vmalert reads its rules at start; W52 of 2026 held 36, 10 were loaded).
- expected: instances per cluster ({"homelab-postgres": 3, ...}), read at record
    time from spec.instances of the CloudNativePG Cluster objects (kubectl), or
    --expected. Counts, not pod names: a pod CloudNativePG replaces under a new
    name still counts, and the pods of the moment of recording are not
    assumed to be those of the week. The number is the one at record time, so
    record the week soon after it ends (assumption: spec.instances did not
    change during the week; a change is a reason to read the store by hand).
- minutes, covered: the minutes of the week, and those in which, for every
    cluster, at least the expected number of distinct instances
    (service.instance.id) reported postgresql.collection.heartbeat (the
    heartbeat series of the postgresql receiver) within the minute. coverage is
    covered / minutes, not rounded.
- alerts: every alert delivered as a firing notification in the week
    (Alertmanager sink in VictoriaLogs, Watchdog left out): alertname, cluster,
    instance, first, last, count, and the explanation to fill in by hand in the
    pull request that commits the record: "unexplained" (the placeholder),
    "fault" (what happened, from the homelab's own record) or "rule-change" (the
    pull request); detail names it.

The window is only as good as the store: a lost store shows as missing
coverage (decision 6), the script does not hide it.
"""

import argparse
import datetime as dt
import json
import re
import subprocess
import sys
import urllib.parse
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
TARGET = HERE.parent
ROOT = TARGET.parent.parent
RESULTS = TARGET / "results" / "windows.jsonl"
HEARTBEAT = "postgresql.collection.heartbeat"
TARGET_PATHS = ["targets/homelab", "packs", "lab/mon", "lab/k8s/otel"]
# the box's identities, as targets/box/compose.yaml sets them
BOX_HOST = "agent-vm"
BOX_COLLECTOR = "otelcol-box"
# Per target: where records go, the heartbeat series and the selector that picks
# one expected entry of it, and the paths whose commits change what runs.
TARGETS = {
    "homelab": {
        "results": RESULTS,
        "heartbeat": HEARTBEAT,
        "selector": 'obenhub.cluster.name="{}"',
        "paths": TARGET_PATHS,
    },
    "box": {
        "results": ROOT / "targets" / "box" / "results" / "windows.jsonl",
        "heartbeat": "system.uptime",
        "selector": 'service.namespace="obenhub-target",service.name="host",service.instance.id="{}"',
        "paths": [
            "targets/box",
            "targets/homelab/mon",
            "packs/host",
            "packs/collector",
            "packs/otelcol-base.yaml",
            "deploy/collector/otelcol-tls.yaml",
            "lab/mon",
        ],
        # recorded by vmalert from mon/vmalert/inventory.yml
        "rules": {"heartbeat": "obenhub.expected_target", "selector": 'service.name="host",service.instance.id="{}"'},
        "rule_group": "host",
    },
}


def normalise_week(week: str) -> str:
    """2026-W5 and 2026-W05 are the same week: the form is YYYY-Www from the ISO calendar."""
    m = re.fullmatch(r"(\d{4})-W(\d{1,2})", week)
    if not m:
        raise ValueError(week)
    monday = dt.date.fromisocalendar(int(m[1]), int(m[2]), 1)
    iso_week = monday.isocalendar()
    return f"{iso_week.year}-W{iso_week.week:02d}"


def same_week(recorded: str, week: str) -> bool:
    try:
        return normalise_week(recorded) == week
    except ValueError:
        return recorded == week


def week_bounds(week: str) -> tuple[dt.datetime, dt.datetime]:
    year, _, num = normalise_week(week).partition("-W")
    monday = dt.date.fromisocalendar(int(year), int(num), 1)
    start = dt.datetime(monday.year, monday.month, monday.day, tzinfo=dt.UTC)
    return start, start + dt.timedelta(days=7)


def last_complete_week(now: dt.datetime) -> str:
    monday = now.date() - dt.timedelta(days=now.weekday())
    prev = monday - dt.timedelta(days=7)
    iso = prev.isocalendar()
    return f"{iso.year}-W{iso.week:02d}"


def iso(t: dt.datetime) -> str:
    return t.strftime("%Y-%m-%dT%H:%M:%SZ")


def http_get(url: str, data: dict[str, str]) -> str:
    body = urllib.parse.urlencode(data).encode()
    with urllib.request.urlopen(urllib.request.Request(url, data=body), timeout=120) as r:  # noqa: S310
        return r.read().decode()


def minutes_with_expected(
    vm: str, target: dict, name: str, expected: int, start: dt.datetime, end: dt.datetime
) -> set[int]:
    """Minute-end timestamps (unix seconds) at which the entry had >= expected instances with a heartbeat."""
    series = f"{target['heartbeat']}{{{target['selector'].format(name)}}}"
    query = f"count(count by (service.instance.id) (count_over_time({series}[1m])))"
    out = json.loads(
        http_get(
            f"{vm}/api/v1/query_range",
            {
                "query": query,
                # the first evaluation covers the first minute, the last one the last minute
                "start": str(int(start.timestamp()) + 60),
                "end": str(int(end.timestamp())),
                "step": "60",
            },
        )
    )
    if out.get("status") != "success":
        raise SystemExit(f"VictoriaMetrics query failed: {out}")
    seen: set[int] = set()
    for series in out["data"]["result"]:
        for ts, value in series["values"]:
            if float(value) >= expected:
                seen.add(int(ts))
    return seen


def coverage(vm: str, target: dict, expected: dict[str, int], start: dt.datetime, end: dt.datetime) -> set[int]:
    covered: set[int] | None = None
    for cluster, count in expected.items():
        got = minutes_with_expected(vm, target, cluster, count, start, end)
        covered = got if covered is None else covered & got
    return covered or set()


def has_rule_group(vmalert: str, name: str) -> bool:
    with urllib.request.urlopen(f"{vmalert}/api/v1/rules", timeout=30) as r:  # noqa: S310
        groups = json.loads(r.read().decode())["data"]["groups"]
    return any(g["name"] == name and any(rule["type"] == "alerting" for rule in g["rules"]) for g in groups)


def alerts(vl: str, box: bool, start: dt.datetime, end: dt.datetime) -> list[dict]:
    query = (
        f"_time:[{iso(start)}, {iso(end)}) status:=firing -commonLabels.alertname:=Watchdog "
        "| stats by (commonLabels.alertname, commonLabels.obenhub_cluster_name, commonLabels.service_instance_id) "
        "min(_time) as first, max(_time) as last, count() as n"
    )
    rows = []
    for line in http_get(f"{vl}/select/logsql/query", {"query": query}).splitlines():
        if not line.strip():
            continue
        r = json.loads(line)
        if (r.get("commonLabels.service_instance_id", "") in (BOX_HOST, BOX_COLLECTOR)) != box:
            continue
        rows.append(
            {
                "alertname": r.get("commonLabels.alertname", ""),
                "cluster": r.get("commonLabels.obenhub_cluster_name", ""),
                "instance": r.get("commonLabels.service_instance_id", ""),
                "first": r["first"],
                "last": r["last"],
                "count": int(r["n"]),
                "explanation": "unexplained",
                "detail": "",
            }
        )
    rows.sort(key=lambda a: (a["first"], a["alertname"], a["cluster"], a["instance"]))
    return rows


def commits(paths: list[str], start: dt.datetime, end: dt.datetime) -> list[str]:
    ref = "main"
    probe = subprocess.run(
        ["git", "-C", str(ROOT), "rev-parse", "--verify", "-q", ref], capture_output=True, check=False
    )
    if probe.returncode != 0:
        ref = "HEAD"
    out = subprocess.run(
        [
            "git", "-C", str(ROOT), "log", ref, "--first-parent", "--format=%h",
            f"--since={iso(start)}", f"--until={iso(end)}", "--", *paths,
        ],
        capture_output=True,
        text=True,
        check=True,
    )  # fmt: skip
    return out.stdout.split()


def live_expected() -> dict[str, int]:
    cfg = subprocess.run(
        ["bash", "-c", f'. "{TARGET}/config.sh"; echo "$CNPG_CLUSTERS"; echo "$KUBECONFIG"'],
        capture_output=True,
        text=True,
        check=True,
    ).stdout.split("\n")
    found: dict[str, int] = {}
    for entry in cfg[0].split():
        ns_name, _, obs = entry.partition("=")
        ns, _, name = ns_name.partition("/")
        out = subprocess.run(
            ["kubectl", "--kubeconfig", cfg[1], "-n", ns, "get", "cluster", name, "-o", "jsonpath={.spec.instances}"],
            capture_output=True,
            text=True,
            check=True,
        )
        found[obs] = int(out.stdout)
    return found


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--target", choices=sorted(TARGETS), default="homelab")
    ap.add_argument("--week", help="ISO week, 2026-W50 (default: the last complete week)")
    ap.add_argument("--vm", default="http://127.0.0.1:64428")
    ap.add_argument("--vl", default="http://127.0.0.1:64429")
    ap.add_argument("--vmalert", default="http://127.0.0.1:64880", help="asked for the host rules (box)")
    ap.add_argument(
        "--expected",
        help="space separated <cluster>=<instances>; default: spec.instances of the Cluster objects, read with kubectl"
        f" (box: {BOX_HOST}=1)",
    )
    ap.add_argument("--append", action="store_true", help="append the record to targets/<target>/results/windows.jsonl")
    ap.add_argument("--results", type=Path, help="that file, elsewhere (tests)")
    ap.add_argument("--now", help="ISO 8601 UTC time to use as now (tests)")
    ap.add_argument("--no-commits", action="store_true", help="leave the commits list empty (tests)")
    args = ap.parse_args()
    target = TARGETS[args.target]
    results = args.results or target["results"]
    box = args.target == "box"

    now = dt.datetime.fromisoformat(args.now) if args.now else dt.datetime.now(dt.UTC)
    try:
        week = normalise_week(args.week or last_complete_week(now))
        start, end = week_bounds(week)
    except ValueError:
        print(f"target-window: bad week {args.week!r}, want 2026-W50", file=sys.stderr)
        return 2
    if end > now:
        print(f"target-window: week {week} ends {iso(end)}, not complete yet", file=sys.stderr)
        return 1
    if args.append and results.exists():
        for line in results.read_text().splitlines():
            if line.strip() and same_week(json.loads(line).get("week", ""), week):
                print(f"target-window: {week} is already in {results}", file=sys.stderr)
                return 1
    if args.expected:
        expected = dict(sorted(kv.split("=", 1) for kv in args.expected.split()))
    else:
        expected = {BOX_HOST: 1} if box else live_expected()
    expected = {c: int(n) for c, n in expected.items()}
    if not expected or min(expected.values()) < 1:
        print("target-window: no expected instances", file=sys.stderr)
        return 1

    if box and not has_rule_group(args.vmalert, target["rule_group"]):
        print(
            f"target-window: vmalert has no rule group {target['rule_group']!r}, so no host alert could have come:"
            " no record. Load the rules (mise run target:homelab:mon:up) and see targets/box/README.md",
            file=sys.stderr,
        )
        return 1
    minutes = int((end - start).total_seconds() // 60)
    covered_minutes = coverage(args.vm, target, expected, start, end)
    rules_minutes = None
    if box:
        recorded = coverage(args.vm, target["rules"], expected, start, end)
        rules_minutes = len(recorded)
        covered_minutes &= recorded
        if rules_minutes < minutes:
            print(
                f"target-window: vmalert recorded the box's inventory in {rules_minutes} of {minutes} minutes;"
                " the others are not covered",
                file=sys.stderr,
            )
    covered = len(covered_minutes)
    record = {
        "week": week,
        "start": iso(start),
        "end": iso(end),
        "commits": [] if args.no_commits else commits(target["paths"], start, end),
        "expected": expected,
        "minutes": minutes,
        "covered": covered,
        **({} if rules_minutes is None else {"rules_minutes": rules_minutes}),
        "coverage": covered / minutes,
        "alerts": alerts(args.vl, box, start, end),
    }
    line = json.dumps(record, separators=(",", ":"))
    print(line)
    if args.append:
        results.parent.mkdir(parents=True, exist_ok=True)
        with results.open("a") as f:
            f.write(line + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
