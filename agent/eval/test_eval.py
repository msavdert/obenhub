#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Tests of what agent/eval keeps: the verdicts of evidence.py, its queries against the answer keys, and the answer
keys against the scenario scripts they describe. No network, no lab, no model. Run: python3 -I agent/eval/test_eval.py"""

import importlib.util
import io
import json
import re
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
SCENARIOS = HERE.parent.parent / "lab" / "slice1" / "scenarios"
HARD = ("double-wal", "pool-lock", "dropped-index", "planned-import", "permission-revoked")
# scenarios no skill of obenhub-sre was written from; asked as the hard ones are, because they have facts about what to do
HELD_OUT = ("pgbouncer-queueing", "wal-spike", "physical-slot-inactive")

spec = importlib.util.spec_from_file_location("evidence", HERE / "evidence.py")
evidence = importlib.util.module_from_spec(spec)
spec.loader.exec_module(evidence)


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


def load_key(path):
    """An answer key: the top-level scalars and the facts. A line of any other shape fails: obenhub-sre's judge reads
    the same subset of YAML."""
    key = {"facts": []}
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line.strip() or line.lstrip().startswith("#") or line.strip() == "facts:":
            continue
        if m := re.match(r"^(scenario|root_cause|page|question):\s*(.+)$", line):
            key[m[1]] = m[2].strip().strip("\"'")
        elif m := re.match(r"^\s+- id:\s*(.+)$", line):
            key["facts"].append({"id": m[1].strip()})
        elif (m := re.match(r"^\s+(text|source):\s*(.+)$", line)) and key["facts"]:
            key["facts"][-1][m[1]] = m[2].strip().strip("\"'")
        else:
            raise ValueError(f"{path.name}: cannot read line: {line}")
    return key


def expect_of(name):
    """The "Alert:instance" entries of the EXPECT line of a scenario script, in scenarios/ or scenarios/hard/."""
    script = next(p for p in (SCENARIOS / f"{name}.sh", SCENARIOS / "hard" / f"{name}.sh") if p.is_file())
    line = next(x for x in script.read_text(encoding="utf-8").splitlines() if x.startswith("EXPECT="))
    return re.findall(r'"([^"]+)"', line)


class AnswerKeys(unittest.TestCase):
    def key(self, name):
        return load_key(HERE / "answers" / f"{name}.yaml")

    def test_every_key_names_its_scenario_and_has_facts(self):
        for path in sorted((HERE / "answers").glob("*.yaml")):
            key = load_key(path)
            self.assertEqual(key["scenario"], path.stem)
            self.assertTrue(key.get("root_cause"), path.stem)
            self.assertTrue(key["facts"] and all("text" in f for f in key["facts"]), path.stem)

    def test_the_hard_keys_match_their_scripts(self):
        for name in HARD:
            key, expect = self.key(name), expect_of(name)
            self.assertLessEqual(len(key["facts"]), 4, name)
            self.assertTrue(all(f.get("source") for f in key["facts"]), name)
            # `page` names the alerts shown to the agent; without it all of them are shown
            page = [x.strip() for x in key.get("page", "").split(",") if x.strip()]
            self.assertTrue(page or "page" not in key, f"{name}: page names no alert")
            self.assertLessEqual(set(page), {e.split(":")[0] for e in expect}, name)
            shown = [e for e in expect if not page or e.split(":")[0] in page]
            if name == "pool-lock":
                self.assertEqual(shown, ["PgbouncerClientsWaiting:pgbouncer", "PgbouncerPoolSaturated:pgbouncer"])
            else:
                self.assertEqual(shown, expect, name)

    def test_one_wording_for_the_hard_questions(self):
        rest = (
            "Investigate with the tools you have. Name the cause or causes, with the evidence you used, "
            "and say what should be done, if anything. Be brief."
        )
        for name in HARD + HELD_OUT:
            first = "These alerts are firing in a PostgreSQL environment (JSON below)."
            self.assertEqual(self.key(name)["question"], f"{first} {rest}", name)

    def test_the_held_out_keys_match_their_scripts(self):
        for name, made in (
            ("pgbouncer-queueing", ("CLIENTS=${CLIENTS:-15}", "pg_sleep(0.1)")),
            ("wal-spike", ("JOB=slice1-wal-job", "TABLE=obenhub_wal_scratch")),
            ("physical-slot-inactive", ("SLOT=obenhub_spare",)),
        ):
            key, script = self.key(name), (SCENARIOS / f"{name}.sh").read_text(encoding="utf-8")
            self.assertLessEqual(len(key["facts"]), 4, name)
            self.assertTrue(all(f.get("source") for f in key["facts"]), name)
            self.assertNotIn("page", key)
            words = " ".join(f["text"] for f in key["facts"])
            for line in made:
                self.assertIn(line, script, name)
                word = line.split(":-")[-1].rstrip("}") if ":-" in line else line.split("=")[-1]
                self.assertIn(word, words, name)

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
