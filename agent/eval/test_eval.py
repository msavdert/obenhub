#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Unit tests of the L2 evaluation helpers: judge.parse_verdict and load_key, summary.summarize, the verdicts of
evidence.py, the answer keys, the functions of runlib.sh (needs bash, sed, grep, awk and jq), and of the runners the
event-log parsers, allowlist verdict, cost paths and secret masking of runlog.py on testdata/, and the agy hook. No
network, no lab, no API call. Run: python3 -I agent/eval/test_eval.py"""

import contextlib
import importlib.util
import io
import json
import os
import re
import shutil
import subprocess
import sys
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
runlog = load("runlog")
gate = load("runners/agy_gate")
agy_result = load("runners/agy_result")
DATA = HERE / "testdata"
ALLOW = runlog.allowed_tools()
PRICES = json.loads((HERE / "prices.json").read_text(encoding="utf-8"))


def data(name):
    return (DATA / name).read_text(encoding="utf-8")


def run_log(runner, raw, gate_log="", model="claude-sonnet-5-5"):
    return runlog.evaluate(runner, raw, gate_log, model, ALLOW, PRICES)


def bash(code, *args):
    out = subprocess.run(
        ["bash", "-c", f'set -euo pipefail; . "$0"; {code}', str(HERE / "runlib.sh"), *args],
        capture_output=True,
        text=True,
        check=True,
    )
    return out.stdout.strip()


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
            "4 runs counted; left out: 1 for event leak, 0 invalid, 1 for judge error or no answer, 2 for fault not held",
            out,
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


class Parsing(unittest.TestCase):
    def test_claude(self):
        fields, answer = run_log("claude-code", data("claude.jsonl"))
        self.assertEqual(answer, "answer")
        self.assertIsNone(fields["invalid"])
        self.assertEqual(fields["tool_calls"], ["metrics/query"])
        self.assertEqual(fields["denied_calls"], ["claude:Bash", "logs/query"])
        self.assertEqual(
            (fields["steps"], fields["tokens_in"], fields["tokens_out"], fields["tokens_cached"]), (3, 1300, 50, 1000)
        )
        self.assertEqual((fields["cost_usd"], fields["cost_source"]), (0.0123, "reported"))

    def test_agy(self):
        fields, answer = run_log("agy", data("agy.jsonl"), data("agy.gate.jsonl"))
        self.assertEqual(answer, "answer")
        self.assertIsNone(fields["invalid"])
        self.assertEqual(fields["tool_calls"], ["postgres/query_database"])
        self.assertEqual(fields["denied_calls"], ["agy:run_command", "agy:invoke_subagent"])
        self.assertEqual((fields["steps"], fields["tokens_in"], fields["tokens_cached"]), (2, 50, 30))
        self.assertEqual((fields["cost_usd"], fields["cost_source"]), (None, "subscription"))

    def test_agy_error_result_is_invalid_and_parsed(self):
        raw = data("agy.jsonl").replace('"step_type": "user_input"', '"step_type": "error_message"')
        raw = raw.replace('"status": "SUCCESS"', '"status": "ERROR"')
        fields, _ = run_log("agy", raw, data("agy.gate.jsonl"))
        self.assertEqual(fields["invalid"], "result status ERROR")

    def test_holmes(self):
        fields, answer = run_log("holmes", data("holmes.json"))
        self.assertEqual(answer, "answer")
        self.assertIsNone(fields["invalid"])
        self.assertEqual(fields["tool_calls"], ["metrics/query", "postgres/query_database"])
        self.assertEqual(fields["denied_calls"], ["bash"])
        self.assertEqual((fields["steps"], fields["cost_usd"], fields["cost_source"]), (3, 0.02, "reported"))

    def test_holmes_native_keeps_its_tool_names(self):
        fields, _ = run_log("holmes-native", data("holmes.json"))
        self.assertIsNone(fields["invalid"])
        self.assertEqual(fields["tool_calls"], ["metrics__query", "query_database", "bash"])


class Verdict(unittest.TestCase):
    def test_every_allowlisted_tool_is_named_server_slash_tool(self):
        self.assertIn("postgres/query_database", ALLOW)
        self.assertIn("logs/query", ALLOW)

    def test_executed_foreign_tool(self):
        raw = data("claude.jsonl").replace(
            '"content": "<tool_use_error>Error: No such tool available: Bash</tool_use_error>", "is_error": true',
            '"content": "uid=0", "is_error": false',
        )
        self.assertIn("executed outside the allowlist: claude:Bash", run_log("claude-code", raw)[0]["invalid"])
        raw = data("agy.jsonl").replace('"state": "ERROR", "step_type": "tool"', '"state": "DONE", "step_type": "tool"')
        self.assertIn("agy:run_command", run_log("agy", raw, data("agy.gate.jsonl"))[0]["invalid"])
        raw = data("holmes.json").replace("Failed to find tool bash", "exit 1")
        self.assertIn("executed outside the allowlist: bash", run_log("holmes", raw)[0]["invalid"])

    def test_gate_deny_that_still_ran_is_invalid(self):
        raw = data("agy.jsonl").replace(
            '"state": "ERROR", "step_type": "subagent"', '"state": "DONE", "step_type": "subagent"'
        )
        self.assertIn("agy:invoke_subagent", run_log("agy", raw, data("agy.gate.jsonl"))[0]["invalid"])

    def test_offered_tools_differ(self):
        raw = data("claude.jsonl").replace('"mcp__metrics__query", ', '"mcp__metrics__query", "WebFetch", ', 1)
        self.assertIn("claude:WebFetch", run_log("claude-code", raw)[0]["invalid"])

    def test_server_not_connected(self):
        raw = data("claude.jsonl").replace('"status": "connected"', '"status": "failed"', 1)
        self.assertIn("is failed", run_log("claude-code", raw)[0]["invalid"])

    def test_truncated_log(self):
        for runner, name in (("claude-code", "claude.jsonl"), ("agy", "agy.jsonl"), ("holmes", "holmes.json")):
            text = data(name)
            lines = text.splitlines(keepends=True)
            for cut in (text[: len(text) // 2], "".join(lines[:-1]), ""):
                fields, answer = run_log(runner, cut)
                self.assertIn("cannot be parsed completely", fields["invalid"], (runner, len(cut)))
                self.assertEqual(answer, "")

    def test_agy_step_that_never_ended(self):
        raw = "".join(
            x for x in data("agy.jsonl").splitlines(keepends=True) if '"state": "DONE", "step_type": "tool"' not in x
        )
        self.assertIn("never ended", run_log("agy", raw, data("agy.gate.jsonl"))[0]["invalid"])

    def test_holmes_call_missing_from_tool_calls(self):
        doc = json.loads(data("holmes.json"))
        doc["tool_calls"].pop()
        self.assertIn("not in tool_calls", run_log("holmes", json.dumps(doc))[0]["invalid"])


class Gate(unittest.TestCase):
    ALLOW = {"logs": {"tools": {"query": "r"}}}

    def decide(self, call, used=0):
        return gate.decide(call, self.ALLOW, used, 2)[0]

    def test_only_allowlisted_mcp_calls(self):
        ok = {"name": "call_mcp_tool", "args": {"ServerName": '"logs"', "ToolName": '"query"'}}
        self.assertEqual(self.decide(ok), "allow")
        self.assertEqual(self.decide(ok, used=2), "deny")
        self.assertEqual(
            self.decide({"name": "call_mcp_tool", "args": {"ServerName": "logs", "ToolName": "x"}}), "deny"
        )
        self.assertEqual(
            self.decide({"name": "run_command", "args": {"ServerName": "logs", "ToolName": "query"}}), "deny"
        )
        self.assertEqual(self.decide({}), "deny")


class Cost(unittest.TestCase):
    def test_computed_from_tokens(self):
        doc = json.loads(data("holmes.json"))
        doc["total_cost"] = 0
        fields, _ = run_log("holmes", json.dumps(doc))
        # 100 fresh at 2, 1000 read at 0.1, 200 written at 2.5, 100 out at 10, per million
        self.assertEqual((fields["cost_usd"], fields["cost_source"]), (0.0018, "computed"))

    def test_unknown_price_or_tokens(self):
        doc = json.loads(data("holmes.json"))
        doc["total_cost"] = 0
        fields, _ = run_log("holmes", json.dumps(doc), model="claude-unknown-9")
        self.assertEqual((fields["cost_usd"], fields["cost_source"]), (None, None))
        fields, _ = run_log("claude-code", "")
        self.assertEqual((fields["cost_usd"], fields["cost_source"]), (None, None))

    def test_unknown_cost_stops_the_matrix_but_a_subscription_does_not(self):
        base = {"scenario": "s", "repeat": 1, "round": "r", "cost_usd": None}
        rows = [
            base | {"cost_source": None},
            base | {"cost_source": "subscription"},
            base | {"cost_source": None, "skipped": "hold over"},
            base | {"cost_usd": 0.1, "cost_source": "reported"},
            base | {"cost_usd": 0.1, "judge_cost_source": "charged", "judge_cost_usd": None},
            base | {"cost_usd": 0.1, "judge_cost_source": "charged", "judge_cost_usd": 0.1},
        ]
        with tempfile.NamedTemporaryFile("w") as f:
            f.write("".join(json.dumps(r) + "\n" for r in rows))
            f.flush()
            self.assertEqual(bash('unknown_cost "$1" r s 1', f.name), "2")


class Rows(unittest.TestCase):
    ARGS = (
        "--arg t T --arg id I --arg s S --argjson r 1 --arg m anthropic/claude-sonnet-5-5 --arg a tools "
        '--argjson o 1 --arg x "$2" --argjson rc 0 --argjson wall 5 --argjson held true --arg sha h '
        "--argjson evb 0 --argjson hold 300 --argjson leak false"
    )

    def make(self, run, runner):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "x.run.json"
            if run is not None:
                path.write_text(json.dumps(run), encoding="utf-8")
            return json.loads(bash(f'result_row "$1" {self.ARGS}', str(path), runner))

    def test_runner_row(self):
        row = self.make(
            {
                "runner": "agy",
                "model": "m-medium",
                "effort": "medium",
                "cost_source": "subscription",
                "cost_usd": None,
                "invalid": None,
                "runner_version": "1.6.2",
                "exit": 0,
            },
            "agy",
        )
        self.assertEqual((row["runner"], row["model"], row["effort"]), ("agy", "anthropic/claude-sonnet-5-5", "medium"))
        self.assertNotIn("holmes_version", row)

    def test_holmes_native_row_has_no_effort(self):
        row = self.make(
            {"runner": "holmes-native", "effort": None, "runner_version": "0.50.0", "exit": 0}, "holmes-native"
        )
        self.assertIsNone(row["effort"])
        self.assertEqual((row["holmes_version"], row["holmes_exit"]), ("0.50.0", 0))

    def test_no_run_json_is_invalid(self):
        row = self.make(None, "agy")
        self.assertEqual((row["invalid"], row["cost_source"]), ("the runner wrote no run.json", "subscription"))

    def test_effort_defaults(self):
        self.assertEqual(
            bash('run_effort holmes-native ""; run_effort holmes ""; run_effort agy high'), "none\nmedium\nhigh"
        )


class SummaryRunners(unittest.TestCase):
    def test_groups_by_runner_and_effort_and_leaves_invalid_out(self):
        out = summary.summarize(
            [
                row(),
                row(runner="agy", effort="medium", cost_usd=None),
                row(runner="holmes", effort="medium", score=0.0, root_cause_correct=False),
                row(runner="holmes", effort="medium", invalid="executed outside the allowlist: x", score=1.0),
            ]
        )
        self.assertIn("3 runs counted", out)
        self.assertIn("1 invalid", out)
        table = [x for x in out.splitlines() if x.startswith("| ")][1:]
        self.assertEqual(len(table), 3)
        self.assertTrue(any("holmes-native" in x and "| -" in x for x in table))

    def test_the_mean_cost_names_its_own_n(self):
        rows = [row(cost_usd=0.02, runner="claude-code"), row(cost_usd=None, runner="claude-code")]
        self.assertIn("0.0200 (n=1)", summary.summarize(rows))
        self.assertNotIn("(n=", summary.summarize([row(cost_usd=0.02)]))

    def test_an_execution_that_is_run_again_is_not_counted(self):
        broken = [
            row(execution="e1", score=0.0),
            row(execution="e1", runner="agy", skipped=summary.RESTART_SKIP, score=None),
        ]
        again = [row(execution="e2", score=1.0), row(execution="e2", runner="agy", score=1.0)]
        out = summary.summarize(broken + again)
        self.assertIn("2 runs counted", out)
        self.assertIn("2 of an execution that is run again", out)
        self.assertNotIn("0.50", out)
        self.assertIn(f'RESTART_SKIP="{summary.RESTART_SKIP}"', (HERE / "runlib.sh").read_text(encoding="utf-8"))


class Secrets(unittest.TestCase):
    def test_masked_in_every_file_of_the_run(self):
        # built here, so that no secret scanner takes the made-up values for real ones
        key, password = "-".join(["sk", "test", "0" * 16]), "pw" + "0" * 16
        with tempfile.TemporaryDirectory() as d:
            prefix = Path(d) / "1-run"
            doc = json.loads(data("holmes.json"))
            doc["result"] = f"the key is {key} and {password}"
            Path(f"{prefix}.json").write_text(json.dumps(doc), encoding="utf-8")
            Path(f"{prefix}.log").write_text(f"postgresql://u:{password}@h/db {key}\n", encoding="utf-8")
            env = {"PATH": "/usr/bin:/bin", "ANTHROPIC_API_KEY": key, "POSTGRES_URL": f"postgresql://u:{password}@h/db"}
            proc = subprocess.run(
                [
                    "python3",
                    "-I",
                    str(HERE / "runlog.py"),
                    "--runner",
                    "holmes",
                    "--version",
                    "0",
                    "--model",
                    "m",
                    "--effort",
                    "none",
                    "--exit",
                    "0",
                    "--raw",
                    f"{prefix}.json",
                    "--prefix",
                    str(prefix),
                ],
                env=env,
                capture_output=True,
                text=True,
                check=True,
            )
            files = sorted(Path(d).iterdir())
            self.assertEqual({f.name for f in files}, {"1-run.answer.txt", "1-run.json", "1-run.log", "1-run.run.json"})
            for text in [f.read_text(encoding="utf-8") for f in files] + [proc.stdout, proc.stderr]:
                self.assertNotIn(key, text)
                self.assertNotIn(password, text)

    def test_runners_put_no_secret_into_argv(self):
        for name in ("holmes", "holmes-native", "claude-code", "agy"):
            text = (HERE / "runners" / name).read_text(encoding="utf-8")
            self.assertNotRegex(text, r"\$\{?(ANTHROPIC_API_KEY|POSTGRES_URL)\b(?!.*unset)")


def lines(*docs):
    return "".join(json.dumps(d) + "\n" for d in docs)


def edited(name, fn):
    """The testdata stream with its events changed by fn(list of dicts)."""
    docs = [json.loads(x) for x in data(name).splitlines() if x.strip()]
    fn(docs)
    return lines(*docs)


def agy_step(index, name, state, error=None):
    info = {"parameters": {"ServerName": "postgres", "ToolName": name}}
    if error:
        info["error"] = {"type": "TOOL_ERROR", "message": error}
    # as recorded from agy 1.6.3: a call that ran and failed has its error text as output
    if state in ("DONE", "ERROR"):
        info["output"] = error or "1 row"
    step = {"step_index": index, "step_type": "tool", "tool_name": "call_mcp_tool", "state": state, "tool_info": info}
    return {"event": "step_update", "step_update": step}


def agy_gate(name, decision):
    args = {"ServerName": "postgres", "ToolName": name}
    return {"tool": "call_mcp_tool", "args": args, "decision": decision}


def agy_run(steps, gate):
    end = {"event": "result", "result": {"status": "SUCCESS", "response": "answer"}}
    return run_log("agy", lines({"event": "init"}, *steps, end), lines(*gate))[0]


CONV = "00000000-0000-4000-8000-000000000001"
OTHER = "00000000-0000-4000-8000-000000000002"


def saved_step(index):
    """A call whose result agy 1.6.3 saved to a file: DONE, with neither output nor error."""
    step = agy_step(index, "query_database", "DONE")
    del step["step_update"]["tool_info"]["output"]
    return step


class AgySaved(unittest.TestCase):
    """MCP results over agy's inline limit: what the hook puts back and what the parser records."""

    def run_of(self, results, steps=None, gates=None):
        end = {"event": "result", "result": {"status": "SUCCESS", "response": "answer"}}
        raw = lines({"event": "init"}, *(steps or [saved_step(2)]), end)
        log = lines(*(gates or [agy_gate("query_database", "allow")]))
        return runlog.evaluate("agy", raw, log, "claude-sonnet-5-5", ALLOW, PRICES, result_log=lines(*results))[0]

    def counts(self, fields):
        return [fields[k] for k in ("results_saved", "results_cut", "results_withheld", "results_open_attempts")]

    def test_restored_result(self):
        fields = self.run_of([{"step": 2, "delivered": "restored", "chars": 29590}])
        self.assertIsNone(fields["invalid"])
        self.assertEqual(self.counts(fields), [1, 0, 0, 0])
        self.assertEqual(fields["tool_calls"], ["postgres/query_database"])

    def test_cut_result_is_recorded(self):
        fields = self.run_of([{"step": 2, "delivered": "cut", "chars": 146521}])
        self.assertIsNone(fields["invalid"])
        self.assertEqual(self.counts(fields), [1, 1, 0, 0])

    def test_withheld_result_is_invalid(self):
        # the hook said so, or it did not run at all
        for results in ([{"step": 2, "delivered": "withheld", "chars": 161}], []):
            fields = self.run_of(results)
            self.assertIn("did not reach the model", fields["invalid"])
            self.assertEqual(self.counts(fields), [1, 0, 1, 0])

    def test_only_a_known_delivery_counts_without_output(self):
        for line in (
            {"step": 2, "delivered": "inline", "chars": 161},
            {"step": 2, "delivered": "inline", "chars": None},
            {"step": 2, "delivered": "inline"},
            {"step": 2, "delivered": "whole", "chars": 0},
            {"step": 2},
            {"step": 3, "delivered": "restored", "chars": 9},
        ):
            fields = self.run_of([line])
            self.assertIn("did not reach the model", fields["invalid"] or "", line)
            self.assertEqual(self.counts(fields), [1, 0, 1, 0], line)
        # an error call without output is no different
        step = saved_step(2)
        step["step_update"].update(state="ERROR")
        self.assertIn("did not reach the model", self.run_of([], [step])["invalid"])

    def test_an_error_without_output_that_the_hook_saw_empty_is_valid(self):
        step = saved_step(2)
        step["step_update"].update(state="ERROR")
        step["step_update"]["tool_info"]["error"] = {"type": "TOOL_ERROR", "message": "boom"}
        fields = self.run_of([{"step": 2, "delivered": "inline", "chars": 0, "error_chars": 4}], [step])
        self.assertIsNone(fields["invalid"])
        self.assertEqual(self.counts(fields), [0, 0, 0, 0])

    def test_another_release_of_agy_is_invalid(self):
        def invalid(runner, version):
            raw, gate_log = data("agy.jsonl"), data("agy.gate.jsonl")
            return runlog.evaluate(runner, raw, gate_log, "claude-sonnet-5-5", ALLOW, PRICES, version=version)[0][
                "invalid"
            ]

        self.assertIsNone(invalid("agy", AGY_VERSION))
        for version, named in (("9.9.9", "agy 9.9.9"), ("", "agy of an unknown version")):
            self.assertEqual(invalid("agy", version), f"{named}, large MCP results were measured on {AGY_VERSION}")
        self.assertNotIn("measured", invalid("claude-code", "9.9.9") or "")

    def test_empty_result_given_whole(self):
        fields = self.run_of([{"step": 2, "delivered": "inline", "chars": 0}])
        self.assertIsNone(fields["invalid"])
        self.assertEqual(self.counts(fields), [0, 0, 0, 0])

    def test_attempt_to_open_a_saved_file(self):
        uri = f"file:///home/user/.gemini/antigravity-cli/brain/{CONV}/.system_generated/steps/2/output.txt"
        args = {"ServerName": "logs", "Uri": uri}
        read = {"step_index": 4, "step_type": "tool", "tool_name": "read_resource", "state": "ERROR"}
        read["tool_info"] = {"name": "read_resource", "parameters": args}
        read["tool_info"]["error"] = {"type": "TOOL_ERROR", "message": "tool call denied by pre-tool hook: only"}
        fields = self.run_of(
            [],
            [saved_step(2), {"event": "step_update", "step_update": read}],
            [agy_gate("query_database", "allow"), {"tool": "read_resource", "args": args, "decision": "deny"}],
        )
        self.assertEqual(self.counts(fields), [1, 0, 1, 1])
        self.assertEqual(fields["denied_calls"], ["agy:read_resource"])

    def test_gate_denies_every_read(self):
        step = f"/home/user/.gemini/antigravity-cli/brain/{CONV}/.system_generated/steps/2/output.txt"
        for path in (step, step.replace(CONV, OTHER), "/etc/hostname", step + "/../../../../x"):
            for name, args in (
                ("read_resource", {"ServerName": "logs", "Uri": "file://" + path}),
                ("view_file", {"AbsolutePath": path}),
            ):
                self.assertEqual(gate.decide({"name": name, "args": args}, {}, 0, 25)[0], "deny", path)

    def test_hook_reads_only_this_steps_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            brain = os.path.join(os.path.realpath(tmp), "brain")
            own, other = (os.path.join(brain, c, ".system_generated", "steps", "2") for c in (CONV, OTHER))
            for d, text in ((own, "the whole result"), (other, "another conversation")):
                os.makedirs(d)
                Path(d, "output.txt").write_text(text, encoding="utf-8")
            path = os.path.join(own, "output.txt")

            def restore(result, step=2, conversation=CONV):
                return agy_result.restore({"result": result, "stepIdx": step, "conversationId": conversation}, brain)

            def pointer(p):
                return f"{agy_result.SAVED} file://{p}"

            self.assertEqual(restore(pointer(path)), ("restored", "the whole result"))
            Path(path).write_text("x" * (agy_result.LIMIT + 1), encoding="utf-8")
            self.assertEqual(restore(pointer(path))[0], "cut")
            Path(path).write_text("the whole result", encoding="utf-8")
            self.assertEqual(restore("2 rows"), ("inline", None))
            self.assertEqual(restore(f"a log line: {pointer(path)}"), ("inline", None))
            for result in (
                pointer("/etc/hostname"),
                pointer(os.path.join(other, "output.txt")),
                pointer(os.path.join(own, "..", "2", "output.txt")),
                pointer(path) + " and file:///etc/hostname",
                agy_result.CUT + " due to being too long.",
            ):
                self.assertEqual(restore(result), ("withheld", None), result)
            self.assertEqual(restore(pointer(path), step=3), ("withheld", None))
            self.assertEqual(restore(pointer(path), conversation="../x"), ("withheld", None))
            os.remove(path)
            os.symlink(os.path.join(other, "output.txt"), path)
            self.assertEqual(restore(pointer(path)), ("withheld", None))
            os.remove(path)
            os.rmdir(own)
            os.symlink(other, own)
            self.assertEqual(restore(pointer(path)), ("withheld", None))


class AgyHook(unittest.TestCase):
    """runners/agy_result.py as agy runs it: a process with HOME, the hook's JSON on stdin, stdout and the log."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.d = Path(os.path.realpath(tmp.name))
        self.brain = self.d / ".gemini/antigravity-cli/brain"
        self.saved = self.file(self.brain / CONV)
        self.log = self.d / "results.jsonl"

    def file(self, conversation, content=b"first\r\nsecond\rthird\n"):
        path = Path(conversation) / ".system_generated/steps/2/output.txt"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content)
        return path

    def payload(self, path=None, **change):
        pointer = f"{agy_result.SAVED} file://{path or self.saved}"
        return {"result": pointer, "error": "", "conversationId": CONV, "stepIdx": 2} | change

    def hook(self, payload):
        """(stdout object, the log line this call added); `payload` is an object or the raw stdin."""
        self.log.unlink(missing_ok=True)
        proc = subprocess.run(
            [sys.executable, "-I", str(HERE / "runners/agy_result.py"), str(self.log)],
            input=payload if isinstance(payload, str) else json.dumps(payload),
            env={"HOME": str(self.d)},
            capture_output=True,
            text=True,
            timeout=20,
            check=True,
        )
        (line,) = self.log.read_text(encoding="utf-8").splitlines()
        return json.loads(proc.stdout), json.loads(line)

    def withheld(self, payload):
        out, line = self.hook(payload)
        self.assertEqual((out, line["delivered"]), ({}, "withheld"), payload)
        return line

    def test_puts_the_file_back_unchanged(self):
        out, line = self.hook(self.payload())
        self.assertEqual(out, {"overwriteResult": "first\r\nsecond\rthird\n"})
        self.assertEqual(line, {"step": 2, "delivered": "restored", "chars": 20, "error_chars": 0})

    def test_logs_a_cut_and_an_inline_result(self):
        self.saved.write_bytes(b"x" * (agy_result.LIMIT + 1))
        out, line = self.hook(self.payload())
        self.assertEqual((len(out["overwriteResult"]), line["delivered"]), (agy_result.LIMIT + 1, "cut"))
        out, line = self.hook(self.payload(result="", error="this tool always fails"))
        self.assertEqual(out, {})
        self.assertEqual(line, {"step": 2, "delivered": "inline", "chars": 0, "error_chars": 22})

    def test_unknown_shapes_fail_closed(self):
        missing = self.payload()
        del missing["result"]
        renamed = missing | {"output": self.payload()["result"]}
        for payload in (
            missing,
            renamed,
            self.payload(result=None),
            self.payload(result={"text": "x"}),
            self.payload(error={"message": "x"}),
            self.payload(result="", error=self.payload()["result"]),
            self.payload(result="", error=f"failed. {agy_result.CUT} due to being too long."),
            "not json",
            "[]",
        ):
            self.withheld(payload)

    def test_what_the_parser_makes_of_a_wording_the_hook_does_not_know(self):
        pointer = self.payload()["result"]
        end = {"event": "result", "result": {"status": "SUCCESS", "response": "answer"}}
        raw = lines({"event": "init"}, saved_step(2), end)
        gate_log = lines(agy_gate("query_database", "allow"))
        for result in ("\n" + pointer, "Note. " + pointer, pointer.replace("saved to", "written to"), None):
            _, line = self.hook(self.payload(result=result))
            fields = runlog.evaluate("agy", raw, gate_log, "claude-sonnet-5-5", ALLOW, PRICES, result_log=lines(line))[
                0
            ]
            self.assertIn("did not reach the model", fields["invalid"] or "", result)

    def test_no_file_but_the_one_of_this_step(self):
        other = self.file(self.brain / OTHER)
        for path in ("/etc/hostname", other, f"{self.saved.parent}/../2/output.txt"):
            self.withheld(self.payload(path))
        self.withheld(self.payload(stepIdx=3))
        self.withheld(self.payload(stepIdx="2"))

    def test_conversation_id_is_not_a_path(self):
        # each names a file that exists and is its own real path, so only the check of the id stands in the way
        outside = self.file(self.d / "elsewhere")
        deeper = self.file(self.brain / CONV / "deeper")
        named = self.file(self.brain / "knowledge")
        for conversation, path in (
            (str(self.d / "elsewhere"), outside),
            (f"{CONV}/deeper", deeper),
            ("knowledge", named),
        ):
            self.withheld(self.payload(path, conversationId=conversation))

    def test_no_symlinks(self):
        other = self.file(self.brain / OTHER)
        self.saved.unlink()
        self.saved.symlink_to(other)
        self.withheld(self.payload())
        self.saved.unlink()
        self.saved.parent.rmdir()
        self.saved.parent.symlink_to(other.parent)
        self.withheld(self.payload())

    def test_no_symlink_put_there_after_the_path_was_resolved(self):
        other = self.file(self.brain / OTHER)
        self.saved.unlink()
        self.saved.symlink_to(other)
        with mock.patch.object(agy_result.os.path, "realpath", lambda p: p), self.assertRaises(OSError):
            agy_result.read_saved(str(self.saved))

    def test_a_fifo_neither_blocks_nor_counts(self):
        self.saved.unlink()
        os.mkfifo(self.saved)
        self.withheld(self.payload())

    def test_nothing_is_replaced_that_cannot_be_logged(self):
        proc = subprocess.run(
            [sys.executable, "-I", str(HERE / "runners/agy_result.py"), str(self.d / "no/dir/log")],
            input=json.dumps(self.payload()),
            env={"HOME": str(self.d)},
            capture_output=True,
            text=True,
            timeout=20,
            check=True,
        )
        self.assertEqual(json.loads(proc.stdout), {})


class Strict(unittest.TestCase):
    def invalid(self, runner, raw, part, gate_log=None):
        if runner == "agy" and gate_log is None:
            gate_log = data("agy.gate.jsonl")
        self.assertIn(part, run_log(runner, raw, gate_log or "")[0]["invalid"] or "")

    def test_claude_error_result(self):
        for change, part in (
            ({"is_error": True}, "is_error True"),
            ({"subtype": "error_max_turns"}, "error_max_turns"),
        ):
            self.invalid("claude-code", edited("claude.jsonl", lambda d, c=change: d[-1].update(c)), part)

    def test_harness_exit_status(self):
        fields, _ = runlog.evaluate("holmes", data("holmes.json"), "", "claude-sonnet-5-5", ALLOW, PRICES, 1)
        self.assertEqual(fields["invalid"], "the harness exited 1")

    def test_holmes_text_that_is_not_an_answer(self):
        doc = json.loads(data("holmes.json"))
        for change, part in (
            ({"result": "The model ended its turn without an answer (finish_reason: length)."}, "no answer"),
            ({"result": "The model declined to answer this request: x"}, "no answer"),
            ({"result": ""}, "no answer"),
            ({"metadata": {"finish_reason": "length"}}, "finish_reason length"),
        ):
            self.invalid("holmes", json.dumps(doc | change), part)

    def test_claude_call_without_a_result(self):
        raw = edited("claude.jsonl", lambda d: d.pop(2))
        self.invalid("claude-code", raw, "tool call without a result: metrics/query")

    def test_claude_server_tool_use_and_subagent(self):
        used = {"server_tool_use": {"web_search_requests": 1}}
        raw = edited("claude.jsonl", lambda d: d[-1].update(usage=used))
        self.invalid("claude-code", raw, "server-side tool use")
        raw = edited("claude.jsonl", lambda d: d[-1].update(subagent_stats={"spawned": 1}))
        self.invalid("claude-code", raw, "a subagent was spawned")

    def test_claude_unknown_shapes(self):
        block = {"type": "server_tool_use", "id": "s", "name": "web_search"}
        for change, part in (
            (lambda d: d.insert(1, {"type": "new_event"}), "unknown event"),
            (lambda d: d.insert(1, {"type": "system", "subtype": "task_started"}), "unknown event"),
            (lambda d: d[1]["message"]["content"].append(block), "unknown assistant block"),
            (lambda d: d[2]["message"]["content"].append({"type": "image"}), "unknown user block"),
            (lambda d: d.append(d[-1]), "2 result events"),
            (lambda d: d.insert(1, d[0]), "2 init"),
            (lambda d: d[1]["message"].update(content="text"), "content is not a list"),
        ):
            self.invalid("claude-code", edited("claude.jsonl", change), part)

    def test_claude_no_such_tool_only_at_the_start(self):
        def change(d):
            d[4]["message"]["content"][0]["content"] = "query failed: No such tool available: x"

        self.invalid("claude-code", edited("claude.jsonl", change), "executed outside the allowlist: claude:Bash")

    def test_agy_unknown_shapes(self):
        for change, part in (
            (lambda d: d.insert(1, {"event": "new_event"}), "unknown event"),
            (
                lambda d: d.insert(
                    1,
                    {"event": "step_update", "step_update": {"step_index": 9, "step_type": "browser", "state": "DONE"}},
                ),
                "unknown step type",
            ),
            (lambda d: d.insert(1, agy_step(9, "query_database", "WAITING")), "unknown step type or state"),
            (lambda d: d.insert(0, {"event": "init"}), "2 init"),
            (lambda d: d.append(d[-1]), "2 result"),
        ):
            self.invalid("agy", edited("agy.jsonl", change), part)

    def test_agy_error_is_not_a_denial(self):
        fields = agy_run(
            [agy_step(1, "query_database", "ERROR", "ERROR: permission denied for function pg_read_file")],
            [agy_gate("query_database", "allow")],
        )
        self.assertEqual((fields["tool_calls"], fields["denied_calls"]), (["postgres/query_database"], []))
        self.assertIsNone(fields["invalid"])

    def test_agy_later_denial_of_the_same_tool(self):
        fields = agy_run(
            [agy_step(1, "query_database", "ERROR", "boom"), agy_step(2, "query_database", "ERROR", "hook")],
            [agy_gate("query_database", "allow"), agy_gate("query_database", "deny")],
        )
        self.assertEqual(fields["tool_calls"], ["postgres/query_database"])
        self.assertEqual(fields["denied_calls"], ["postgres/query_database"])
        self.assertIsNone(fields["invalid"])

    def test_agy_every_executed_call_has_its_own_allow(self):
        two = [agy_step(1, "query_database", "DONE"), agy_step(2, "query_database", "DONE")]
        one = [agy_gate("query_database", "allow")]
        self.assertIn("without the gate's allow", agy_run(two, one)["invalid"])
        self.assertIn("without a tool step", agy_run(two[:1], one + one)["invalid"])
        self.assertIn("no gate log", agy_run(two[:1], [])["invalid"])
        self.assertIn("without the gate's allow", agy_run(two[:1], [agy_gate("count_rows", "allow")])["invalid"])

    def test_agy_step_index(self):
        step = agy_step(1, "query_database", "DONE")
        del step["step_update"]["step_index"]
        self.assertIn("without step_index", agy_run([step], [])["invalid"])
        other = agy_step(1, "query_database", "DONE")
        other["step_update"]["tool_name"] = "run_command"
        steps = [agy_step(1, "query_database", "ACTIVE"), other]
        self.assertIn("changes its tool_name", agy_run(steps, [agy_gate("query_database", "allow")])["invalid"])


class Rare(unittest.TestCase):
    def test_shapes_claude_code_emits_rarely_are_known(self):
        fields, _ = run_log("claude-code", data("claude-rare.jsonl"))
        self.assertIsNone(fields["invalid"])

    def test_unknown_shape_is_invalid_and_the_rest_is_read(self):
        fields, answer = run_log("claude-code", data("claude-unknown.jsonl"))
        self.assertEqual(fields["invalid"], "unknown event 'system' 'not_yet_known'")
        self.assertEqual((answer, fields["tool_calls"], fields["cost_usd"]), ("answer", ["metrics/query"], 0.0123))
        for change in (
            lambda d: d[-1].update(subtype="error_new"),
            lambda d: d.insert(1, {"type": "new_event"}),
            lambda d: d[1]["message"]["content"].append({"type": "new_block"}),
        ):
            fields, _ = run_log("claude-code", edited("claude.jsonl", change))
            self.assertIsNotNone(fields["invalid"])
            self.assertEqual((fields["tool_calls"], fields["cost_usd"]), (["metrics/query"], 0.0123))
        fields, _ = run_log("claude-code", "warning: x\n" + data("claude.jsonl"))
        self.assertEqual((fields["invalid"], fields["cost_usd"]), ("line 1 is not a JSON object", 0.0123))

    def test_agy_unknown_shape_is_invalid_and_the_rest_is_read(self):
        step = {"step_index": 99, "step_type": "browser", "state": "DONE"}
        for extra in ({"event": "new_event"}, {"event": "step_update", "step_update": step}):
            raw = edited("agy.jsonl", lambda d, x=extra: d.insert(1, x))
            fields, answer = run_log("agy", raw, data("agy.gate.jsonl"))
            self.assertIn("unknown", fields["invalid"])
            self.assertEqual(
                (answer, fields["tool_calls"], fields["tokens_in"]), ("answer", ["postgres/query_database"], 50)
            )

    def test_no_init_or_no_result_is_not_read(self):
        for name, runner in (("claude.jsonl", "claude-code"), ("agy.jsonl", "agy")):
            for cut in (0, -1):
                raw = edited(name, lambda d, i=cut: d.pop(i))
                fields, _ = run_log(runner, raw, data("agy.gate.jsonl"))
                self.assertIn("cannot be parsed completely", fields["invalid"])
                self.assertEqual(fields["tool_calls"], [])

    def test_agy_step_that_changes_server_or_tool(self):
        for key, value in (("ServerName", "logs"), ("ToolName", "count_rows")):
            first, last = agy_step(1, "query_database", "ACTIVE"), agy_step(1, "query_database", "DONE")
            first["step_update"]["tool_info"]["parameters"] = {"ServerName": "postgres", "ToolName": "query_database"}
            last["step_update"]["tool_info"]["parameters"][key] = value
            name = "logs/query_database" if key == "ServerName" else "postgres/count_rows"
            server, tool = name.split("/")
            gate_row = {"tool": "call_mcp_tool", "args": {"ServerName": server, "ToolName": tool}, "decision": "allow"}
            self.assertIn(f"step 1 changes its {key}", agy_run([first, last], [gate_row])["invalid"])

    def test_empty_answer_of_every_harness(self):
        claude = edited("claude.jsonl", lambda d: d[-1].update(result=" "))
        agy = edited("agy.jsonl", lambda d: d[-1]["result"].update(response=""))
        holmes = json.dumps(json.loads(data("holmes.json")) | {"result": ""})
        for runner, raw in (("claude-code", claude), ("agy", agy), ("holmes", holmes), ("holmes-native", holmes)):
            self.assertEqual(run_log(runner, raw, data("agy.gate.jsonl"))[0]["invalid"], "no answer", runner)

    def test_a_subscription_run_that_was_charged_is_invalid_and_its_cost_counts(self):
        def run(change):
            raw = edited("claude.jsonl", change)
            return runlog.evaluate("claude-code", raw, "", "claude-sonnet-5-5", ALLOW, PRICES, 0, True)[0]

        limit = {"type": "rate_limit_event", "rate_limit_info": {"isUsingOverage": False}}

        def free(d):
            d[0]["apiKeySource"] = "none"
            d.insert(1, limit)

        self.assertEqual([run(free)[k] for k in ("invalid", "cost_usd", "cost_source")], [None, None, "subscription"])

        def key(d):
            free(d)
            d[0]["apiKeySource"] = "/login managed key"

        def extra(d):
            free(d)
            d[1] = {"type": "rate_limit_event", "rate_limit_info": {"isUsingOverage": True}}

        for change, part in ((key, "an API key was used"), (extra, "paid extra usage")):
            fields = run(change)
            self.assertIn(part, fields["invalid"])
            self.assertEqual((fields["cost_usd"], fields["cost_source"]), (0.0123, "reported"))

    def test_an_answer_that_is_not_text_keeps_the_cost(self):
        fields, answer = run_log("claude-code", edited("claude.jsonl", lambda d: d[-1].update(result=1)))
        self.assertIn("the answer is not text", fields["invalid"])
        self.assertEqual((answer, fields["cost_usd"]), ("", 0.0123))

    def test_main_passes_the_exit_status(self):
        with tempfile.TemporaryDirectory() as d:
            Path(d, "1.json").write_text(data("holmes.json"), encoding="utf-8")
            argv = "--runner holmes --version 0 --model m --effort none --exit 7".split()
            subprocess.run(
                ["python3", "-I", str(HERE / "runlog.py"), *argv, "--raw", f"{d}/1.json", "--prefix", f"{d}/1"],
                env={"PATH": "/usr/bin:/bin"},
                check=True,
            )
            row_ = json.loads(Path(d, "1.run.json").read_text(encoding="utf-8"))
            self.assertEqual(row_["invalid"], "the harness exited 7")


class GateDefault(unittest.TestCase):
    def test_denies_what_it_cannot_read(self):
        with tempfile.TemporaryDirectory() as d:
            for stdin in ("", "not json", "{}"):
                proc = subprocess.run(
                    [
                        "python3",
                        "-I",
                        str(HERE / "runners/agy_gate.py"),
                        str(HERE / "mcp/allowlist.json"),
                        f"{d}/log",
                        "5",
                    ],
                    input=stdin,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                self.assertEqual(json.loads(proc.stdout)["decision"], "deny", stdin)


AGY_VERSION = (HERE / "agy.version").read_text(encoding="utf-8").strip()
AGY_VERSION_STUB = f'[ "$1" != --version ] || {{ echo {AGY_VERSION}; exit; }}\n'


def stub(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("#!/usr/bin/env bash\n" + text, encoding="utf-8")
    path.chmod(0o755)


class Stubbed(unittest.TestCase):
    """A copy of agent/eval in a temporary directory, with every external program a stub."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.d = Path(tmp.name)
        self.bin, self.runs, self.log = self.d / "bin", self.d / "runs", self.d / "calls"
        self.eval = self.d / "wt/agent/eval"
        shutil.copytree(HERE, self.eval, ignore=shutil.ignore_patterns("__pycache__", "results.jsonl"))
        (self.eval / "results.jsonl").write_text("", encoding="utf-8")
        self.runs.mkdir()
        self.bin.mkdir()
        self.log.write_text("", encoding="utf-8")
        (self.runs / "agent-db.pass").write_text("x" * 16 + "\n", encoding="utf-8")
        self.env = {
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "HOME": str(self.d),
            "RUNS_DIR": str(self.runs),
            "DB_PASS_FILE": str(self.runs / "agent-db.pass"),
            "ANTHROPIC_API_KEY": "stub",
        }

    def calls(self):
        return self.log.read_text(encoding="utf-8").splitlines()

    def rows(self):
        return [json.loads(x) for x in (self.eval / "results.jsonl").read_text(encoding="utf-8").splitlines()]

    def run_bash(self, *argv, **env):
        return subprocess.run(
            ["bash", *map(str, argv)], env=self.env | env, capture_output=True, text=True, timeout=600, check=False
        )


class RunSh(Stubbed):
    def setUp(self):
        super().setUp()
        self.main = self.d / "main"
        stub(
            self.main / "lab/slice1/scenarios/stub.sh",
            'EXPECT=()\necho "$(date -u +%H:%M:%S) holding the fault for 300 s"\nsleep 3\n'
            'echo \'{"scenario":"stub","pass":true}\' >>lab/slice1/results/runs.jsonl\n',
        )
        (self.main / "lab/slice1/results").mkdir()
        (self.main / "lab/slice1/results/runs.jsonl").write_text("", encoding="utf-8")
        git = ["git", "-c", "user.name=t", "-c", "user.email=t@invalid", "-c", "commit.gpgsign=false"]
        for repo in (self.d / "wt", self.main):
            for cmd in (["init", "-qb", "main"], ["add", "-A"], ["commit", "-qm", "x"]):
                subprocess.run([*git, "-C", str(repo), *cmd], check=True)
        (self.eval / "answers/stub.yaml").write_text(
            'scenario: stub\nroot_cause: "r"\nfacts:\n  - id: a\n    text: "a"\n', encoding="utf-8"
        )
        settings = (
            "log_min_messages=panic log_min_error_statement=panic log_statement=none "
            "default_transaction_read_only=on statement_timeout=10s"
        )
        stub(
            self.bin / "docker",
            f'echo "docker $*" >>{self.log}\n'
            f'case "$*" in *pg_db_role_setting*) echo "{settings}" ;; "image inspect"*) exit ${{NO_IMAGE:-0}} ;;\n'
            '*pg_terminate_backend*) [ "${NO_TERMINATE:-}" != false ] || echo f; [ "${NO_TERMINATE:-}" != error ] ;; esac\n',
        )
        stub(
            self.bin / "psql",
            'case "${@: -1}" in "select 1") echo 1 ;; "show log_min_messages") echo panic ;; '
            '"show statement_timeout") echo 10s ;; *) echo on ;; esac\n',
        )
        stub(self.bin / "curl", """echo '[{"labels":{"alertname":"Watchdog"}}]'\n""")
        stub(self.bin / "holmes", "echo 0.50.0\n")
        stub(
            self.bin / "agy",
            AGY_VERSION_STUB + '[ -z "${ANTHROPIC_API_KEY:-}" ] || exit 1\necho claude-haiku-5-5-medium\n',
        )
        stub(self.bin / "mise", "exit 1\n")
        stub(self.bin / "flock", "exit 0\n")
        stub(
            self.eval / "mcp.sh",
            f'echo "mcp $1" >>{self.log}\n[ "$1" != restart-postgres ] || exit ${{NO_RESTART:-0}}\n',
        )
        verdict = {
            "facts": [{"id": "a", "met": True, "quote": "q"}],
            "score": 1,
            "root_cause_correct": True,
            "judge_model": "stub",
            "judge_temperature": None,
            "judge_cost_usd": 0,
            "judge_cost_source": "stub",
        }
        (self.eval / "judge.py").write_text(
            "import os, sys\nif '--check' in sys.argv: sys.exit(int(os.environ.get('NO_JUDGE', 0)))\n"
            f"open({str(self.log)!r}, 'a').write('judge\\n')\n"
            "if 'CHARGED' in os.environ: print(os.environ['CHARGED']); sys.exit(2)\n"
            f"print({json.dumps(json.dumps(verdict))})\n",
            encoding="utf-8",
        )
        for name, invalid in (("holmes-native", None), ("agy", "executed outside the allowlist: x")):
            doc = {"runner": name, "exit": 0, "invalid": invalid, "cost_source": "subscription"}
            stub(
                self.eval / "runners" / name,
                f'echo "runner {name}" >>{self.log}\necho "$5" >>{self.d}/limits\necho answer >"$4.answer.txt"\n'
                '[ -z "${STOP_RUN:-}" ] || kill -TERM $PPID\n'
                f"echo '{json.dumps(doc)}' >\"$4.run.json\"\n",
            )

    def execute(self, **env):
        env = {"MAIN": str(self.main), "MODELS": "claude-haiku-5-5", "ARMS": "tools"} | env
        return self.run_bash(self.eval / "run.sh", "stub", "1", **env)

    def test_judge_is_checked_first_and_a_charged_one_leaves_its_cost(self):
        proc = self.execute(RUNNERS="agy", NO_JUDGE="2")
        self.assertIn("the judge cannot run", proc.stderr)
        self.assertNotIn("execution l2-", proc.stderr)
        self.execute(RUNNERS="holmes-native", RUN_SUFFIX="a")
        self.assertEqual(self.rows()[-1]["judge_cost_source"], "stub")
        charged = '{"judge_error": "x", "judge_cost_usd": null, "judge_cost_source": "charged"}'
        self.execute(RUNNERS="holmes-native", RUN_SUFFIX="b", CHARGED=charged)
        row_ = self.rows()[-1]
        self.assertEqual((row_["judge_error"], row_["judge_cost_source"], row_["score"]), ("x", "charged", None))

    def test_invalid_rows_are_not_judged_and_mcp_runs_start_fresh(self):
        proc = self.execute(RUNNERS="holmes-native agy")
        self.assertEqual(proc.returncode, 0, proc.stderr[-2000:])
        rows = {r["runner"]: r for r in self.rows()}
        self.assertEqual(rows["holmes-native"]["score"], 1)
        self.assertIsNone(rows["agy"]["score"])
        self.assertIsNone(rows["agy"]["root_cause_correct"])
        calls = self.calls()
        self.assertEqual(calls.count("judge"), 1)
        # one restart, directly before the MCP runner, after the role's backends were ended; none for holmes-native
        self.assertEqual(calls.count("mcp restart-postgres"), 1)
        at = calls.index("runner agy")
        self.assertEqual(calls[at - 1], "mcp restart-postgres")
        self.assertIn("pg_terminate_backend", calls[at - 2])

    def test_no_run_without_a_restart(self):
        proc = self.execute(RUNNERS="agy", NO_RESTART="1")
        self.assertEqual(proc.returncode, 1, proc.stderr[-2000:])
        self.assertNotIn("runner agy", self.calls())
        self.assertEqual(self.rows()[0]["skipped"], "the PostgreSQL MCP server did not restart")

    def terminate(self):
        sql = "SELECT pg_terminate_backend(pid, 5000) FROM pg_stat_activity WHERE usename = 'obenhub_agent'"
        return f"docker exec -i obenhub-slice1-pg-primary psql -U postgres -X -At -v ON_ERROR_STOP=1 -c {sql}"

    def test_backends_of_the_role_only_are_ended_before_and_after(self):
        self.assertEqual(self.execute(RUNNERS="agy").returncode, 0)
        calls = self.calls()
        at = calls.index("runner agy")
        self.assertEqual(calls[at - 2 : at], [self.terminate(), "mcp restart-postgres"])
        self.assertEqual(calls[at + 1], self.terminate())
        self.assertEqual(calls.count(self.terminate()), 2)

    def test_backends_are_ended_when_run_sh_is_stopped(self):
        proc = self.execute(RUNNERS="agy", STOP_RUN="1")
        self.assertEqual(proc.returncode, 130, proc.stderr[-2000:])
        calls = self.calls()
        self.assertIn(self.terminate(), calls[calls.index("runner agy") :])

    def test_no_restart_and_no_run_after_a_failed_end_of_the_backends(self):
        for how in ("error", "false"):
            self.log.write_text("", encoding="utf-8")
            proc = self.execute(RUNNERS="agy", NO_TERMINATE=how, RUN_SUFFIX=how)
            self.assertEqual(proc.returncode, 1, how)
            self.assertNotIn("mcp restart-postgres", self.calls())
            self.assertNotIn("runner agy", self.calls())

    def test_a_runner_gets_no_more_than_the_hold(self):
        self.assertEqual(self.execute(RUNNERS="agy", HOLD="300", HOLMES_TIMEOUT="600").returncode, 0)
        self.assertEqual(self.execute(RUNNERS="agy", HOLMES_TIMEOUT="100", RUN_SUFFIX="b").returncode, 0)
        first, second = map(int, (self.d / "limits").read_text(encoding="utf-8").split())
        self.assertTrue(200 < first <= 300, first)
        self.assertEqual(second, 100)

    def test_no_run_starts_with_little_of_the_hold_left(self):
        self.execute(RUNNERS="agy", HOLD="100")
        self.assertNotIn("runner agy", self.calls())
        self.assertEqual(self.rows()[0]["skipped"], "hold over before the run started")

    def test_runners_are_checked_before_the_scenario(self):
        home = self.d / "console"
        stub(home / ".local/share/claude/versions/2.1.356", """echo '{"authMethod": "console"}'\n""")
        for runner, env, breaks, part in (
            ("claude-code", {"NO_IMAGE": "1"}, None, "no image"),
            ("claude-code", {"CLAUDE_AUTH": "sub"}, None, "neither api nor subscription"),
            ("claude-code", {"CLAUDE_AUTH": "subscription", "HOME": str(self.d)}, None, "no Claude Code 2.1.356"),
            ("claude-code", {"CLAUDE_AUTH": "subscription", "HOME": str(home)}, None, "not on a claude.ai login"),
            ("agy", {}, AGY_VERSION_STUB + "echo https://accounts.example/login-url; exit 1\n", "agy does not list"),
            ("agy", {}, AGY_VERSION_STUB + "echo another-model\n", "agy does not list"),
            ("agy", {}, "echo 9.9.9\n", f"agy is 9.9.9, its large MCP results were measured on {AGY_VERSION}"),
            ("holmes", {}, None, "holmes version"),
        ):
            ok = '[ -z "${ANTHROPIC_API_KEY:-}" ] || exit 1\necho claude-haiku-5-5-medium\n'
            stub(self.bin / "agy", breaks or AGY_VERSION_STUB + ok)
            stub(self.bin / "holmes", "echo 0.49.0\n" if runner == "holmes" else "echo 0.50.0\n")
            proc = self.execute(RUNNERS=runner, **env)
            self.assertNotEqual(proc.returncode, 0, runner)
            self.assertIn(part, proc.stderr)
            self.assertNotIn("login-url", proc.stdout + proc.stderr)
            self.assertNotIn("execution l2-", proc.stderr)
            self.assertFalse((self.runs / "runs").exists())


class MatrixSh(Stubbed):
    def matrix(self, row, **env):
        stub(
            self.eval / "run.sh",
            f'echo "run $1 $2${{RUN_SUFFIX:+ $RUN_SUFFIX}}" >>{self.log}\nfor i in 1 2 3 4; do\n'
            f'  echo \'{json.dumps(row)}\' >>"$(dirname "$0")/results.jsonl"\n  [ $i -lt ${{N:-1}} ] || break\ndone\n',
        )
        env = {"SCENARIOS": "s", "REPEATS": "1", "ROUND": "r", "SPEND_BASELINE": "0"} | env
        return self.run_bash(self.eval / "matrix.sh", **env)

    BASE = {"scenario": "s", "repeat": 1, "round": "r", "execution": "e", "cost_usd": 0.01, "cost_source": "reported"}

    def test_invalid_rows_stop_it(self):
        proc = self.matrix(self.BASE | {"invalid": "x"}, N="3")
        self.assertEqual(proc.returncode, 1, proc.stdout)
        self.assertIn("3 of the runs", proc.stdout)

    def test_unknown_cost_stops_it_and_a_subscription_does_not(self):
        rows = [self.BASE | {"runner": "holmes-native"}]
        (self.eval / "results.jsonl").write_text(lines(*rows).replace('"r"', '"old"'), encoding="utf-8")
        proc = self.matrix(self.BASE | {"cost_usd": None, "cost_source": None})
        self.assertEqual(proc.returncode, 1, proc.stdout)
        self.assertIn("unknown cost", proc.stdout)
        (self.eval / "results.jsonl").write_text("", encoding="utf-8")
        proc = self.matrix(
            self.BASE | {"cost_usd": None, "cost_source": "subscription", "runner": "agy"}, RUNNERS="agy"
        )
        self.assertEqual(proc.returncode, 0, proc.stdout)

    def test_done_execution_must_hold_every_wanted_runner(self):
        (self.eval / "results.jsonl").write_text(lines(self.BASE), encoding="utf-8")
        proc = self.matrix(self.BASE)
        self.assertEqual(proc.returncode, 0, proc.stdout)
        self.assertIn("skipped", proc.stdout)
        proc = self.matrix(self.BASE, RUNNERS="holmes-native agy")
        self.assertEqual(proc.returncode, 1, proc.stdout)
        self.assertIn("agy: set a new ROUND", proc.stdout)
        self.assertEqual(self.calls(), [])

    def test_an_execution_without_a_restart_is_run_again(self):
        why = "the PostgreSQL MCP server did not restart"
        broken = [self.BASE | {"runner": "holmes-native"}, self.BASE | {"runner": "agy", "skipped": why}]
        (self.eval / "results.jsonl").write_text(lines(*broken), encoding="utf-8")
        proc = self.matrix(self.BASE | {"execution": "e2", "runner": "agy"}, RUNNERS="agy")
        self.assertEqual(proc.returncode, 0, proc.stdout)
        self.assertEqual(self.calls(), ["run s 1 retry1"])
        self.assertEqual(self.matrix(self.BASE, RUNNERS="agy").returncode, 0)
        self.assertEqual(self.calls(), ["run s 1 retry1"])

    def test_rows_of_the_broken_execution_do_not_stop_the_rerun(self):
        why = "the PostgreSQL MCP server did not restart"
        bad = self.BASE | {"runner": "holmes", "cost_usd": None, "cost_source": None, "invalid": "x"}
        (self.eval / "results.jsonl").write_text(
            lines(bad, bad, bad, self.BASE | {"runner": "agy", "skipped": why}), encoding="utf-8"
        )
        proc = self.matrix(self.BASE | {"execution": "e2", "runner": "agy"}, RUNNERS="agy")
        self.assertEqual(proc.returncode, 0, proc.stdout)

    def test_the_cost_of_invalid_rows_counts(self):
        (self.eval / "results.jsonl").write_text(
            lines(self.BASE | {"round": "old", "cost_usd": 30, "invalid": "x"}), encoding="utf-8"
        )
        proc = self.matrix(self.BASE)
        self.assertIn("spend 30.0000 USD plus estimate", proc.stdout)
        self.assertEqual(self.calls(), [])


class McpSh(Stubbed):
    def setUp(self):
        super().setUp()
        stub(
            self.bin / "docker",
            f'echo "docker $*" >>{self.log}\ncase "$1 $*" in\n'
            '  "create "*obenhub-eval-mcp-logs*) [ "${FAIL:-}" != create ] || exit 1 ;;\n'
            f'  start\\ *) touch {self.d}/started; case "${{FAIL:-}}" in signal | twice) kill -TERM $PPID ;; esac ;;\n'
            f'  rm\\ *) [ "${{FAIL:-}}" != twice ] || [ ! -e {self.d}/started ] || kill -TERM $PPID ;;\n'
            "  inspect\\ *) case $2 in obenhub-eval-*) exit 1 ;; esac ;;\n"
            "  port\\ *) case $2 in *metrics) p=18501 ;; *logs) p=18502 ;; *) p=18503 ;; esac\n"
            '    echo "8080/tcp -> ${BIND:-127.0.0.1}:$p" ;;\nesac\n',
        )
        stub(self.bin / "python3", f"echo ready >>{self.log}\nexit ${{NOT_READY:-0}}\n")
        stub(self.bin / "sleep", "exit 0\n")

    def mcp(self, *args, **env):
        return self.run_bash(self.eval / "mcp.sh", *args, **env)

    def removed_after_create(self):
        calls = self.calls()
        last = max(i for i, c in enumerate(calls) if c.startswith("docker create "))
        after = calls[last:]
        self.assertIn("docker network rm obenhub-eval-net", after)
        for name in ("metrics", "logs", "postgres"):
            self.assertIn(f"docker rm -f obenhub-eval-mcp-{name}", after)
        self.assertFalse((self.runs / "mcp-pgpass").exists())

    def test_published_on_localhost_only(self):
        proc = self.mcp("up")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        published = re.findall(r" -p (\S+)", "\n".join(self.calls()))
        self.assertEqual(published, [f"127.0.0.1:{p}:8080" for p in (18501, 18502, 18503)])
        self.assertTrue((self.runs / "mcp-pgpass").exists())
        self.assertNotEqual(self.mcp("check", BIND="0.0.0.0").returncode, 0)

    def test_restart_restarts_postgres_and_waits_for_it(self):
        self.assertEqual(self.mcp("restart-postgres").returncode, 0)
        self.assertEqual(self.calls()[:2], ["docker restart obenhub-eval-mcp-postgres", "ready"])
        self.assertNotEqual(self.mcp("restart-postgres", NOT_READY="1").returncode, 0)

    def test_failure_or_signal_takes_everything_down(self):
        for env in ({"FAIL": "create"}, {"FAIL": "signal"}, {"FAIL": "twice"}, {"NOT_READY": "1"}):
            self.log.write_text("", encoding="utf-8")
            (self.d / "started").unlink(missing_ok=True)
            proc = self.mcp("up", **env)
            self.assertNotEqual(proc.returncode, 0, env)
            self.removed_after_create()


FAKE_AGY = """
import json, os, subprocess, sys
from pathlib import Path

d, conv = Path(sys.argv[1]), "00000000-0000-4000-8000-000000000001"
saved = Path(os.environ["HOME"], ".gemini/antigravity-cli/brain", conv, ".system_generated/steps/2/output.txt")
saved.parent.mkdir(parents=True, exist_ok=True)
saved.write_text("the whole result\\n")
hooks = json.loads(Path(".agents/hooks.json").read_text())["obenhub-gate"]
args = {"ServerName": "logs", "ToolName": "query"}
call = {"name": "call_mcp_tool", "args": args}

def run(event, payload):
    command = hooks[event][0]["hooks"][0]["command"]
    out = subprocess.run(["bash", "-c", command], input=json.dumps(payload), capture_output=True, text=True, check=True)
    return json.loads(out.stdout)

run("PreToolUse", {"toolCall": call})
seen = {"post_matcher": hooks["PostToolUse"][0]["matcher"], "replaced": None}
if not (d / "no-post-hook").exists():
    pointer = "The output was large and was saved to: file://" + str(saved)
    seen["replaced"] = run(
        "PostToolUse", {"toolCall": call, "result": pointer, "error": "", "conversationId": conv, "stepIdx": 2}
    )
(d / "seen.json").write_text(json.dumps(seen))
step = {"step_index": 2, "step_type": "tool", "tool_name": "call_mcp_tool", "state": "DONE"}
step["tool_info"] = {"name": "call_mcp_tool", "parameters": args}
for event in (
    {"event": "init"},
    {"event": "step_update", "step_update": step},
    {"event": "result", "result": {"status": "SUCCESS", "response": "answer"}},
):
    print(json.dumps(event))
"""


CHECK_AGY = """
import json, os, re, subprocess, sys, urllib.request
from pathlib import Path

mode, conv = sys.argv[1], "00000000-0000-4000-8000-000000000001"
url = json.loads(Path(".agents/mcp_config.json").read_text())["mcpServers"]["toy"]["serverUrl"]
hooks = json.loads(Path(".agents/hooks.json").read_text())["obenhub-gate"]

def run(event, payload):
    command = hooks[event][0]["hooks"][0]["command"]
    out = subprocess.run(["bash", "-c", command], input=json.dumps(payload), capture_output=True, text=True, check=True)
    return json.loads(out.stdout)

def emit(event):
    print(json.dumps(event))

emit({"event": "init"})
seen = ""
for index, tool in ((2, "rows"), (3, "fail")):
    body = {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": tool}}
    with urllib.request.urlopen(urllib.request.Request(url, json.dumps(body).encode()), timeout=20) as reply:
        text = json.loads(reply.read())["result"]["content"][0]["text"]
    args = {"ServerName": "toy", "ToolName": tool}
    call = {"name": "call_mcp_tool", "args": args}
    run("PreToolUse", {"toolCall": call})
    payload = {"toolCall": call, "conversationId": conv, "stepIdx": index, "result": "", "error": ""}
    info = {"name": "call_mcp_tool", "parameters": args}
    step = {"step_index": index, "step_type": "tool", "tool_name": "call_mcp_tool", "state": "DONE", "tool_info": info}
    if tool == "rows":
        saved = Path(os.environ["HOME"], ".gemini/antigravity-cli/brain", conv, ".system_generated/steps", str(index))
        saved.mkdir(parents=True, exist_ok=True)
        (saved / "output.txt").write_text(text)
        pointer = "The output was large and was saved to: file://" + str(saved / "output.txt")
        payload["result"] = pointer
        replaced = run("PostToolUse", payload).get("overwriteResult", pointer)
        limit = {"delivers": 49152, "ignores": 0, "cuts-at-40k": 40960, "never-cuts": None}[mode]
        seen = pointer if mode == "ignores" else replaced[:limit]
    else:
        payload["error"] = text
        step["state"] = "ERROR"
        info["output"], info["error"] = text, {"type": "TOOL_ERROR", "message": text}
        run("PostToolUse", payload)
    emit({"event": "step_update", "step_update": step})
words = " ".join(re.findall("MARKER-[0-9a-f]+", seen)) or "NOT SHOWN"
emit({"event": "result", "result": {"status": "SUCCESS", "response": words}})
"""


class Runners(Stubbed):
    def runner(self, name, limit="60", **env):
        prompt = self.d / "prompt.txt"
        prompt.write_text("why\n", encoding="utf-8")
        return self.run_bash(
            self.eval / "runners" / name, "claude-sonnet-5-5", "medium", prompt, self.d / "out", limit, "5", **env
        )

    def test_claude_has_no_built_in_tools_and_asks_nobody(self):
        stub(self.bin / "docker", f'[ "$1" != run ] || printf "%s\\n" "$@" >{self.log}\n')
        self.runner("claude-code")
        argv = self.calls()
        self.assertEqual(argv[argv.index("--tools") + 1], "")
        self.assertEqual(argv[argv.index("--permission-mode") + 1], "dontAsk")
        self.assertEqual(argv[argv.index("--permission-prompts") + 1], "none")

    def judge(self, events, *args, auth="claude.ai", code=0, **env):
        stub(
            self.d / "home/.local/share/claude/versions/2.1.356",
            f'case "$1" in auth) echo \'{{"authMethod":"{auth}"}}\'; exit ;; esac\n'
            f'printf "%s\\n" "$@" >{self.d}/argv\nenv >{self.d}/env\ncat >{self.d}/prompt\ncat {self.d}/events\nexit {code}\n',
        )
        (self.d / "events").write_text("\n".join(json.dumps(e) for e in events), encoding="utf-8")
        key, answer = self.d / "key.yaml", self.d / "answer"
        key.write_text(
            'root_cause: "R"\nfacts:\n  - id: a\n    text: "A"\n  - id: b\n    text: "B"\n', encoding="utf-8"
        )
        answer.write_text("the answer", encoding="utf-8")
        environ = {"HOME": str(self.d / "home"), "PATH": os.environ["PATH"], "ANTHROPIC_API_KEY": "stub"}
        return subprocess.run(
            [sys.executable, "-I", str(HERE / "judge.py"), *(args or (str(key), str(answer)))],
            env=environ | {"JUDGE_AUTH": "subscription"} | env,
            capture_output=True,
            text=True,
        )

    def test_judge_on_the_subscription(self):
        init = {"type": "system", "subtype": "init", "apiKeySource": "none", "tools": []}
        usage = {"claude-opus-5-5": {"inputTokens": 5, "outputTokens": 7}}
        result = {
            "type": "result",
            "subtype": "success",
            "is_error": False,
            "result": reply(GOOD),
            "total_cost_usd": 0.02,
        }
        result["modelUsage"] = usage
        proc = self.judge([init, result])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        got = json.loads(proc.stdout)
        self.assertEqual((got["score"], got["judge_cost_usd"], got["judge_cost_source"]), (0.5, None, "subscription"))
        self.assertEqual((got["judge_input_tokens"], got["judge_output_tokens"]), (5, 7))
        self.assertIn("the answer", (self.d / "prompt").read_text(encoding="utf-8"))
        self.assertNotIn("ANTHROPIC", (self.d / "env").read_text(encoding="utf-8"))
        # charged all the same, also in a run that broke off: no verdict, and the cost is reported
        overage = {"type": "rate_limit_event", "rate_limit_info": {"isUsingOverage": True}}
        broken = result | {"result": "no json", "is_error": True}
        key = init | {"apiKeySource": "x"}
        for events, usd in (([key, result], 0.02), ([init, overage, broken], 0.02), ([init, overage], None)):
            proc = self.judge(events)
            got = json.loads(proc.stdout)
            self.assertEqual((proc.returncode, got["judge_cost_usd"], got["judge_cost_source"]), (2, usd, "charged"))
            self.assertNotIn("facts", got)
        got = json.loads(self.judge([init, overage, broken], code=1).stdout)
        self.assertEqual((got["judge_cost_usd"], got["judge_cost_source"]), (0.02, "charged"))
        # no verdict from a run that failed, whatever it wrote
        self.assertEqual(self.judge([init, result], code=1).returncode, 2)
        both = result | {"modelUsage": usage | {"claude-sonnet-5-5": {}}}
        self.assertEqual(self.judge([init, both]).returncode, 2)
        # no verdict: another model, an error result, no result event, another login
        other = result | {"modelUsage": {"claude-sonnet-5-5": {}}}
        self.assertEqual(self.judge([init, other]).returncode, 2)
        self.assertEqual(self.judge([init, result | {"is_error": True}]).returncode, 2)
        self.assertEqual(self.judge([init]).returncode, 2)
        (self.d / "argv").unlink()
        self.assertEqual(self.judge([init, result], auth="console").returncode, 2)
        self.assertFalse((self.d / "argv").exists())

    def test_judge_check(self):
        self.assertEqual(self.judge([], "--check").returncode, 0)
        self.assertFalse((self.d / "argv").exists())
        self.assertEqual(self.judge([], "--check", auth="console").returncode, 2)
        self.assertEqual(self.judge([], "--check", JUDGE_AUTH="sub").returncode, 2)
        self.assertEqual(self.judge([], "--check", JUDGE_AUTH="api").returncode, 0)
        self.assertEqual(self.judge([], "--check", JUDGE_AUTH="api", ANTHROPIC_API_KEY="").returncode, 2)
        # empty means api
        self.assertEqual(self.judge([], "--check", JUDGE_AUTH="").returncode, 0)
        self.assertEqual(self.judge([], "--check", JUDGE_AUTH="", ANTHROPIC_API_KEY="").returncode, 2)

    def test_judge_on_the_api_reports_a_computed_cost(self):
        self.judge([], "--check")  # writes the key and the answer
        resp = {
            "content": [{"type": "text", "text": reply(GOOD)}],
            "usage": {"input_tokens": 1000, "output_tokens": 100},
        }
        out = io.StringIO()
        with (
            mock.patch.object(judge, "call", return_value=resp),
            mock.patch.dict(os.environ, {"ANTHROPIC_API_KEY": "stub", "JUDGE_AUTH": ""}),
            mock.patch.object(sys, "argv", ["judge.py", str(self.d / "key.yaml"), str(self.d / "answer")]),
            contextlib.redirect_stdout(out),
        ):
            judge.main()
        got = json.loads(out.getvalue())
        self.assertEqual((got["judge_cost_usd"], got["judge_cost_source"]), (0.006, "computed"))

    def test_claude_on_the_subscription(self):
        bin_ = self.d / "home/.local/share/claude/versions/2.1.356"
        stub(
            bin_,
            'case "$1" in auth) echo "{\\"authMethod\\":\\"${AUTH:-claude.ai}\\"}"; exit ;; esac\n'
            f'printf "%s\\n" "$@" >{self.d}/argv\nenv >{self.d}/env\npwd >{self.d}/cwd\n'
            f'while [ "$1" != --mcp-config ]; do shift; done; cp "$2" {self.d}/mcp.json\ncat {HERE}/testdata/claude.jsonl\n',
        )
        stub(self.bin / "docker", f"echo docker >>{self.log}\n")
        env = {"HOME": str(self.d / "home"), "CLAUDE_AUTH": "subscription", "ANTHROPIC_BASE_URL": "http://x.invalid"}
        env["OP_SERVICE_ACCOUNT_TOKEN"] = "stub"
        self.runner("claude-code", **env)
        self.assertEqual(self.calls(), [])
        environment = (self.d / "env").read_text(encoding="utf-8")
        self.assertNotIn("ANTHROPIC", environment)
        self.assertNotIn("OP_SERVICE", environment)
        for name in ("CLAUDE_CODE_DISABLE_CLAUDE_MDS=1", "CLAUDE_CODE_DISABLE_AUTO_MEMORY=1"):
            self.assertIn(name, environment)
        self.assertTrue((self.d / "cwd").read_text(encoding="utf-8").strip().endswith("/cwd"))
        servers = json.loads((self.d / "mcp.json").read_text(encoding="utf-8"))["mcpServers"]
        self.assertTrue(all(s["url"].startswith("http://127.0.0.1:") for s in servers.values()), servers)
        row_ = json.loads((self.d / "out.run.json").read_text(encoding="utf-8"))
        got = (row_["cost_usd"], row_["cost_source"], row_["list_cost_usd"], row_["invalid"])
        self.assertEqual(got, (None, "subscription", 0.0123, None))
        subscription = (self.d / "argv").read_text(encoding="utf-8").splitlines()
        # the same options as in the container
        stub(self.bin / "docker", f'[ "$1" != run ] || printf "%s\\n" "$@" >{self.log}\n')
        self.runner("claude-code")
        api = self.calls()
        at = api.index("-p")
        self.assertEqual(api[at:-1], subscription[:-1])
        # another kind of login: no run (the stub reads AUTH from its own file, env -i keeps nothing)
        text = bin_.read_text(encoding="utf-8")
        bin_.write_text(text.replace("${AUTH:-claude.ai}", "console"), encoding="utf-8")
        (self.d / "argv").unlink()
        self.assertEqual(self.runner("claude-code", **env).returncode, 69)
        self.assertFalse((self.d / "argv").exists())
        # a run that hangs is ended at the limit
        bin_.write_text(text.split("printf", 1)[0] + "exec sleep 30\n", encoding="utf-8")
        self.assertEqual(self.runner("claude-code", limit="1", **env).returncode, 124)
        bin_.unlink()
        self.assertEqual(self.runner("claude-code", **env).returncode, 69)

    def test_agy_denies_commands_and_has_no_default_components(self):
        stub(
            self.bin / "agy",
            '[ "$1" != --version ] || { echo 1.6.2; exit; }\n'
            f"cp .agents/agents/obenhub-eval.md {self.d}/agent.md\n"
            f'while [ $# -gt 0 ]; do [ "$1" != --settings ] || cp "$2" {self.d}/settings.json; shift; done\n',
        )
        (self.eval / "mcp/check.py").write_text("print('tools')\n", encoding="utf-8")
        self.runner("agy")
        deny = json.loads((self.d / "settings.json").read_text(encoding="utf-8"))["permissions"]["deny"]
        for rule in ("command(*)", "unsandboxed(*)", "read_file(*)", "write_file(*)", "read_url(*)", "execute_url(*)"):
            self.assertIn(rule, deny)
        agent = (self.d / "agent.md").read_text(encoding="utf-8")
        self.assertIn("\nexcludeDefaultComponents: true\n", agent)
        self.assertIn("\ncommandExecutionPolicy: off\n", agent)

    def test_agy_hooks_as_generated_up_to_the_run_row(self):
        # a stub agy does what agy does with a large result: it runs the hooks the runner wrote and prints no output
        fake = self.d / "fake_agy.py"
        fake.write_text(FAKE_AGY, encoding="utf-8")
        stub(self.bin / "agy", AGY_VERSION_STUB + f"exec python3 -I {fake} {self.d}\n")
        (self.eval / "mcp/check.py").write_text("print('tools')\n", encoding="utf-8")
        proc = self.runner("agy")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        got = json.loads((self.d / "seen.json").read_text(encoding="utf-8"))
        self.assertEqual(got["post_matcher"], "call_mcp_tool")
        self.assertEqual(got["replaced"], {"overwriteResult": "the whole result\n"})
        row_ = json.loads((self.d / "out.run.json").read_text(encoding="utf-8"))
        self.assertEqual((row_["invalid"], row_["results_saved"], row_["results_withheld"]), (None, 1, 0))
        stub(self.bin / "agy", f'[ "$1" != --version ] || {{ echo 9.9.9; exit; }}\nexec python3 -I {fake} {self.d}\n')
        self.runner("agy")
        row_ = json.loads((self.d / "out.run.json").read_text(encoding="utf-8"))
        self.assertIn("agy 9.9.9, large MCP results were measured on", row_["invalid"])
        stub(self.bin / "agy", AGY_VERSION_STUB + f"exec python3 -I {fake} {self.d}\n")
        # a log left over from an earlier run of the same prefix does not vouch for this one
        (self.d / "no-post-hook").write_text("", encoding="utf-8")
        self.runner("agy")
        row_ = json.loads((self.d / "out.run.json").read_text(encoding="utf-8"))
        self.assertIn("did not reach the model", row_["invalid"])

    def check_with(self, mode, size="", version=AGY_VERSION):
        """agy-check.sh, the toy server and the runner, with a stub for agy: `mode` is what it does with a large result."""
        fake = self.d / "check_agy.py"
        fake.write_text(CHECK_AGY, encoding="utf-8")
        stub(self.bin / "agy", f'[ "$1" != --version ] || {{ echo {version}; exit; }}\nexec python3 -I {fake} {mode}\n')
        return self.run_bash(self.eval / "agy-check.sh", self.d / f"check-{mode}-{size}", BYTES=size)

    def test_agy_check_passes_on_an_agy_that_delivers_also_a_new_release(self):
        proc = self.check_with("delivers", version="9.9.9")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        for part in ("46000 bytes passed", "60000 bytes passed", "passed on agy 9.9.9"):
            self.assertIn(part, proc.stdout)
        # just under 48 KiB is whole, just over is cut
        for size in ("49152", "49156"):
            proc = self.check_with("delivers", size)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)

    def test_agy_check_fails_when_agy_does_not_deliver(self):
        for mode, size, part in (
            ("ignores", "46000", "did not get the start"),
            ("ignores", "60000", "did not get the start"),
            ("cuts-at-40k", "46000", "did not get the end"),
            ("cuts-at-40k", "", "did not get the end"),
            ("never-cuts", "60000", "no longer cuts there"),
        ):
            proc = self.check_with(mode, size)
            self.assertEqual(proc.returncode, 1, (mode, size, proc.stdout, proc.stderr))
            self.assertIn(part, proc.stderr, (mode, size))

    def test_holmes_does_not_get_the_database_url(self):
        stub(self.bin / "holmes", f'[ "$1" != version ] || {{ echo 0.50.0; exit; }}\nenv >{self.d}/env\n')
        self.runner("holmes", POSTGRES_URL="postgresql://u:p@h/db")
        self.assertNotIn("POSTGRES_URL", (self.d / "env").read_text(encoding="utf-8"))


class Configuration(unittest.TestCase):
    def test_holmes_mcp_offers_the_allowlist_and_no_toolset(self):
        text = (HERE / "holmes-mcp.yaml").read_text(encoding="utf-8")
        servers, toolsets = text.split("\ntoolsets:\n")
        offered = {}
        for block in re.split(r"\n  (?=\w+:\n)", servers.split("mcp_servers:")[1])[1:]:
            name = block.split(":")[0]
            offered[name] = re.findall(r"\n      - (\w+)", block.split("allowed_tools:")[1])
        self.assertEqual(
            {s: sorted(t) for s, t in offered.items()},
            {
                s: sorted(v["tools"])
                for s, v in json.loads((HERE / "mcp/allowlist.json").read_text(encoding="utf-8")).items()
            },
        )
        entries = dict(re.findall(r"^  (\S+):\n    enabled: (\w+)$", toolsets, re.M))
        self.assertEqual(entries["bash"], "false")
        self.assertEqual(set(entries.values()), {"false"})

    def test_password_file_value_is_masked(self):
        with tempfile.TemporaryDirectory() as d:
            secret = "pw" + "1" * 16
            Path(d, "pass").write_text(secret + "\n", encoding="utf-8")
            self.assertEqual(runlog.secrets_of({"DB_PASS_FILE": f"{d}/pass"}), [secret])

    def test_role_password_is_not_tracked(self):
        text = (HERE.parent / "README.md").read_text(encoding="utf-8")
        self.assertLess(
            text.index("SET pg_stat_statements.track_utility = off;"), text.index("CREATE ROLE obenhub_agent")
        )


if __name__ == "__main__":
    unittest.main()
