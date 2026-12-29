#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Check the products in eol.toml against endoflife.date.

A [[dates]] entry names files that state the end-of-life dates of PostgreSQL majors themselves (an alert rule and its
dashboard query). Each of their branches must carry the source's date and that date's epoch at 00:00 UTC for the
versions of its major, and every major of the source from `since` on must have a branch.

Exit 0: all cycles supported beyond warn_days and all stated dates equal to the source.
Exit 1: a cycle is EOL, ends within warn_days, a slug/cycle is unknown, or a stated date differs.
Exit 2: network or parse error.
"""

import json
import re
import sys
import tomllib
import urllib.error
import urllib.request
from datetime import date, datetime, timezone
from pathlib import Path

API = "https://endoflife.date/api/v1/products/{}/"
ROOT = Path(__file__).resolve().parent.parent
CONFIG = ROOT / "eol.toml"

# a quote as a rule file has it, or escaped as in the JSON of a dashboard
Q = r'\\?"'
BRANCH = re.compile(
    rf">=\s*(\d+)\s*<\s*(\d+)\)\s*\*\s*0\s*\+\s*(\d+),\s*{Q}postgresql\.server\.major_version{Q},\s*{Q}(\d+){Q},"
    rf"\s*{Q}postgresql\.server\.end_of_life_date{Q},\s*{Q}(\d{{4}}-\d\d-\d\d){Q}"
)
OLDER = re.compile(
    rf"<\s*(\d+)\)\s*\*\s*0,\s*{Q}postgresql\.server\.major_version{Q},\s*{Q}below (\d+){Q},"
    rf"\s*{Q}postgresql\.server\.end_of_life_date{Q},\s*{Q}before (\d{{4}}-\d\d-\d\d){Q}"
)


def fetch(slug):
    req = urllib.request.Request(API.format(slug), headers={"User-Agent": "obenhub-eol-check"})
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return json.load(resp)["result"]["releases"]
    except urllib.error.HTTPError as exc:
        if exc.code == 404:
            return None
        raise


def eol_of(release):
    """Return (is_eol_now, date_or_None) from an API release entry."""
    value = release.get("eolFrom")
    if isinstance(value, str):
        return False, date.fromisoformat(value)  # ValueError handled by caller
    if release.get("isEol") is True:
        return True, None
    return False, None


def date_problems(text, since, source):
    """What is wrong with the branches of one file; source is {major: date} of endoflife.date."""
    if since not in source:
        return [f"the source has no date for {since}"]
    text = re.sub(r"(?m)^\s*#.*$", "", text)  # a branch in a comment is none
    problems, stated = [], set()
    for low, high, epoch, major, day in BRANCH.findall(text):
        cycle = int(major)
        stated.add(cycle)
        if (int(low), int(high)) != (cycle * 10000, (cycle + 1) * 10000):
            problems.append(f"the branch of {major} selects {low} to {high}")
        if cycle not in source:
            problems.append(f"{major} is not a cycle of the source")
            continue
        want = source[cycle]
        if date.fromisoformat(day) != want:
            problems.append(f"{major} is stated as {day}, the source says {want}")
        midnight = int(datetime(want.year, want.month, want.day, tzinfo=timezone.utc).timestamp())
        if int(epoch) != midnight:
            problems.append(f"the epoch {epoch} of {major} is not {want} 00:00 UTC ({midnight})")
    older = OLDER.findall(text)
    if len(older) != 1:
        problems.append(f"{len(older)} branches for the majors below {since}, expected 1")
    else:
        version, major, day = older[0]
        if (int(version), int(major)) != (since * 10000, since) or date.fromisoformat(day) != source[since]:
            problems.append(
                f"the branch below {since} reads {version}, {major}, {day}; the source says {source[since]}"
            )
    missing = sorted(c for c in source if c >= since and c not in stated)
    if missing:
        problems.append(f"no branch for {', '.join(map(str, missing))}")
    return problems


def check_dates(entry):
    """Print one line per file of a [[dates]] entry; return the number of problems."""
    releases = fetch(entry["name"])
    if releases is None:
        print(f"dates: unknown product {entry['name']}")
        return 1
    source = {
        int(r["name"]): date.fromisoformat(r["eolFrom"])
        for r in releases
        if r.get("name", "").isdigit() and isinstance(r.get("eolFrom"), str)
    }
    count = 0
    for name in entry["files"]:
        problems = date_problems((ROOT / name).read_text(encoding="utf-8"), int(entry["since"]), source)
        for problem in problems:
            print(f"dates: {name}: {problem}")
        if not problems:
            print(f"dates: {name}: as the source")
        count += len(problems)
    return count


def main():
    cfg = tomllib.loads(CONFIG.read_text(encoding="utf-8"))
    warn_days = int(cfg.get("warn_days", 120))
    today = datetime.now(timezone.utc).date()
    rows, problems = [], 0
    for prod in cfg["product"]:
        try:
            releases = fetch(prod["name"])
        except (urllib.error.URLError, TimeoutError, OSError, ValueError, KeyError) as exc:
            print(f"network or parse error for {prod['name']}: {exc}", file=sys.stderr)
            return 2
        for cycle in prod["cycles"]:
            if releases is None:
                rows.append((prod["name"], cycle, "-", "-", "UNKNOWN PRODUCT"))
                problems += 1
                continue
            match = next((r for r in releases if r.get("name") == cycle), None)
            if match is None:
                rows.append((prod["name"], cycle, "-", "-", "UNKNOWN CYCLE"))
                problems += 1
                continue
            try:
                is_eol, eol_date = eol_of(match)
            except ValueError as exc:
                print(f"malformed eol date for {prod['name']} {cycle}: {exc}", file=sys.stderr)
                return 2
            if eol_date is not None:
                days = (eol_date - today).days
                if days <= 0:
                    status = "EOL"
                elif days <= warn_days:
                    status = "EOL SOON"
                else:
                    status = "ok"
                rows.append((prod["name"], cycle, str(eol_date), str(days), status))
            else:
                status = "EOL" if is_eol else "ok"
                rows.append((prod["name"], cycle, "-", "-", status))
            if status != "ok":
                problems += 1
    header = ("product", "cycle", "eol", "days", "status")
    widths = [max(len(str(r[i])) for r in rows + [header]) for i in range(5)]
    for row in [header] + rows:
        print("  ".join(str(c).ljust(w) for c, w in zip(row, widths, strict=True)).rstrip())
    for entry in cfg.get("dates", []):
        try:
            problems += check_dates(entry)
        except (urllib.error.URLError, TimeoutError, OSError, ValueError, KeyError) as exc:
            print(f"network or parse error for the dates of {entry['name']}: {exc}", file=sys.stderr)
            return 2
    print(f"warn_days={warn_days} today={today}")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
