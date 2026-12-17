#!/usr/bin/env python3
"""Mutation test of lab/scenarios/write-accounting.py (roadmap F9).

Each mutation replaces one exact snippet of the analysis in a temporary copy;
test-write-accounting.py must then fail. A snippet that is not found exactly
once is an error (a vacuous mutation proves nothing), and so is a mutant the
unit tests do not catch. Run with `mise run lab:write-accounting-test`.
"""

import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, "write-accounting.py")
TESTS = os.path.join(HERE, "test-write-accounting.py")

# (name, snippet, replacement)
MUTATIONS = [
    (
        "stopped attempts counted",
        'seq = sorted((a for a in attempts if a[3] != "stopped")',
        "seq = sorted((a for a in attempts if True)",
    ),
    ("every failed attempt is its own episode", "if is_err and not prev_err:", "if is_err:"),
    ("methods always agree", "agree = abs(gap - errors) <= interval + EPS", "agree = True"),
    (
        "tolerance far too wide",
        "agree = abs(gap - errors) <= interval + EPS",
        "agree = abs(gap - errors) <= interval * 100",
    ),
    ("first success taken from before the first error", 'if a[3] == "ok" and a[0] > first[0]]', 'if a[3] == "ok"]'),
    ("failed attempts from before the fault counted", "after = [a for a in seq if a[1] >= fault]", "after = list(seq)"),
    ("committed test inverted", "if a[2] in table_ids)", "if a[2] not in table_ids)"),
    ("final interval not closed by the log's end", "if pts and horizon > pts[-1] and", "if False and"),
    ("empty attempt log accepted", "if not lines:", "if False:"),
    ("unknown status accepted", "if status not in STATUSES:", "if False:"),
    (
        "ok attempt missing from the acknowledged log accepted",
        'if status == "ok" and ident not in ack_ids:',
        "if False:",
    ),
    (
        "no error reported as methods_agree false",
        "if not failed_after:\n        agree = None",
        "if not failed_after:\n        agree = False",
    ),
    ("duplicate ids accepted", "if ident in seen:", "if False:"),
    ("no attempt after the fault accepted", "    if not after:\n", "    if False:\n"),
    (
        "never-resumed writes agree",
        "elif not resumed or gap is None or errors is None:\n        agree = False",
        "elif not resumed or gap is None or errors is None:\n        agree = True",
    ),
    ("gap lookback removed", "GAP_LOOKBACK = 5.0", "GAP_LOOKBACK = 0.0"),
    (
        "spacing taken from after the fault too",
        "pre = [t for t in ack_t if win_start <= t < fault]",
        "pre = [t for t in ack_t if win_start <= t]",
    ),
    ("committed ids not cut at 200", "committed_ids = hit[:200]", "committed_ids = hit"),
    ("end before start accepted", "if end < start:", "if False:"),
]


def main():
    with open(SRC, encoding="utf-8") as fh:
        text = fh.read()
    base = subprocess.run([sys.executable, "-I", TESTS], capture_output=True, text=True, check=False)
    if base.returncode != 0:
        print("the unmutated analysis fails its tests:\n" + base.stderr[-2000:])
        return 1
    bad = 0
    with tempfile.TemporaryDirectory() as d:
        for name, old, new in MUTATIONS:
            if text.count(old) != 1:
                print(f"ERROR {name}: snippet found {text.count(old)} times, want 1")
                bad += 1
                continue
            path = os.path.join(d, "mutant.py")
            with open(path, "w", encoding="utf-8") as fh:
                fh.write(text.replace(old, new))
            env = dict(os.environ, WA_MODULE=path)
            p = subprocess.run([sys.executable, "-I", TESTS], capture_output=True, text=True, check=False, env=env)
            if p.returncode == 0:
                print(f"SURVIVED {name}")
                bad += 1
            else:
                print(f"killed   {name}")
    print(f"{len(MUTATIONS) - bad} of {len(MUTATIONS)} mutations caught")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
