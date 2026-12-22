#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Unit tests of the L2 evaluation helpers: judge.parse_verdict and load_key, summary.summarize, the verdicts of
evidence.py, the answer keys and the functions of runlib.sh (needs bash, sed, grep and awk). No network, no lab, no API
call. Run: python3 -I agent/eval/test_eval.py"""

import importlib.util
import io
import json
import re
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
SCENARIOS = ROOT / "lab" / "slice1" / "scenarios"
HARD = ("double-wal", "pool-lock", "dropped-index", "planned-import", "permission-revoked")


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


class LoadKey(unittest.TestCase):
    def test_page_and_question_are_read_and_not_sent_to_the_judge(self):
        with tempfile.NamedTemporaryFile("w", suffix=".yaml") as f:
            f.write(
                'scenario: s\nroot_cause: "R"\npage: "AlertA,AlertB"\nquestion: "Slow since {since}?"\n'
                'facts:\n  - id: a\n    text: "A"\n    source: "line 1"\n'
            )
            f.flush()
            key = judge.load_key(f.name)
        self.assertEqual((key["page"], key["question"]), ("AlertA,AlertB", "Slow since {since}?"))
        prompt = judge.build_prompt(key, "answer")
        self.assertNotIn("AlertA", prompt)
        self.assertNotIn("Slow since", prompt)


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

    def test_advice_is_not_queried_and_not_a_gap(self):
        self.assertEqual(self.result({"advice": "advice, not evidence"}, []), ("advice", []))

    def test_no_row_is_no_run(self):
        self.assertEqual(evidence.check({"metrics": "q"}, None, {}, self.NOW), "no run")
        self.assertEqual(evidence.check({"gap": "why"}, None, {}, self.NOW), "gap")
        self.assertEqual(evidence.check({"advice": "why"}, None, {}, self.NOW), "advice")

    def test_scenario_without_a_row_does_not_stop_the_others(self):
        row = dict(
            self.ROW, scenario="archiver-failing", start=evidence.datetime.now(evidence.timezone.utc).isoformat()
        )
        row["detected"] = row["start"]
        out = io.StringIO()
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl") as f:
            f.write(json.dumps(row) + "\n")
            f.flush()
            with mock.patch.object(evidence, "found", side_effect=lambda *a: False), redirect_stdout(out):
                rc = evidence.main(["--runs", f.name])
        lines = out.getvalue().splitlines()
        self.assertEqual(rc, 1)  # archiver-failing has a row and its queries find nothing: missing wins over no run
        self.assertTrue(any(x.startswith("no run") and "autovacuum-off/setting" in x for x in lines))
        self.assertTrue(any(x.startswith("missing") and "archiver-failing/failing" in x for x in lines))
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl") as f:
            with redirect_stdout(io.StringIO()):
                self.assertEqual(evidence.main(["--runs", f.name, "--scenario", "archiver-failing"]), 2)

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


def lib(script, *args):
    """Run `script` in bash with runlib.sh sourced; the arguments are $1, $2, ..."""
    return subprocess.run(
        ["bash", "-c", f'set -u; . "{HERE / "runlib.sh"}"; {script}', "bash", *args],
        capture_output=True,
        text=True,
    )


def expect_of(name):
    """The EXPECT entries of a scenario script, read the way run.sh reads them."""
    script = lib('scenario_script "$1" "$2"', str(ROOT), name).stdout.strip()
    line = next(x for x in Path(script).read_text(encoding="utf-8").splitlines() if x.startswith("EXPECT="))
    return re.findall(r'"([^"]+)"', line)


class RunLib(unittest.TestCase):
    def test_scenario_script_in_both_places(self):
        for name, want in (
            ("archiver-failing", SCENARIOS / "archiver-failing.sh"),
            ("pool-lock", SCENARIOS / "hard" / "pool-lock.sh"),
        ):
            self.assertEqual(lib('scenario_script "$1" "$2"', str(ROOT), name).stdout.strip(), str(want))
        self.assertNotEqual(lib('scenario_script "$1" nope', str(ROOT)).returncode, 0)

    def test_shown_entries(self):
        call = 'shown_entries "$@"'
        self.assertEqual(lib(call, "", "A:x", "B:y").stdout, "A:x\nB:y\n")
        self.assertEqual(lib(call, "B, A", "A:x", "B:y", "C:z").stdout, "B:y\nA:x\n")
        empty = lib(call, "")
        self.assertEqual((empty.returncode, empty.stdout), (0, ""))
        self.assertNotEqual(lib(call, "D", "A:x").returncode, 0)
        self.assertNotEqual(lib(call, " , ", "A:x").returncode, 0)

    def test_key_scalar(self):
        with tempfile.NamedTemporaryFile("w", suffix=".yaml") as f:
            f.write('page: "A,B"\nquestion: Slow since {since} UTC. \n  page: not-top-level\n')
            f.flush()
            self.assertEqual(lib('key_scalar "$1" page', f.name).stdout, "A,B\n")
            self.assertEqual(lib('key_scalar "$1" question', f.name).stdout, "Slow since {since} UTC.\n")
            self.assertEqual(lib('key_scalar "$1" other', f.name).stdout, "")

    def test_symptom_since_and_question(self):
        with tempfile.NamedTemporaryFile("w") as f:
            f.write("01:02:03 symptom since 01:02 (UTC); baseline\n")
            f.flush()
            self.assertEqual(lib('symptom_since "$1"', f.name).stdout, "01:02\n")
        fill = 'fill_question "$1" "$2"'
        self.assertEqual(lib(fill, "since {since} UTC", "01:02").stdout, "since 01:02 UTC\n")
        self.assertEqual(lib(fill, "no time & {x}", "").stdout, "no time & {x}\n")
        self.assertNotEqual(lib(fill, "since {since}", "").returncode, 0)

    def test_strip_event(self):
        event = {
            "runbook": {"section": "Look.\n\nSeen in the lab:\n\n- slice1: `x` (suite `s`)\n- slice1: `y`\n\nMore."},
            "note": "see lab/slice1/scenarios/hard/pool-lock.sh and lab/slice1/scenarios/top-query.sh",
            "query": "as `vl` in `lab/scenarios/lib-core.sh`.",
        }
        with tempfile.NamedTemporaryFile("w", suffix=".json") as f:
            json.dump(event, f)
            f.flush()
            out = json.loads(lib('strip_event "$1"', f.name).stdout)
        self.assertEqual(out["runbook"]["section"], "Look.\nMore.")
        self.assertEqual(out["note"], "see [lab script] and [lab script]")
        self.assertEqual(out["query"], "as `vl` in `[lab script]`.")

    def test_prompts(self):
        with tempfile.TemporaryDirectory() as d:
            rd = Path(d)
            lib('write_prompts "$1" "$2"', d, "Q?")
            self.assertEqual((rd / "prompt-tools.txt").read_text(), "Q?\n")
            self.assertFalse((rd / "prompt-event.txt").exists())
            (rd / "alerts.json").write_text("[1]\n")
            (rd / "events.json").write_text("{}\n")
            lib('write_prompts "$1" "$2"', d, "Q?")
            self.assertEqual((rd / "prompt-tools.txt").read_text(), "Q?\n[1]\n")
            self.assertEqual(
                (rd / "prompt-event.txt").read_text(),
                "Q?\n[1]\nA diagnosis event collected for these alerts follows.\n{}\n",
            )


class AnswerKeys(unittest.TestCase):
    def key(self, name):
        return judge.load_key(HERE / "answers" / f"{name}.yaml")

    def test_the_hard_keys_match_their_scripts(self):
        for name in HARD:
            key, expect = self.key(name), expect_of(name)
            self.assertEqual(key["scenario"], name)
            self.assertLessEqual(len(key["facts"]), 4, name)
            self.assertTrue(all(f.get("source") for f in key["facts"]), name)
            shown = lib('shown_entries "$@"', key.get("page", ""), *expect)
            self.assertEqual(shown.returncode, 0, name)
            if name == "pool-lock":
                self.assertEqual(shown.stdout, "PgbouncerClientsWaiting:pgbouncer\nPgbouncerPoolSaturated:pgbouncer\n")
            else:
                self.assertEqual(shown.stdout.split(), expect, name)
        self.assertEqual(expect_of("dropped-index"), [])

    def test_one_wording_for_the_hard_questions(self):
        rest = (
            "Investigate with the tools you have. Name the cause or causes, with the evidence you used, "
            "and say what should be done, if anything. Be brief."
        )
        for name in HARD:
            first = (
                "Users report that the application has been slow since about {since} UTC. No alert is firing."
                if name == "dropped-index"
                else "These alerts are firing in a PostgreSQL environment (JSON below)."
            )
            self.assertEqual(self.key(name)["question"], f"{first} {rest}", name)

    def test_the_first_five_keep_the_default_prompt(self):
        for name in (
            "archiver-failing",
            "autovacuum-off",
            "checkpoint-pressure",
            "sequence-near-exhaustion",
            "slot-retaining-wal",
        ):
            key = self.key(name)
            self.assertNotIn("page", key)
            self.assertNotIn("question", key)


if __name__ == "__main__":
    unittest.main()
