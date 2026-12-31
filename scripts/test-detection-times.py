#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Test scripts/detection-times.py on fixture packs and records in a temporary directory. No docker, no network."""

import contextlib
import importlib.util
import io
import json
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
SPEC = importlib.util.spec_from_file_location("detection_times", HERE / "detection-times.py")
dt = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(dt)
# the table as the script has it: setUp empties it for the fixture labs
INJECT_END = frozenset(dt.FROM_INJECT_END)

TIERS = (("Down", "critical"), ("Slow", "warning"), ("Full", "warning"), ("Full", "critical"))
RULES = "groups:\n  - name: g\n    rules:\n" + "".join(
    f"      - alert: {name}\n        expr: x > 1\n        labels:\n          severity: {severity}\n"
    for name, severity in TIERS
)


def record(entry, seconds, minute=0, **changes):
    start = f"2026-01-01T00:{minute:02d}:00"
    seen = dt.parse_time(start + "Z") + dt.dt.timedelta(seconds=seconds)
    r = {
        "scenario": "stop",
        "inject": start + ".000Z",
        "inject_seconds": 200.0,
        "pass": True,
        "git_dirty": False,
        "detected_at": {entry: seen.strftime("%Y-%m-%dT%H:%M:%S.123456789Z")},
    }
    return {**r, **changes}


class DetectionTimes(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        for d in ("packs/p", "lab/a/results", "lab/a/scenarios"):
            (self.root / d).mkdir(parents=True)
        (self.root / "packs/p/rules.yml").write_text(RULES)
        (self.root / "lab/a/scenarios/suite.txt").write_text("stop\ncontrol\n")
        self.set_tables()
        for name, value in (("BOUND_OF", {}), ("NOT_FIRED", {}), ("RULE_CHANGED", {})):
            self.addCleanup(setattr, dt, name, getattr(dt, name))
            setattr(dt, name, value)
        # lab b: a record of each critical alert, so that the tests of lab a need not hold them
        (self.root / "lab/b/results").mkdir(parents=True)
        (self.root / "lab/b/scenarios").mkdir()
        (self.root / "lab/b/scenarios/suite.txt").write_text("stop\n")
        self.base = self.root / "lab/b/results/runs.jsonl"
        self.base.write_text("".join(json.dumps(record(f"{n}:zz", 1)) + "\n" for n in ("Down", "Full")))

    def set_tables(self, inject_end=(), free=(), victim_down=()):
        tables = {"FROM_INJECT_END": inject_end, "NO_BOUND": free, "FROM_VICTIM_DOWN": victim_down}
        for name, value in ((name, set(rows)) for name, rows in tables.items()):
            old = getattr(dt, name)
            self.addCleanup(setattr, dt, name, old)
            setattr(dt, name, value)

    def run_with(self, *records, args=("--check",)):
        path = self.root / "lab/a/results/runs.jsonl"
        path.write_text("".join(json.dumps(r) + "\n" for r in records))
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = dt.main([*args, "--root", str(self.root)])
        return code, out.getvalue() + err.getvalue()

    def test_critical_within_and_over_the_bound(self):
        self.assertEqual(self.run_with(record("Down:x", 299))[0], 0)
        self.assertEqual(self.run_with(record("Down:x", 300, detected_at={"Down:x": "2026-01-01T00:05:00Z"}))[0], 0)
        code, text = self.run_with(record("Down:x", 301))
        self.assertEqual(code, 1)
        self.assertIn("a stop: Down:x arrived 301 s after the fault, bound 300 s", text)

    def test_an_alert_with_a_bound_of_its_own(self):
        dt.BOUND_OF = {"Down": 120}
        self.assertEqual(self.run_with(record("Down:x", 119))[0], 0)
        code, text = self.run_with(record("Down:x", 121))
        self.assertEqual(code, 1)
        self.assertIn("Down:x arrived 121 s after the fault, bound 120 s", text)
        self.assertEqual(self.run_with(record("Full:x", 299))[0], 0)
        dt.BOUND_OF = {"Renamed": 120}
        code, text = self.run_with(record("Down:x", 121))
        self.assertEqual(code, 1)
        self.assertIn("Renamed: has a bound in detection-times.py, but no pack has the alert", text)

    def test_counted_from_the_stop_of_the_victim(self):
        self.set_tables(victim_down={("a", "stop", "Down:*")})
        extra = {
            "victim": "n1",
            "fault_start": "2026-01-01T00:00:30Z",
            "member_states": [
                {"seconds": 1.0, "members": "n1 Leader running, n10 Replica start failed"},
                {"seconds": 30.0, "members": "n1 Leader starting, n10 Replica streaming"},
                {"seconds": 40.0, "members": "n1 Replica streaming, n10 Replica streaming"},
                {"seconds": 270.0, "members": ""},
                {"seconds": 280.0, "members": "n1 Leader starting, n10 Replica streaming"},
                {"seconds": 400.0, "members": "n1 Replica start failed, n10 Leader running"},
            ],
        }
        self.assertEqual(self.run_with(record("Down:x", 599, extra=extra))[0], 0)
        code, text = self.run_with(record("Down:x", 601, extra=extra))
        self.assertEqual(code, 1)
        self.assertIn("arrived 301 s after the victim stopped", text)
        # an alert before any stop counts from the fault, never below zero
        self.assertIn(" 45 ", self.run_with(record("Down:x", 45, extra=extra), args=())[1])
        # no state in which the victim is down: the whole time counts
        extra["member_states"] = extra["member_states"][:1]
        self.assertEqual(self.run_with(record("Down:x", 301, extra=extra))[0], 1)
        # an outcome without the alert is not an error
        self.assertEqual(self.run_with(record("Slow:x", 1))[0], 0)

    def test_quorum_lost_counts_from_the_end_of_the_inject(self):
        # two etcd members are stopped one after the other: the cluster has its quorum until the second is down
        dt.BOUND_OF = {"Down": 120}
        self.set_tables(inject_end={row for row in INJECT_END if row[1] == "quorum-lost"})
        for lab in ("pgha", "stage3"):
            (self.root / "lab" / lab / "results").mkdir(parents=True)
            (self.root / "lab" / lab / "scenarios").mkdir()
            (self.root / "lab" / lab / "scenarios/suite.txt").write_text("quorum-lost\n")

        def arrived(seconds):
            for lab in ("pgha", "stage3"):
                r = record("Down:x", seconds, scenario="quorum-lost", inject_seconds=17.0)
                (self.root / "lab" / lab / "results/runs.jsonl").write_text(json.dumps(r) + "\n")
            return self.run_with()

        code, text = arrived(136)  # 119 s after the second member was stopped
        self.assertEqual(code, 0, text)
        code, text = arrived(138)
        self.assertEqual(code, 1)
        for lab in ("pgha", "stage3"):
            self.assertIn(f"{lab} quorum-lost: Down:x arrived 121 s after the fault, bound 120 s", text)

    def test_warning_has_no_bound_and_two_tiers_have_one(self):
        self.assertEqual(self.run_with(record("Slow:x", 5000))[0], 0)
        self.assertEqual(self.run_with(record("Full:x", 5000))[0], 1)

    def test_the_median_of_the_last_three_runs_whatever_the_order_in_the_file(self):
        def runs(*oldest_first):
            return [record("Down:x", s, minute=m) for m, s in reversed(list(enumerate(oldest_first)))]

        code, text = self.run_with(*runs(100, 100, 900))  # one slow run does not fail, but is printed
        self.assertEqual(code, 0)
        self.assertIn(
            "a stop: Down:x arrived 100 s after the fault, bound 300 s (median of 3 passing run(s), slowest 900 s)",
            text,
        )
        code, text = self.run_with(*runs(100, 400, 900))
        self.assertEqual(code, 1)
        self.assertIn("Down:x arrived 400 s after the fault", text)
        self.assertIn("(median of 3 passing run(s), slowest 900 s)", text)
        self.assertEqual(self.run_with(*runs(900, 900, 100, 100, 301))[0], 0)  # only the last three
        self.assertEqual(self.run_with(*runs(100, 100, 400, 400, 100))[0], 1)
        code, text = self.run_with(*runs(100, 900))  # two: the faster
        self.assertEqual(code, 0)
        self.assertIn("arrived 100 s after the fault, bound 300 s (median of 2 passing run(s), slowest 900 s)", text)
        self.assertEqual(self.run_with(*runs(301, 900))[0], 1)

    def test_an_alert_with_a_bound_of_its_own_prints_its_margin(self):
        dt.BOUND_OF = {"Down": 120}
        code, text = self.run_with(record("Down:x", 100))
        self.assertEqual(code, 0)
        self.assertIn("a stop: Down:x arrived 100 s after the fault, bound 120 s (median of 1", text)

    def test_runs_before_a_rule_change_are_left_out_of_the_median(self):
        dt.RULE_CHANGED = {"Down": "2026-01-01T00:05:00Z"}
        old = [record("Down:x", 900, minute=m) for m in (1, 2)]
        self.assertEqual(self.run_with(*old, record("Down:x", 100, minute=9))[0], 0)
        self.assertEqual(self.run_with(*old)[0], 1)  # no run since the change: the old ones are judged
        self.assertIn("arrived 900 s", self.run_with(*old, record("Down:x", 900, minute=9))[1])
        self.assertIn(" 3 ", self.run_with(*old, record("Down:x", 100, minute=9), args=())[1])  # the table keeps all
        new = [record("Down:x", 100, minute=m) for m in (7, 8, 9)]
        self.assertNotIn("not needed any more", self.run_with(*old, *new[:2])[1])
        code, text = self.run_with(*old, *new)
        self.assertEqual(code, 0)
        self.assertIn("Down: its row in RULE_CHANGED of detection-times.py is not needed any more", text)

    def test_a_critical_alert_without_a_record_needs_a_reason(self):
        self.base.write_text("")
        code, text = self.run_with(record("Full:x", 100))
        self.assertEqual(code, 1)
        self.assertIn("Down: critical, but no passing record has it", text)
        dt.NOT_FIRED = {"Down": "cannot be induced"}
        self.assertEqual(self.run_with(record("Full:x", 100))[0], 0)
        # a record that does not pass is no record; a passing one of an older run is
        dt.NOT_FIRED = {}
        self.assertEqual(self.run_with(record("Full:x", 100), record("Down:x", 100, **{"pass": False}))[0], 1)
        older = record("Down:x", 100, minute=1)
        self.assertEqual(self.run_with(record("Full:x", 100), older, record("Slow:x", 1, minute=9))[0], 0)

    def test_a_reason_that_is_not_needed_fails(self):
        for name in ("Down", "Slow", "Gone"):  # has a record, is not critical, is in no pack
            with self.subTest(name):
                dt.NOT_FIRED = {name: "x"}
                code, text = self.run_with(record("Down:x", 100))
                self.assertEqual(code, 1)
                self.assertIn(f"{name}: listed in NOT_FIRED", text)

    def test_records_that_do_not_count(self):
        good = record("Down:x", 100)
        for changes in (
            {"pass": False},
            {"git_dirty": True},
            {"scenario": "removed"},
            {"inject": None},
            {"detected_at": {"Down:x": None}},
        ):
            with self.subTest(changes):
                self.assertEqual(self.run_with(good, record("Down:x", 900, minute=9, **changes))[0], 0)

    def test_long_list_counts(self):
        (self.root / "lab/a/scenarios/long.txt").write_text("slow\n")
        self.assertEqual(self.run_with(record("Down:x", 900, scenario="slow"))[0], 1)

    def test_time_from_the_end_of_the_inject(self):
        late = record("Down:x", 450)
        self.assertEqual(self.run_with(late)[0], 1)
        self.set_tables(inject_end=[("a", "stop", "Down:x")])
        self.assertEqual(self.run_with(late)[0], 0)
        code, text = self.run_with(record("Down:x", 550))
        self.assertEqual(code, 1)
        self.assertIn("arrived 350 s", text)

    def test_no_bound(self):
        self.set_tables(free=[("a", "stop", "Down:*")])
        self.assertEqual(self.run_with(record("Down:x", 5000))[0], 0)
        self.set_tables(free=[("b", "stop", "Down:*"), ("a", "other", "Down:*")])
        self.assertIn("Down:x arrived 5000 s", self.run_with(record("Down:x", 5000))[1])

    def test_an_exception_without_a_record_fails(self):
        for table in ({"free": [("a", "stop", "Gone:*")]}, {"inject_end": [("a", "stop", "Gone:*")]}):
            with self.subTest(table):
                self.set_tables(**table)
                code, text = self.run_with(record("Down:x", 100))
                self.assertEqual(code, 1)
                self.assertIn("a stop Gone:*: listed", text)

    def test_entries_only_older_runs_have_do_not_count(self):
        now = record("Down:y", 100, minute=9)
        for old in ("Down:x", "Renamed:x"):  # the fault moved to another node; the alert was renamed
            with self.subTest(old):
                self.assertEqual(self.run_with(record(old, 900), now), (0, self.run_with(now)[1]))
        self.assertIn("Down:x", self.run_with(record("Down:x", 900), now, args=())[1])  # history stays in the table

    def test_log_rules_are_read(self):
        (self.root / "packs/p/log-rules.yml").write_text(RULES.replace("Down", "Logged"))
        self.assertIn("Logged:x arrived 301 s", self.run_with(record("Logged:x", 301))[1])

    def test_every_scenario_of_a_lab_is_checked(self):
        late = record("Down:x", 900, scenario="control")
        self.assertIn("a control: Down:x arrived 900 s", self.run_with(late, record("Down:x", 100, minute=9))[1])

    def test_an_exception_only_older_runs_need_fails(self):
        self.set_tables(free=[("a", "stop", "Slow:*")])
        code, text = self.run_with(record("Slow:x", 100), record("Down:x", 100, minute=9))
        self.assertEqual(code, 1)
        self.assertIn("a stop Slow:*: listed", text)

    def test_unknown_alert_fails(self):
        code, text = self.run_with(record("Renamed:x", 100))
        self.assertEqual(code, 1)
        self.assertIn("no pack has an alert Renamed", text)

    def test_no_record_at_all_fails(self):
        self.base.unlink()
        with self.assertRaises(SystemExit) as caught:
            self.run_with()
        self.assertIn("no passing record", str(caught.exception))

    def test_table(self):
        runs = [record("Down:x", s, minute=m) for m, s in enumerate((100, 110, 400, 300))]
        code, text = self.run_with(*runs, args=())
        self.assertEqual(code, 0)
        self.assertEqual(text.splitlines()[1].split(), ["Down:x", "critical", "a", "stop", "4", "205", "400", "300"])


if __name__ == "__main__":
    unittest.main()
