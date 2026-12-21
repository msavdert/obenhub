#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Unit tests of the L2 evaluation helpers: judge.parse_verdict and summary.summarize. Standard library only,
no network, no lab, no API call. Run: python3 -I agent/eval/test_eval.py"""

import importlib.util
import io
import json
import unittest
from contextlib import redirect_stderr
from pathlib import Path

HERE = Path(__file__).resolve().parent


def load(name):
    spec = importlib.util.spec_from_file_location(name, HERE / f"{name}.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


judge = load("judge")
summary = load("summary")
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


if __name__ == "__main__":
    unittest.main()
