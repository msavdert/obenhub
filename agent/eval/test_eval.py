#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Unit tests of the L2 evaluation helpers: judge.parse_verdict, summary.summarize and the verdicts of evidence.py.
Standard library only, no network, no lab, no API call. Run: python3 -I agent/eval/test_eval.py"""

import importlib.util
import io
import json
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent


def load(name):
    spec = importlib.util.spec_from_file_location(name, HERE / f"{name}.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


judge = load("judge")
summary = load("summary")
evidence = load("evidence")
KEY = {"facts": [{"id": "a", "text": "A"}, {"id": "b", "text": "B"}]}


def fails(text):
    with redirect_stderr(io.StringIO()):
        try:
            judge.parse_verdict(text, KEY)
        except SystemExit as e:
            return e.code
    return None


def reply(facts, rcc="true"):
    return '{"facts": %s, "root_cause_correct": %s}' % (json.dumps(facts), rcc)


GOOD = [{"id": "a", "met": True, "quote": "x"}, {"id": "b", "met": False, "quote": ""}]


class ParseVerdict(unittest.TestCase):
    def test_clean_json(self):
        facts, rcc = judge.parse_verdict(reply(GOOD), KEY)
        self.assertEqual([(f["id"], f["met"]) for f in facts], [("a", True), ("b", False)])
        self.assertIs(rcc, True)

    def test_prose_with_braces_around(self):
        text = "Here {is} my verdict: " + reply(GOOD, "false") + " and {more} text"
        facts, rcc = judge.parse_verdict(text, KEY)
        self.assertEqual(len(facts), 2)
        self.assertIs(rcc, False)

    def test_string_boolean(self):
        self.assertEqual(fails(reply([{"id": "a", "met": "false"}, GOOD[1]])), 2)
        self.assertEqual(fails(reply(GOOD, '"true"')), 2)

    def test_missing_root_cause_correct(self):
        self.assertEqual(fails('{"facts": %s}' % json.dumps(GOOD)), 2)

    def test_facts_null_or_not_list(self):
        self.assertEqual(fails('{"facts": null, "root_cause_correct": true}'), 2)
        self.assertEqual(fails('{"facts": ["a"], "root_cause_correct": true}'), 2)

    def test_duplicate_id(self):
        self.assertEqual(fails(reply(GOOD + [GOOD[0]])), 2)

    def test_unknown_id(self):
        self.assertEqual(fails(reply(GOOD + [{"id": "zz", "met": True}])), 2)

    def test_unhashable_id(self):
        self.assertEqual(fails(reply([{"id": ["a"], "met": True}, GOOD[1]])), 2)

    def test_missing_key_fact(self):
        self.assertEqual(fails(reply(GOOD[:1])), 2)

    def test_no_json(self):
        self.assertEqual(fails("no verdict here {not json}"), 2)


def row(**kw):
    base = {
        "model": "anthropic/m1",
        "arm": "tools",
        "score": 1.0,
        "root_cause_correct": True,
        "cost_usd": 0.1,
        "wall_s": 10,
        "fault_held": True,
    }
    base.update(kw)
    return base


class Summary(unittest.TestCase):
    def test_exclusions_and_nulls(self):
        rows = [
            row(),
            row(cost_usd=None, wall_s=None, score=0.5, root_cause_correct=False),
            row(arm="event", event_leak=True),
            row(arm="event", event_leak=False, score=0.0, root_cause_correct=False),
            row(arm="tools", event_leak=True),
            row(score=None, judge_error="no verdict"),
            row(fault_held=False),
            row(skipped="hold over", score=None, fault_held=False),
        ]
        out = summary.summarize(rows)
        self.assertIn(
            "4 runs counted; left out: 1 for event leak, 1 for judge error or no answer, 2 for fault not held", out
        )
        lines = out.splitlines()
        tools = next(x for x in lines if "| tools" in x)
        self.assertIn("0.83", tools)  # mean of 1.0, 0.5, 1.0 (the tools row with a stray event_leak flag still counts)
        self.assertIn("0.1000", tools)  # the null cost is left out of the mean
        self.assertIn("| 3 |", tools)
        event = next(x for x in lines if "| event" in x)
        self.assertIn("| 1 |", event)

    def test_all_null_cost(self):
        out = summary.summarize([row(cost_usd=None, wall_s=None)])
        self.assertIn("| -", out)

    def test_rounds_are_not_mixed(self):
        out = summary.summarize([row(), row(round="l2", score=0.5), row(round="p0", score=0.0)])
        l2, p0 = out.split("round p0")
        self.assertTrue(l2.startswith("round l2"))
        self.assertIn("2 runs counted", l2)
        self.assertIn("0.75", l2)
        self.assertIn("1 runs counted", p0)
        self.assertIn("0.00", p0)


class Evidence(unittest.TestCase):
    ROW = {
        "scenario": "s",
        "start": "2026-01-01T00:10:00.5Z",
        "detected": "2026-01-01T00:12:00.123456789Z",
        "hold_seconds": 300,
    }

    NOW = evidence.parse_time("2026-01-02T00:00:00Z")

    def result(self, spec, answers, now=None):
        """check() with a backend that answers `answers` in order: the held query first, then the one before the fault."""
        calls = []

        def fake(kind, query, urls, begin, end):
            calls.append((begin, end))
            return answers[len(calls) - 1]

        with mock.patch.object(evidence, "found", fake):
            return evidence.check(spec, self.ROW, {}, now or self.NOW), calls

    def test_verdicts(self):
        spec = {"metrics": "q"}
        self.assertEqual(self.result(spec, [True, False])[0], "found")
        self.assertEqual(self.result(spec, [True, True])[0], "always")
        self.assertEqual(self.result(spec, [False])[0], "missing")
        self.assertEqual(self.result(spec, [], evidence.parse_time("2026-01-08T00:05:00Z")), ("expired", []))
        self.assertEqual(self.result({"gap": "why"}, []), ("gap", []))

    def test_before_ends_before_the_start(self):
        (_, held), (lookback, before) = self.result({"logs": "q"}, [True, False])[1]
        self.assertLess(before, evidence.parse_time(self.ROW["start"]))
        self.assertEqual((before - lookback).total_seconds(), 540)
        self.assertEqual((held - evidence.parse_time(self.ROW["detected"])).total_seconds(), 60)

    def test_no_hold_reads_at_detection(self):
        row = dict(self.ROW, hold_seconds=0)
        self.assertEqual(evidence.moments(row)[2], evidence.parse_time(row["detected"]))

    def test_newest_detected_row(self):
        new = dict(self.ROW, start="2026-01-02T00:00:00Z")
        undetected = dict(self.ROW, start="2026-01-03T00:00:00Z", detected=None)
        lines = [json.dumps(r) for r in (new, self.ROW, undetected)]
        self.assertEqual(evidence.newest_rows(lines, {"s"})["s"], new)

    def test_empty_results_are_not_found(self):
        t = evidence.parse_time(self.ROW["start"])
        urls = {"metrics": "m", "logs": "l"}
        for kind, body, want in (
            ("metrics", '{"data":{"result":[]}}', False),
            ("metrics", '{"data":{"result":[{"value":[0,"0"]}]}}', True),
            ("logs", "\n", False),
            ("logs", '{"_msg":"x"}\n', True),
        ):
            with mock.patch.object(evidence, "get", lambda url, params, body=body: body):
                self.assertIs(evidence.found(kind, "q", urls, t, t), want)

    def test_exit_codes(self):
        row = dict(self.ROW, scenario="archiver-failing")
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl") as f:
            for verdicts, want in (
                (["found", "found", "found"], 0),
                (["found", "missing", "expired"], 1),
                (["found", "always", "found"], 1),
                (["found", "expired", "found"], 2),
                ([OSError("down")], 2),
            ):
                f.seek(0)
                f.write(json.dumps(row) + "\n")
                f.flush()
                with (
                    mock.patch.object(evidence, "check", side_effect=verdicts * 3),
                    redirect_stdout(io.StringIO()),
                    redirect_stderr(io.StringIO()),
                ):
                    self.assertEqual(evidence.main(["--runs", f.name, "--scenario", "archiver-failing"]), want)

    def test_queries_cover_the_answer_keys(self):
        self.assertTrue(evidence.load_queries())


if __name__ == "__main__":
    unittest.main()
