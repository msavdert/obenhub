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
    ("stopped status accepted again", 'STATUSES = ("ok", "err")', 'STATUSES = ("ok", "err", "stopped")'),
    (
        "attempt in flight at the fault ignored",
        "after = [a for a in seq if a[1] >= fault]",
        "after = [a for a in seq if a[0] >= fault]",
    ),
    ("errors longer than the gap agree", "agree = abs(gap - longest) <=", "agree = gap - longest <="),
    (
        "difference of exactly one interval disagrees",
        "agree = abs(gap - longest) <= interval + EPS",
        "agree = abs(gap - longest) < interval - EPS",
    ),
    (
        "tolerance a little too wide",
        "agree = abs(gap - longest) <= interval + EPS",
        "agree = abs(gap - longest) <= interval * 1.05",
    ),
    ("last ack before the fault dropped", "pts = [t for t in ack_t if t < fault][-1:] + ", "pts = "),
    ("every older ack in the gap", "if t < fault][-1:]", "if t < fault]"),
    ("silent writer accepted", "if end - last_end > MAX_SILENCE:", "if False:"),
    ("silence bound shorter than an attempt", "MAX_SILENCE = 15.0", "MAX_SILENCE = 5.0"),
    ("end of the log ignored", "horizon = max(end, last_end)", "horizon = last_end"),
    ("end before the last attempt taken as it is", "horizon = max(end, last_end)", "horizon = end"),
    ("normal spacing reported as an outage", "if gap is not None and gap <= interval + EPS:", "if False:"),
    ("outage without an error not closed", "if gap is not None and gap <= interval + EPS:", "if gap is not None:"),
    ("end not checked", "for v in (a.fault, a.end, a.interval)", "for v in (a.fault, a.interval)"),
    ("every failed attempt is its own episode", "if is_err and not prev_err:", "if is_err:"),
    ("methods always agree", "agree = abs(gap - longest) <= interval + EPS", "agree = True"),
    (
        "tolerance far too wide",
        "agree = abs(gap - longest) <= interval + EPS",
        "agree = abs(gap - longest) <= interval * 100",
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
        "elif not resumed or gap is None or longest is None:\n        agree = False",
        "elif not resumed or gap is None or longest is None:\n        agree = True",
    ),
    ("silence bound too long", "MAX_SILENCE = 15.0", "MAX_SILENCE = 16.0"),
    (
        "spacing taken from after the fault too",
        "pre = [t for t in ack_t if win_start <= t < fault]",
        "pre = [t for t in ack_t if win_start <= t]",
    ),
    ("committed ids not cut at 200", "committed_ids = hit[:200]", "committed_ids = hit"),
    ("end before start accepted", "if end < start:", "if False:"),
    (
        "methods compared with the first episode again",
        "agree = abs(gap - longest) <= interval + EPS",
        "agree = abs(gap - errors) <= interval + EPS",
    ),
    (
        "longest episode keeps the first one",
        "elif longest is None or nxt[0][1] - a[0] > longest:",
        "elif longest is None:",
    ),
    ("shortest episode taken", "nxt[0][1] - a[0] > longest:", "nxt[0][1] - a[0] < longest:"),
    ("episode closed at the start of its success", "longest = nxt[0][1] - a[0]", "longest = nxt[0][0] - a[0]"),
    (
        "episode closed by a success from before it",
        'nxt = [b for b in after[k + 1 :] if b[3] == "ok" and b[0] > a[0]]',
        'nxt = [b for b in after if b[3] == "ok"]',
    ),
    ("an episode that never closes counts as closed", "                open_episode = True", "                pass"),
    (
        "an open last episode does not stop writes_resumed",
        "resumed = bool(later_ok) and not open_episode",
        "resumed = bool(later_ok)",
    ),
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
