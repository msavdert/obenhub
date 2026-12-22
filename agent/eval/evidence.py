#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Is the evidence for each fact of an answer key in the backend? No model is called.

evidence.json holds, per scenario and fact id of answers/<scenario>.yaml, one query that returns something only when
the fact can be read from VictoriaMetrics (`metrics`, MetricsQL) or VictoriaLogs (`logs`, LogsQL), a `gap`: what the
lab does not collect, or `advice`: the fact is about what to do, so no telemetry can show it (not a collection gap). For
the newest row of each scenario in --runs, a query must return something while the fault was held and nothing before it
was injected (a query that is always true proves nothing).

usage: evidence.py --runs FILE [--scenario NAME] [--metrics URL] [--logs URL]
FILE has rows of lab/slice1/results/runs.jsonl; a row older than the backends' retention is reported as expired.
Exit 0: every fact is found, a recorded gap or advice; 1: evidence is missing or not specific; 2: usage, no backend, or
only expired rows and scenarios without a run stand in the way.
"""

import argparse
import json
import re
import sys
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
KINDS = ("metrics", "logs", "gap", "advice")
NOT_QUERIED = ("gap", "advice")
RETENTION = timedelta(days=7)  # VictoriaMetrics: set in the lab; VictoriaLogs: its default


def parse_time(text):
    """RFC 3339 to datetime; Alertmanager's nanoseconds are cut to microseconds."""
    return datetime.fromisoformat(re.sub(r"(\.\d{6})\d+", r"\1", text).replace("Z", "+00:00"))


def fact_ids(scenario):
    text = (HERE / "answers" / f"{scenario}.yaml").read_text(encoding="utf-8")
    return re.findall(r"^\s*- id: (\S+)$", text, re.M)


def load_queries(path=HERE / "evidence.json"):
    """evidence.json, checked: every scenario with an answer key, every fact, one kind each."""
    data = json.loads(path.read_text(encoding="utf-8"))
    keys = {p.stem for p in (HERE / "answers").glob("*.yaml")}
    if set(data) != keys:
        raise ValueError(f"scenarios differ from the answer keys: {sorted(set(data) ^ keys)}")
    for scenario, facts in data.items():
        if set(facts) != set(fact_ids(scenario)):
            raise ValueError(
                f"{scenario}: facts differ from the answer key: {sorted(set(facts) ^ set(fact_ids(scenario)))}"
            )
        for fact, spec in facts.items():
            if len(spec) != 1 or next(iter(spec)) not in KINDS:
                raise ValueError(f"{scenario}/{fact}: needs exactly one of {KINDS}")
    return data


def newest_rows(lines, scenarios):
    """The newest detected row of each scenario."""
    rows = {}
    for line in lines:
        if not line.strip():
            continue
        row = json.loads(line)
        name = row.get("scenario")
        if (
            name in scenarios
            and row.get("detected")
            and (name not in rows or parse_time(row["start"]) > parse_time(rows[name]["start"]))
        ):
            rows[name] = row
    return rows


def moments(row):
    """(before, start, held): 60 s before the start, the start, and up to 60 s into the hold."""
    start, detected = parse_time(row["start"]), parse_time(row["detected"])
    return start - timedelta(seconds=60), start, detected + timedelta(seconds=min(60, row.get("hold_seconds") or 0))


def get(url, params):
    with urllib.request.urlopen(f"{url}?{urllib.parse.urlencode(params)}", timeout=30) as r:
        return r.read().decode()


def found(kind, query, urls, begin, end):
    """True when the query returns something: metrics at `end`, logs between `begin` and `end`."""
    if kind == "metrics":
        body = json.loads(get(urls["metrics"] + "/api/v1/query", {"query": query, "time": end.timestamp()}))
        return bool(body["data"]["result"])
    params = {"query": query, "start": begin.isoformat(), "end": end.isoformat(), "limit": 1}
    return bool(get(urls["logs"] + "/select/logsql/query", params).strip())


def check(spec, row, urls, now):
    """'found', 'gap', 'advice', 'missing' (not there while held), 'always' (there before the fault too), 'expired'
    (the row is older than the retention, so an empty answer would prove nothing) or 'no run' (row is None)."""
    kind, query = next(iter(spec.items()))
    if kind in NOT_QUERIED:
        return kind
    if row is None:
        return "no run"
    before, start, held = moments(row)
    lookback = before - timedelta(minutes=9)
    if lookback < now - RETENTION:
        return "expired"
    if not found(kind, query, urls, start, held):
        return "missing"
    return "always" if found(kind, query, urls, lookback, before) else "found"


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("--runs", required=True)
    p.add_argument("--scenario")
    p.add_argument("--metrics", default="http://127.0.0.1:18428")
    p.add_argument("--logs", default="http://127.0.0.1:19428")
    a = p.parse_args(argv)
    urls = {"metrics": a.metrics, "logs": a.logs}
    now = datetime.now(timezone.utc)
    try:
        data = load_queries()
        if a.scenario:
            data = {a.scenario: data[a.scenario]}
        rows = newest_rows(Path(a.runs).read_text(encoding="utf-8").splitlines(), data)
        jobs = [(s, f, spec) for s, facts in sorted(data.items()) for f, spec in facts.items()]
        with ThreadPoolExecutor(4) as pool:
            results = list(pool.map(lambda j: check(j[2], rows.get(j[0]), urls, now), jobs))
    except (OSError, KeyError, ValueError, TypeError, AttributeError) as e:
        print(f"evidence.py: {type(e).__name__}: {e}", file=sys.stderr)
        return 2
    for (s, f, spec), result in zip(jobs, results, strict=True):
        note = f"  ({spec['gap']})" if result == "gap" else ""
        start = rows[s]["start"] if s in rows else "-"
        print(f"{result:8} {s}/{f}  [{start}]{note}")
    kinds = ("found", "gap", "advice", "missing", "always", "expired", "no run")
    print(", ".join(f"{results.count(k)} {k}" for k in kinds))
    if {"missing", "always"} & set(results):
        return 1
    return 2 if {"expired", "no run"} & set(results) else 0


if __name__ == "__main__":
    sys.exit(main())
