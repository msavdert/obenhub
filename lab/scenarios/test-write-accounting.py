#!/usr/bin/env python3
"""Unit tests of lab/scenarios/write-accounting.py (roadmap F9): synthetic
attempt logs in, the client_writes fields out. No cluster, no network.

WA_MODULE names the file to test (default: write-accounting.py next to this
one); test-write-accounting-mutations.py runs this file against mutated copies.
Run with `mise run lab:write-accounting-test` (part of `mise run check`).
"""

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
MODULE = os.environ.get("WA_MODULE", os.path.join(HERE, "write-accounting.py"))
_spec = importlib.util.spec_from_file_location("write_accounting", MODULE)
wa = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(wa)

T0 = 1_000_000.0
INTERVAL = 0.5


class Log:
    """A serial writer: attempt after attempt, each followed by a pause."""

    def __init__(self, t=T0):
        self.t = t
        self.next_id = 1
        self.attempts = []
        self.acked = []

    def ok(self, n, dur=0.05, pause=0.2):
        for _ in range(n):
            self._one("ok", dur, pause)

    def err(self, n, dur=0.1, pause=0.3):
        for _ in range(n):
            self._one("err", dur, pause)

    def _one(self, status, dur, pause):
        start, end, ident = self.t, self.t + dur, self.next_id
        self.next_id += 1
        self.attempts.append((start, end, ident, status))
        if status == "ok":
            self.acked.append((end, ident))
        self.t = end + pause

    def failed_ids(self):
        return [a[2] for a in self.attempts if a[3] == "err"]

    def analyse(self, fault, table_ids=None, interval=INTERVAL, end=None):
        # end: the writer is stopped right after its last attempt, unless given
        end = self.attempts[-1][1] if end is None else end
        return wa.analyse(self.attempts, self.acked, fault, end, interval, table_ids)


def outage(pre_s=30, err_n=20, post_s=10):
    """healthy, then err_n failed attempts, then healthy; returns (log, fault)."""
    log = Log()
    log.ok(int(pre_s / 0.25))
    fault = log.t - 0.1  # the fault lands inside the pause after the last ok
    log.err(err_n)
    log.ok(int(post_s / 0.25))
    return log, fault


class Analysis(unittest.TestCase):
    def test_clean_outage(self):
        log, fault = outage()
        r = log.analyse(fault)
        self.assertEqual(r["outage_episodes"], 1)
        self.assertTrue(r["writes_resumed"])
        self.assertTrue(r["methods_agree"])
        # 20 failed attempts of 0.4 s each: first error to first later success
        self.assertAlmostEqual(r["outage_seconds_errors"], 20 * 0.4 + 0.05, places=2)
        self.assertAlmostEqual(r["outage_seconds_gap"], r["outage_seconds_errors"] + 0.2, places=2)
        # one episode: the longest episode is the first one
        self.assertEqual(r["outage_seconds_errors_longest_episode"], r["outage_seconds_errors"])
        self.assertEqual(r["failed_after_fault"], 20)
        self.assertEqual(r["failed"], 20)
        self.assertEqual(r["attempts"], r["acknowledged"] + r["failed"])
        self.assertEqual(r["sampling_interval_seconds"], INTERVAL)
        self.assertNotIn("stopped_by_us", r)
        # the first acknowledged write after the gap closes it
        first_ok_after = min(a[1] for a in log.attempts if a[3] == "ok" and a[0] > fault)
        self.assertAlmostEqual(r["first_client_commit_epoch"], first_ok_after, places=6)
        self.assertTrue(r["first_client_commit_time"].endswith("Z"))
        self.assertAlmostEqual(
            r["first_client_error_epoch"], log.attempts[[a[3] for a in log.attempts].index("err")][0], places=6
        )

    def test_no_error_at_all(self):
        log = Log()
        log.ok(200)
        r = log.analyse(T0 + 25)
        self.assertEqual(r["failed_after_fault"], 0)
        self.assertEqual(r["outage_episodes"], 0)
        self.assertIsNone(r["outage_seconds_errors"])
        self.assertIsNone(r["outage_seconds_errors_longest_episode"])
        self.assertIsNone(r["methods_agree"])
        self.assertIsNone(r["writes_resumed"])
        self.assertIsNotNone(r["outage_seconds_gap"])
        self.assertEqual(r["committed_unacknowledged"], None)
        # the longest gap is the normal spacing: no outage, so no write closes one
        self.assertLessEqual(r["outage_seconds_gap"], INTERVAL)
        self.assertIsNone(r["first_client_commit_epoch"])
        self.assertIsNone(r["first_client_commit_time"])
        # a pause longer than the interval without an error is an outage seen
        slow = Log()
        slow.ok(100)
        fault = slow.t - 0.1
        slow.ok(1, dur=3.0)
        closing = slow.acked[-1][0]
        slow.ok(40)
        r = slow.analyse(fault)
        self.assertIsNone(r["methods_agree"])
        self.assertAlmostEqual(r["first_client_commit_epoch"], closing, places=6)

    def test_last_ack_before_the_fault_anchors_the_gap(self):
        # also when that write is more than 5 s before the fault
        log = Log()
        log.ok(100)
        last_ack = log.acked[-1][0]
        log.err(30)  # 12 s
        fault = log.t - 2
        log.ok(40)
        closing = log.acked[100][0]
        self.assertGreater(fault - 5, last_ack)
        r = log.analyse(fault)
        self.assertAlmostEqual(r["outage_seconds_gap"], closing - last_ack, places=2)
        self.assertAlmostEqual(r["first_client_commit_epoch"], closing, places=6)

    def test_stall_that_ended_before_the_fault_is_not_the_outage(self):
        # a 4 s insert that returned 1 s before the fault, then a shorter real outage
        log = Log()
        log.ok(100)
        log.ok(1, dur=4.0)
        log.ok(4)
        last_ack = log.acked[-1][0]
        fault = log.t - 0.1
        log.err(5)
        log.ok(40)
        closing = log.acked[105][0]
        r = log.analyse(fault)
        self.assertAlmostEqual(r["outage_seconds_gap"], closing - last_ack, places=2)
        self.assertAlmostEqual(r["first_client_commit_epoch"], closing, places=6)
        self.assertTrue(r["methods_agree"])

    def test_attempt_in_flight_at_the_fault(self):
        # starts before the fault, ends after it with an error: the first failed
        # attempt since the fault, and the outage starts where it starts
        log = Log()
        log.ok(100)
        log.err(1, dur=4.0)
        start, end, ident, _ = log.attempts[-1]
        fault = start + 1.0
        self.assertTrue(start < fault < end)
        log.ok(40)
        r = log.analyse(fault, {ident})
        self.assertEqual(r["failed_after_fault"], 1)
        self.assertEqual(r["outage_episodes"], 1)
        self.assertAlmostEqual(r["first_client_error_epoch"], start, places=6)
        self.assertAlmostEqual(r["outage_seconds_errors"], 4.0 + 0.3 + 0.05, places=2)
        self.assertTrue(r["methods_agree"])
        self.assertEqual(r["committed_unacknowledged_ids_first_200"], [ident])

    def test_errors_longer_than_the_gap_disagree(self):
        # an acknowledged write without an attempt line in the middle of the error
        # run splits the gap, not the error measure: errors exceed the gap
        log = Log()
        log.ok(100)
        fault = log.t - 0.1
        log.err(20)
        log.acked.append((log.attempts[110][0], 9999))
        log.ok(40)
        r = log.analyse(fault)
        self.assertGreater(r["outage_seconds_errors"], r["outage_seconds_gap"] + INTERVAL)
        self.assertEqual(r["outage_seconds_errors_longest_episode"], r["outage_seconds_errors"])
        self.assertFalse(r["methods_agree"])

    def test_boundary_of_the_agreement(self):
        # binary fractions, so the difference of the two measures is exact: the
        # pause between the last acknowledged write and the first failed attempt
        for pause, want in ((INTERVAL, True), (INTERVAL + 1 / 64, False)):
            log = Log()
            log.ok(99, dur=0.0625, pause=0.1875)
            log.ok(1, dur=0.0625, pause=pause)
            fault = log.t
            log.err(20, dur=0.125, pause=0.25)
            log.ok(40, dur=0.0625, pause=0.1875)
            r = log.analyse(fault)
            self.assertAlmostEqual(r["outage_seconds_gap"] - r["outage_seconds_errors"], pause, places=2)
            self.assertIs(r["methods_agree"], want, pause)

    def test_writer_dies_silently_after_the_fault(self):
        # no error is logged, so the two methods cannot disagree: only END shows it
        log = Log()
        log.ok(100)
        fault = log.t - 0.1
        log.ok(4)
        last = log.attempts[-1][1]
        with self.assertRaises(wa.BadLog):
            log.analyse(fault, end=last + 15.5)
        # within the bound (an attempt in flight, not logged) END closes the gap
        r = log.analyse(fault, end=last + 8.5)
        self.assertAlmostEqual(r["outage_seconds_gap"], 8.5, places=3)
        self.assertIsNone(r["first_client_commit_epoch"])
        # the bound must hold the longest attempt: 8 s timeout plus the pauses
        self.assertGreater(wa.MAX_SILENCE, 9)
        # k8s takes END just before it reads the log: the last attempt may end later
        r = log.analyse(fault, end=last - 0.2)
        self.assertLess(r["outage_seconds_gap"], 1)

    def test_failed_but_committed(self):
        log, fault = outage(err_n=10)
        failed = log.failed_ids()
        # ids on the new primary: every acknowledged row, two of the failed
        # ones (committed, never acknowledged) and a failed id from before the
        # fault that must not count
        pre = Log()
        pre.ok(40)
        pre.err(1)
        pre.ok(40)
        fault2 = pre.t - 0.1
        pre.err(5)
        pre.ok(40)
        ids = {a[2] for a in pre.attempts if a[3] == "ok"}
        post_failed = [a[2] for a in pre.attempts if a[3] == "err" and a[1] >= fault2]
        before_failed = [a[2] for a in pre.attempts if a[3] == "err" and a[1] < fault2]
        self.assertEqual(len(before_failed), 1)
        r = pre.analyse(fault2, ids | {post_failed[1], post_failed[3]} | set(before_failed))
        self.assertEqual(r["committed_unacknowledged"], 2)
        self.assertEqual(r["committed_unacknowledged_ids_first_200"], sorted([post_failed[1], post_failed[3]]))
        r = pre.analyse(fault2, ids)
        self.assertEqual(r["committed_unacknowledged"], 0)
        self.assertEqual(r["committed_unacknowledged_ids_first_200"], [])
        # table not read: recorded as unknown, not zero
        self.assertIsNone(pre.analyse(fault2)["committed_unacknowledged"])
        # first 200 ids only
        big, bfault = outage(err_n=250)
        r = big.analyse(bfault, set(big.failed_ids()))
        self.assertEqual(r["committed_unacknowledged"], 250)
        self.assertEqual(len(r["committed_unacknowledged_ids_first_200"]), 200)
        self.assertEqual(r["committed_unacknowledged_ids_first_200"], sorted(big.failed_ids())[:200])
        self.assertTrue(failed)

    def test_two_episodes_the_longest_sets_the_gap(self):
        # a crash loop: a short episode, writes back, a long one (filesystem-full,
        # 2026-12-17); the longest gap is the second episode, not the first
        log = Log()
        log.ok(100)
        fault = log.t - 0.1
        log.err(5)  # first episode: 5 x 0.4 s + the closing success, about 2 s
        log.ok(40)
        log.err(30)  # second episode: about 12 s, the longest gap
        log.ok(40)
        r = log.analyse(fault)
        self.assertEqual(r["outage_episodes"], 2)
        self.assertAlmostEqual(r["outage_seconds_errors"], 5 * 0.4 + 0.05, places=2)
        self.assertAlmostEqual(r["outage_seconds_errors_longest_episode"], 30 * 0.4 + 0.05, places=2)
        self.assertAlmostEqual(r["outage_seconds_gap"], 30 * 0.4 + 0.05 + 0.2, places=2)
        self.assertTrue(r["methods_agree"])

    def test_three_episodes_the_longest_in_the_middle(self):
        log = Log()
        log.ok(100)
        fault = log.t - 0.1
        log.err(5)
        log.ok(40)
        log.err(30)  # the longest
        log.ok(40)
        log.err(10)
        log.ok(40)
        r = log.analyse(fault)
        self.assertEqual(r["outage_episodes"], 3)
        self.assertAlmostEqual(r["outage_seconds_errors"], 5 * 0.4 + 0.05, places=2)
        self.assertAlmostEqual(r["outage_seconds_errors_longest_episode"], 30 * 0.4 + 0.05, places=2)
        self.assertTrue(r["methods_agree"])

    def test_first_episode_the_longest(self):
        log = Log()
        log.ok(100)
        fault = log.t - 0.1
        log.err(30)
        log.ok(40)
        log.err(5)
        log.ok(40)
        r = log.analyse(fault)
        self.assertEqual(r["outage_episodes"], 2)
        self.assertEqual(r["outage_seconds_errors_longest_episode"], r["outage_seconds_errors"])
        self.assertTrue(r["methods_agree"])

    def test_two_episodes_and_a_stall_without_errors_disagree(self):
        # two error episodes and, between them, one attempt that hangs for 20 s and
        # then succeeds: the longest gap is the stall, which no episode explains
        log = Log()
        log.ok(100)
        fault = log.t - 0.1
        log.err(5)
        log.ok(20)
        log.ok(1, dur=20.0)
        log.ok(20)
        log.err(30)
        log.ok(40)
        r = log.analyse(fault)
        self.assertEqual(r["outage_episodes"], 2)
        self.assertAlmostEqual(r["outage_seconds_errors_longest_episode"], 30 * 0.4 + 0.05, places=2)
        self.assertGreater(r["outage_seconds_gap"], 20)
        self.assertFalse(r["methods_agree"])

    def test_last_episode_never_resumes_disagree(self):
        # the first episode closes, the second never does: the gap runs to the
        # end of the log, the longest closed episode is the short first one
        log = Log()
        log.ok(100)
        fault = log.t - 0.1
        log.err(5)
        log.ok(40)
        log.err(30)
        r = log.analyse(fault)
        self.assertEqual(r["outage_episodes"], 2)
        # the first episode closed, the last did not: writes did not resume
        self.assertFalse(r["writes_resumed"])
        self.assertAlmostEqual(r["outage_seconds_errors_longest_episode"], 5 * 0.4 + 0.05, places=2)
        self.assertFalse(r["methods_agree"])

    def test_open_last_episode_as_long_as_a_closed_one_disagrees(self):
        # the open last episode makes a gap as long as the first, closed one:
        # comparing the maxima alone would agree
        log = Log()
        log.ok(100)
        fault = log.t - 0.1
        log.err(30)
        log.ok(40)
        log.err(31)
        r = log.analyse(fault)
        self.assertLessEqual(abs(r["outage_seconds_gap"] - r["outage_seconds_errors_longest_episode"]), INTERVAL)
        self.assertFalse(r["writes_resumed"])
        self.assertFalse(r["methods_agree"])

    def test_open_last_episode_shorter_than_a_closed_one_disagrees(self):
        log = Log()
        log.ok(100)
        fault = log.t - 0.1
        log.err(30)
        log.ok(40)
        log.err(10)
        r = log.analyse(fault)
        self.assertLessEqual(abs(r["outage_seconds_gap"] - r["outage_seconds_errors_longest_episode"]), INTERVAL)
        self.assertFalse(r["writes_resumed"])
        self.assertFalse(r["methods_agree"])

    def test_successes_after_the_fault_before_the_first_error(self):
        # the fault lands, writes still succeed for a while (a primary that has
        # not noticed yet), then fail: the outage starts at the first error
        log = Log()
        log.ok(100)
        fault = log.t - 0.1
        log.ok(8)
        first_err = log.t
        log.err(10)
        log.ok(40)
        r = log.analyse(fault)
        self.assertAlmostEqual(r["outage_seconds_errors"], 10 * 0.4 + 0.05, places=2)
        self.assertAlmostEqual(r["first_client_error_epoch"], first_err, places=6)
        self.assertTrue(r["methods_agree"])

    def test_writes_never_resume(self):
        log = Log()
        log.ok(100)
        fault = log.t - 0.1
        log.err(40)
        r = log.analyse(fault)
        self.assertFalse(r["writes_resumed"])
        self.assertIsNone(r["outage_seconds_errors"])
        self.assertIsNone(r["outage_seconds_errors_longest_episode"])
        self.assertFalse(r["methods_agree"])
        # the last attempt's end closes the gap: 40 failed attempts of 0.4 s
        self.assertGreater(r["outage_seconds_gap"], 15)
        self.assertIsNone(r["first_client_commit_epoch"])
        # END taken while the last attempt was in flight (k8s): its end still counts
        self.assertEqual(log.analyse(fault, end=log.attempts[-3][0])["outage_seconds_gap"], r["outage_seconds_gap"])

    def test_fault_at_the_first_attempt(self):
        log = Log()
        log.err(10)
        log.ok(40)
        r = log.analyse(T0)
        self.assertEqual(r["outage_episodes"], 1)
        self.assertTrue(r["writes_resumed"])
        self.assertIsNone(r["ack_spacing_before_fault_max_seconds"])
        self.assertIsNone(r["sampling_interval_backed"])
        self.assertAlmostEqual(r["outage_seconds_errors"], 10 * 0.4 + 0.05, places=2)

    def test_sampling_interval_is_backed_by_the_spacing_before_the_fault(self):
        log, fault = outage()
        r = log.analyse(fault)
        self.assertAlmostEqual(r["ack_spacing_before_fault_median_seconds"], 0.25, places=3)
        self.assertAlmostEqual(r["ack_spacing_before_fault_max_seconds"], 0.25, places=3)
        self.assertTrue(r["sampling_interval_backed"])
        # the same log against a tighter constant is not backed (and the gap
        # outside the window, after the fault, never enters the spacing)
        r = log.analyse(fault, interval=0.2)
        self.assertFalse(r["sampling_interval_backed"])

    def test_methods_agree_within_one_interval_only(self):
        for pause, want in ((0.4, True), (0.7, False)):
            log = Log()
            log.ok(100, pause=0.2)
            log.ok(1, pause=pause)  # the pause before the first failed attempt
            fault = log.t - 0.1
            log.err(20)
            log.ok(40)
            self.assertIs(log.analyse(fault)["methods_agree"], want, pause)

    def test_window_counts(self):
        log, fault = outage(pre_s=200)
        r = log.analyse(fault)
        # 60 s before the fault at 0.25 s per attempt, plus the outage and the rest
        self.assertLess(r["acknowledged"], 240 + 41)
        self.assertGreater(r["acknowledged"], 200)


class FailClosed(unittest.TestCase):
    def good(self):
        log, fault = outage()
        return log, fault

    def test_empty_attempt_log(self):
        with self.assertRaises(wa.BadLog):
            wa.parse_attempts("")

    def test_malformed_attempt_lines(self):
        for text in (
            "1 2 3\n",
            "1 2 3 ok extra\n",
            "a 2 3 ok\n",
            "1 b 3 ok\n",
            "1 2 x ok\n",
            "1 2 -3 ok\n",
            "1 2 3 maybe\n",
            "1 2 3 stopped\n",
            "2 1 3 ok\n",
            "nan 2 3 ok\n",
            "1 inf 3 ok\n",
            "1 2 3 ok\n\n",
            "1 2 3 ok\n1 2 3 err\n",
            "1.0 2.0 3 ok\n1.0  2.0 4 ok\n",
        ):
            with self.assertRaises(wa.BadLog, msg=repr(text)):
                wa.parse_attempts(text)

    def test_malformed_acked(self):
        for text in ("1\n", "a 1\n", "1 b\n", "1 2 3\n", "1 2\n\n"):
            with self.assertRaises(wa.BadLog, msg=repr(text)):
                wa.parse_acked(text)
        self.assertEqual(wa.parse_acked(""), [])

    def test_malformed_table_ids(self):
        with self.assertRaises(wa.BadLog):
            wa.parse_ids("1\nx\n")
        self.assertEqual(wa.parse_ids("1\n\n2\n"), {1, 2})

    def test_ok_attempt_missing_from_the_acknowledged_log(self):
        log, fault = self.good()
        with self.assertRaises(wa.BadLog):
            wa.analyse(log.attempts, log.acked[:-1], fault, log.t, INTERVAL)
        with self.assertRaises(wa.BadLog):
            wa.analyse(log.attempts, [], fault, log.t, INTERVAL)

    def test_no_attempt_after_the_fault(self):
        log, _ = self.good()
        with self.assertRaises(wa.BadLog):
            log.analyse(log.t + 100)

    def test_bad_interval(self):
        log, fault = self.good()
        for bad in (0, -1):
            with self.assertRaises(wa.BadLog):
                log.analyse(fault, interval=bad)


class Cli(unittest.TestCase):
    def run_cli(self, attempts, acked, extra=(), ids=None):
        with tempfile.TemporaryDirectory() as d:
            ap, kp = os.path.join(d, "attempts"), os.path.join(d, "acked")
            with open(ap, "w", encoding="ascii") as fh:
                fh.write(attempts)
            with open(kp, "w", encoding="ascii") as fh:
                fh.write(acked)
            cmd = [sys.executable, "-I", MODULE, "--attempts", ap, "--acked", kp, "--interval", "0.5", *extra]
            if ids is not None:
                ip = os.path.join(d, "ids")
                with open(ip, "w", encoding="ascii") as fh:
                    fh.write(ids)
                cmd += ["--table-ids", ip]
            return subprocess.run(cmd, capture_output=True, text=True, check=False)

    def render(self, log):
        a = "".join(f"{s:.3f} {e:.3f} {i} {st}\n" for s, e, i, st in log.attempts)
        k = "".join(f"{t:.3f} {i}\n" for t, i in log.acked)
        return a, k

    def test_json_on_success(self):
        log, fault = outage()
        a, k = self.render(log)
        ids = "".join(f"{x[2]}\n" for x in log.attempts if x[3] == "ok") + f"{log.failed_ids()[0]}\n"
        p = self.run_cli(a, k, ["--fault", f"{fault:.3f}", "--end", f"{log.t:.3f}"], ids)
        self.assertEqual(p.returncode, 0, p.stderr)
        r = json.loads(p.stdout)
        self.assertTrue(r["methods_agree"])
        self.assertEqual(r["committed_unacknowledged"], 1)

    def test_exit_two_and_no_json_when_the_log_is_broken(self):
        log, fault = outage()
        a, k = self.render(log)
        for attempts, acked in (("", k), (a + "garbage\n", k), (a, k + "x\n"), (a, "")):
            p = self.run_cli(attempts, acked, ["--fault", f"{fault:.3f}", "--end", f"{log.t:.3f}"])
            self.assertEqual(p.returncode, 2, p.stderr)
            self.assertEqual(p.stdout, "")
            self.assertIn("write-accounting:", p.stderr)

    def test_end_is_required_and_finite(self):
        log, fault = outage()
        a, k = self.render(log)
        for extra in ([], ["--end", ""], ["--end", "nan"], ["--end", f"{log.t + 60:.3f}"]):
            p = self.run_cli(a, k, ["--fault", f"{fault:.3f}", *extra])
            self.assertEqual(p.returncode, 2, extra)
            self.assertEqual(p.stdout, "")
            self.assertNotEqual(p.stderr, "")

    def test_missing_file(self):
        p = subprocess.run(
            [
                sys.executable,
                "-I",
                MODULE,
                "--attempts",
                "/nonexistent/a",
                "--acked",
                "/nonexistent/k",
                "--fault",
                "1",
                "--end",
                "2",
                "--interval",
                "0.5",
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(p.returncode, 2)
        self.assertEqual(p.stdout, "")


if __name__ == "__main__":
    unittest.main(verbosity=1)
