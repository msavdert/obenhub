#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""The 1.0 criterion over targets/homelab/results/windows.jsonl (ADR 0011, decision 5).

    check-target-windows.py [--target homelab|box] [--status] [--file windows.jsonl]

--target box applies the same rule to targets/box/results/windows.jsonl (the
box that hosts the labs, roadmap section 8); the 1.0 criterion reads the
homelab's alone.

Passes (exit 0) when the last four records are consecutive weeks, each with
coverage >= 0.99 (covered / minutes compared exactly, the stored ratio only
when the minute counts are missing) and no alert whose explanation is "unexplained" (or missing,
or not one of fault, rule-change). Records are read in file order and must
be in ascending weeks. --status prints the current streak (the run of good
consecutive weeks that ends at the last record) and always exits 0.
scripts/check-evidence.sh does not read these records.
"""

import argparse
import datetime as dt
import json
import sys
from pathlib import Path

TARGETS = Path(__file__).resolve().parent.parent.parent
NEED = 4
MIN_COVERAGE = 0.99
EXPLAINED = {"fault", "rule-change"}


def load(path: Path) -> list[dict]:
    if not path.exists():
        return []
    records = []
    for n, line in enumerate(path.read_text().splitlines(), 1):
        if line.strip():
            try:
                records.append(json.loads(line))
            except json.JSONDecodeError as e:
                raise SystemExit(f"{path}:{n}: not JSON: {e}") from e
    return records


def problems(rec: dict) -> list[str]:
    out = []
    covered, minutes = rec.get("covered"), rec.get("minutes")
    if type(covered) is int and type(minutes) is int and 0 <= covered <= minutes and minutes > 0:
        # exact: covered / minutes >= 99 / 100 without a float or a rounded stored ratio
        if covered * 100 < minutes * 99:
            out.append(f"coverage {covered}/{minutes} minutes below {MIN_COVERAGE}")
    elif covered is not None or minutes is not None:
        out.append(f"covered/minutes invalid: {covered!r}/{minutes!r}")
    else:
        cov = rec.get("coverage")
        if not isinstance(cov, int | float) or cov < MIN_COVERAGE:
            out.append(f"coverage {cov} below {MIN_COVERAGE}")
    alerts = rec.get("alerts")
    if not isinstance(alerts, list):
        return out + [f"alerts is {type(alerts).__name__}, not a list"]
    for a in alerts:
        if a.get("explanation") not in EXPLAINED:
            out.append(f"alert {a.get('alertname')} {a.get('cluster')}/{a.get('instance')} is {a.get('explanation')!r}")
    return out


def monday(rec: dict) -> dt.date:
    return dt.date.fromisoformat(rec["start"][:10])


def streak(records: list[dict]) -> list[dict]:
    """The good records at the end that are consecutive weeks, oldest first."""
    run: list[dict] = []
    for rec in reversed(records):
        if problems(rec):
            break
        if run and monday(run[0]) - monday(rec) != dt.timedelta(days=7):
            break
        run.insert(0, rec)
    return run


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--target", choices=["homelab", "box"], default="homelab")
    ap.add_argument("--status", action="store_true")
    ap.add_argument("--file", type=Path)
    args = ap.parse_args()
    records = load(args.file or TARGETS / args.target / "results" / "windows.jsonl")
    for prev, nxt in zip(records, records[1:], strict=False):
        if monday(nxt) <= monday(prev):
            print(f"check-target-windows: {nxt['week']} does not follow {prev['week']}", file=sys.stderr)
            return 1
    run = streak(records)
    if args.status:
        span = f" ({run[0]['week']} .. {run[-1]['week']})" if run else ""
        print(f"streak: {len(run)} of {NEED} consecutive good weeks{span}")
        if records and problems(records[-1]):
            print(f"last record {records[-1]['week']} is not good: " + "; ".join(problems(records[-1])))
        return 0
    last = records[-NEED:]
    if len(last) < NEED:
        print(f"check-target-windows: {len(records)} records, {NEED} needed", file=sys.stderr)
        return 1
    bad = False
    for rec in last:
        for p in problems(rec):
            print(f"check-target-windows: {rec['week']}: {p}", file=sys.stderr)
            bad = True
    for prev, nxt in zip(last, last[1:], strict=False):
        if monday(nxt) - monday(prev) != dt.timedelta(days=7):
            print(f"check-target-windows: {prev['week']} and {nxt['week']} are not consecutive", file=sys.stderr)
            bad = True
    if bad:
        return 1
    print(f"check-target-windows: ok, {last[0]['week']} .. {last[-1]['week']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
