#!/usr/bin/env python3
"""lab/adb/otelcol/queries.yaml copies two queries of packs/oracledb-dg/queries.yaml (heartbeat and
primary/open, from V$DATABASE); fail when a copy differs from the pack's entry. Needs yq."""

import json
import subprocess
import sys

NAMES = ("oracledb.collection.heartbeat", "oracledb.database.primary")


def load(path):
    out = subprocess.run(["yq", "-o=json", ".", path], check=True, capture_output=True, text=True).stdout
    return {m["metric_name"]: q for q in json.loads(out) for m in q["metrics"]}


pack, lab = load("packs/oracledb-dg/queries.yaml"), load("lab/adb/otelcol/queries.yaml")
bad = [n for n in NAMES if n not in pack or lab.get(n) != pack[n]]
for n in bad:
    print(f"drift: {n} in lab/adb/otelcol/queries.yaml differs from packs/oracledb-dg/queries.yaml", file=sys.stderr)
sys.exit(1 if bad else 0)
