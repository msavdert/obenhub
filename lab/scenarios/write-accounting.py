#!/usr/bin/env python3
"""Client-side write accounting of the failover scenarios (roadmap F9).

Pure analysis shared by lab/pgha and lab/k8s: files in, JSON out, no cluster
access. Usage:

    python3 -I write-accounting.py --attempts FILE --acked FILE --fault EPOCH \
        --interval SECONDS [--table-ids FILE] [--window SECONDS]

ATTEMPTS has one line per attempt of the load client:
    START_EPOCH END_EPOCH ID STATUS
STATUS is ok (the commit returned), err (the client saw an error or a
timeout) or stopped (our own stop of the writer interrupted the attempt; it is
in neither count). ACKED is the acknowledged log the scenarios already read:
"EPOCH ID" per acknowledged write. TABLE-IDS (optional) lists the ids present
in the table on the new primary, one per line, read after the cluster is
healthy again.

Fail closed: an empty or malformed log, an acknowledged attempt that is not in
the acknowledged log, a duplicate id, or no attempt after the fault exits with
status 2 and a message on stderr and prints no JSON, so a broken log is never
reported as "zero failures".

Method (named, nothing copied): the outage is measured two ways, the longest
gap between acknowledged writes and the time from the first failed attempt to
the first later success; the two must agree within one sampling interval.
Source of the idea: github.com/Sajish85/client-observed-write-unavailability
(MIT, paper and CSVs only, read 2026-12-10).
"""

import argparse
import datetime
import json
import math
import sys


class BadLog(Exception):
    """The input cannot be trusted; the caller must fail the run."""


STATUSES = ("ok", "err", "stopped")
# the gap method looks from this long before the fault (the scenarios' existing
# convention: the last write before the fault belongs to the gap)
GAP_LOOKBACK = 5.0
# floating-point slack when comparing the two methods to the interval
EPS = 1e-9


def _num(text, what):
    try:
        v = float(text)
    except ValueError:
        raise BadLog(f"{what}: not a number: {text!r}") from None
    if not math.isfinite(v):
        raise BadLog(f"{what}: not finite: {text!r}")
    return v


def _id(text, what):
    if not text.isdigit():
        raise BadLog(f"{what}: not an id: {text!r}")
    return int(text)


def parse_attempts(text):
    rows = []
    lines = text.splitlines()
    if not lines:
        raise BadLog("attempt log is empty")
    seen = set()
    for n, line in enumerate(lines, 1):
        f = line.split(" ")
        if len(f) != 4:
            raise BadLog(f"attempt log line {n}: want 4 fields: {line!r}")
        start = _num(f[0], f"attempt log line {n} start")
        end = _num(f[1], f"attempt log line {n} end")
        ident = _id(f[2], f"attempt log line {n} id")
        status = f[3]
        if status not in STATUSES:
            raise BadLog(f"attempt log line {n}: unknown status {status!r}")
        if end < start:
            raise BadLog(f"attempt log line {n}: end before start")
        if ident in seen:
            raise BadLog(f"attempt log line {n}: duplicate id {ident}")
        seen.add(ident)
        rows.append((start, end, ident, status))
    return rows


def parse_acked(text):
    rows = []
    for n, line in enumerate(text.splitlines(), 1):
        f = line.split(" ")
        if len(f) != 2:
            raise BadLog(f"acknowledged log line {n}: want 2 fields: {line!r}")
        rows.append((_num(f[0], f"acknowledged log line {n} epoch"), _id(f[1], f"acknowledged log line {n} id")))
    return rows


def parse_ids(text):
    ids = set()
    for n, line in enumerate(text.splitlines(), 1):
        if line.strip() == "":
            continue
        ids.add(_id(line.strip(), f"table id line {n}"))
    return ids


def iso(epoch):
    return datetime.datetime.fromtimestamp(epoch, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def _round(v):
    return None if v is None else round(v, 3)


def _percentile(sorted_vals, q):
    # nearest rank
    k = max(0, math.ceil(q * len(sorted_vals)) - 1)
    return sorted_vals[k]


def analyse(attempts, acked, fault, interval, table_ids=None, window=60.0):
    """attempts, acked: parsed rows; fault: epoch of the fault; interval: the
    writer's sampling interval in seconds; table_ids: set of ids on the new
    primary or None when not read. Returns the client_writes dict."""
    if not (interval > 0):
        raise BadLog("sampling interval must be positive")
    ack_ids = {i for _, i in acked}
    for _, _, ident, status in attempts:
        if status == "ok" and ident not in ack_ids:
            raise BadLog(f"attempt {ident} is ok but not in the acknowledged log")
    horizon = max(a[1] for a in attempts)
    seq = sorted((a for a in attempts if a[3] != "stopped"), key=lambda a: a[0])
    after = [a for a in seq if a[1] >= fault]
    if not after:
        raise BadLog("no attempt ends after the fault")

    win_start = fault - window
    in_win = [a for a in seq if a[1] >= win_start]
    n_ok = sum(1 for a in in_win if a[3] == "ok")
    n_err = sum(1 for a in in_win if a[3] == "err")
    n_stopped = sum(1 for a in attempts if a[3] == "stopped" and a[1] >= win_start)

    failed_after = [a for a in after if a[3] == "err"]
    committed = None
    committed_ids = []
    if table_ids is not None:
        hit = sorted(a[2] for a in failed_after if a[2] in table_ids)
        committed = len(hit)
        committed_ids = hit[:200]

    # method 1: longest gap between acknowledged writes, from fault - 5 s; the
    # last attempt's end closes the final interval, so writes that never resume
    # show as a gap
    ack_t = sorted(t for t, _ in acked)
    pts = [t for t in ack_t if t >= fault - GAP_LOOKBACK]
    if not pts and ack_t:
        pts = [ack_t[-1]]
    gap = None
    closing = None
    for p, q in zip(pts, pts[1:], strict=False):
        if gap is None or q - p > gap:
            gap, closing = q - p, q
    if pts and horizon > pts[-1] and (gap is None or horizon - pts[-1] > gap):
        gap, closing = horizon - pts[-1], None

    # method 2: first failed attempt after the fault to the end of the first
    # later success; episodes are the runs of consecutive failed attempts
    episodes = 0
    prev_err = False
    for a in after:
        is_err = a[3] == "err"
        if is_err and not prev_err:
            episodes += 1
        prev_err = is_err
    errors = None
    resumed = None
    first_err_start = None
    if failed_after:
        first = failed_after[0]
        first_err_start = first[0]
        later_ok = [a for a in after if a[3] == "ok" and a[0] > first[0]]
        resumed = bool(later_ok)
        if later_ok:
            errors = later_ok[0][1] - first[0]

    if not failed_after:
        agree = None
    elif not resumed or gap is None or errors is None:
        agree = False
    else:
        agree = abs(gap - errors) <= interval + EPS

    # the constant must be backed by what the writer does before the fault
    pre = [t for t in ack_t if win_start <= t < fault]
    spacing = [b - a for a, b in zip(pre, pre[1:], strict=False)]
    sp_median = sp_p95 = sp_max = None
    backed = None
    if spacing:
        s = sorted(spacing)
        sp_median = s[(len(s) - 1) // 2]
        sp_p95 = _percentile(s, 0.95)
        sp_max = s[-1]
        backed = sp_p95 <= interval + EPS

    return {
        "attempts": n_ok + n_err,
        "acknowledged": n_ok,
        "failed": n_err,
        "stopped_by_us": n_stopped,
        "failed_after_fault": len(failed_after),
        "committed_unacknowledged": committed,
        "committed_unacknowledged_ids_first_200": committed_ids,
        "outage_seconds_gap": _round(gap),
        "outage_seconds_errors": _round(errors),
        "outage_episodes": episodes,
        "writes_resumed": resumed,
        "sampling_interval_seconds": interval,
        "ack_spacing_before_fault_median_seconds": _round(sp_median),
        "ack_spacing_before_fault_p95_seconds": _round(sp_p95),
        "ack_spacing_before_fault_max_seconds": _round(sp_max),
        "sampling_interval_backed": backed,
        "methods_agree": agree,
        "fault_epoch": fault,
        "window_start_epoch": win_start,
        "first_client_error_epoch": first_err_start,
        "first_client_commit_epoch": closing,
        "first_client_commit_time": None if closing is None else iso(closing),
    }


def _read(path):
    try:
        with open(path, encoding="ascii") as fh:
            return fh.read()
    except (OSError, UnicodeDecodeError) as e:
        raise BadLog(f"cannot read {path}: {e}") from None


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    ap.add_argument("--attempts", required=True)
    ap.add_argument("--acked", required=True)
    ap.add_argument("--fault", required=True, type=float)
    ap.add_argument("--interval", required=True, type=float)
    ap.add_argument("--table-ids")
    ap.add_argument("--window", type=float, default=60.0)
    a = ap.parse_args(argv)
    try:
        if not math.isfinite(a.fault) or not math.isfinite(a.interval):
            raise BadLog("fault and interval must be finite")
        out = analyse(
            parse_attempts(_read(a.attempts)),
            parse_acked(_read(a.acked)),
            a.fault,
            a.interval,
            None if a.table_ids is None else parse_ids(_read(a.table_ids)),
            a.window,
        )
    except BadLog as e:
        print(f"write-accounting: {e}", file=sys.stderr)
        return 2
    print(json.dumps(out, separators=(",", ":")))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
