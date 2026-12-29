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

        self.addCleanup(setattr, dt, "BOUND_OF", dt.BOUND_OF)
        dt.BOUND_OF = {}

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

    def test_warning_has_no_bound_and_two_tiers_have_one(self):
        self.assertEqual(self.run_with(record("Slow:x", 5000))[0], 0)
        self.assertEqual(self.run_with(record("Full:x", 5000))[0], 1)

    def test_the_newest_run_counts_whatever_the_order_in_the_file(self):
        self.assertEqual(self.run_with(record("Down:x", 100, minute=9), record("Down:x", 900, minute=1))[0], 0)
        self.assertEqual(self.run_with(record("Down:x", 900, minute=9), record("Down:x", 100, minute=1))[0], 1)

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
