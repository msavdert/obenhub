#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""One-table summary of agent/eval/results.jsonl: runner x model x effort x arm, mean score, root-cause rate, mean cost,
mean wall time and n. A run is counted when it has a score, its fault was held and, for the event arm, the
event text did not leak the scenario (event_leak is not true) and it is not marked invalid. A row without `runner`
is a holmes-native run; a row without an effort sent none (shown as -, the API default). The others are left out and counted by reason in
the footer line. An execution in which a server did not restart is run again as a whole, so none of its rows is counted
(a runner that did run would otherwise count that scenario twice); its spend stays in the total. A null cost or wall time is left out of its mean. Rows of different rounds (`round`, "l2" when a
row has none) get a table each: a round is a set of runs under the same lab telemetry.

usage: summary.py [results.jsonl]   (default: results.jsonl next to this file)
"""

import json
import sys
from pathlib import Path


def mean(xs):
    xs = [x for x in xs if x is not None]
    return sum(xs) / len(xs) if xs else None


def fmt(x, digits):
    return "-" if x is None else f"{x:.{digits}f}"


# the skip reason (RESTART_SKIP in runlib.sh) after which matrix.sh runs the whole execution again
RESTART_SKIP = "the PostgreSQL MCP server did not restart"


def classify(row):
    """'counted' or the reason the row is left out: invalid, leak, judge_error, not_held."""
    if row.get("invalid") is not None:
        return "invalid"
    if row.get("arm") == "event" and row.get("event_leak") is True:
        return "leak"
    if row.get("judge_error") is not None or row.get("score") is None:
        return "judge_error" if row.get("skipped") is None else "not_held"
    if row.get("fault_held") is not True:
        return "not_held"
    return "counted"


def summarize(rows):
    """The report text: one table per round, in order of first appearance, with a heading when there are several."""
    rounds = {}
    for r in rows:
        rounds.setdefault(r.get("round", "l2"), []).append(r)
    if len(rounds) < 2:
        return summarize_round(rows)
    return "\n\n".join(f"round {name}\n\n{summarize_round(rs)}" for name, rs in rounds.items())


def cost_cell(rows):
    """The mean cost, with its own n when some of the runs were not charged (a subscription) and so have none."""
    costs = [r["cost_usd"] for r in rows if r.get("cost_usd") is not None]
    text = fmt(mean(costs), 4)
    return f"{text} (n={len(costs)})" if costs and len(costs) < len(rows) else text


def summarize_round(rows):
    """The table and footer of one round."""
    rerun = {r.get("execution") for r in rows if r.get("skipped") == RESTART_SKIP}
    kinds = ["rerun" if r.get("execution") in rerun else classify(r) for r in rows]
    counted = [r for r, k in zip(rows, kinds, strict=True) if k == "counted"]
    groups = {}
    for r in counted:
        key = (r.get("runner") or "holmes-native", r["model"].split("/")[-1], r.get("effort") or "-", r["arm"])
        groups.setdefault(key, []).append(r)
    header = ("runner", "model", "effort", "arm", "mean score", "root cause", "mean cost USD", "mean wall s", "n")
    table = [header]
    for (runner, model, effort, arm), rs in sorted(groups.items()):
        table.append(
            (
                runner,
                model,
                effort,
                arm,
                fmt(mean([r["score"] for r in rs]), 2),
                f"{sum(1 for r in rs if r.get('root_cause_correct'))}/{len(rs)}",
                cost_cell(rs),
                fmt(mean([r.get("wall_s") for r in rs]), 0),
                str(len(rs)),
            )
        )
    widths = [max(len(row[i]) for row in table) for i in range(len(header))]
    lines = []
    for n, row in enumerate(table):
        lines.append("| " + " | ".join(c.ljust(widths[i]) for i, c in enumerate(row)) + " |")
        if n == 0:
            lines.append("|" + "|".join("-" * (w + 2) for w in widths) + "|")
    spend = sum(r.get("cost_usd") or 0 for r in rows) + sum(r.get("judge_cost_usd") or 0 for r in rows)
    lines.append(
        f"\n{len(counted)} runs counted; left out: {kinds.count('leak')} for event leak, "
        f"{kinds.count('invalid')} invalid, {kinds.count('judge_error')} for judge error or no answer, {kinds.count('not_held')} for fault not held or skipped"
        f"{f', {n} of an execution that is run again' if (n := kinds.count('rerun')) else ''}; "
        f"model spend of all lines {spend:.2f} USD (agent runs and judge)."
    )
    return "\n".join(lines)


def main():
    path = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent / "results.jsonl"
    rows = [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]
    print(summarize(rows))


if __name__ == "__main__":
    main()
