#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Tests of watch.py: which stored notifications make an event, once, also after a crash or an outage. The builder is a
stand-in here; test_build.py tests it."""

import datetime as dt
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import watch  # noqa: E402

T0 = dt.datetime(2026, 12, 27, 12, 0, 0, tzinfo=dt.UTC)


def alert(
    fingerprint="f1", name="PostgresBlockedSessions", instance="pg-primary", status="firing", starts="T1", cluster=""
):
    labels = {"alertname": name} | ({"service_instance_id": instance} if instance else {})
    labels |= {"obenhub_cluster_name": cluster} if cluster else {}
    return {"status": status, "labels": labels, "startsAt": starts, "fingerprint": fingerprint}


class Stores:
    """VictoriaLogs: the notifications between the two times of the query."""

    def __init__(self):
        self.rows, self.down, self.queries = [], False, []

    def notify(self, minute, *alerts):
        at = T0 + dt.timedelta(minutes=minute)
        self.rows.append({"_time": at.isoformat().replace("+00:00", "Z"), "alerts": json.dumps(alerts)})

    def vl_rows(self, query):
        if self.down:
            raise watch.build.BuildError("VictoriaLogs is down")
        self.queries.append(query)
        lo, hi = (watch.build.parse_time(t) for t in query.split("_time:[")[1].split("]")[0].split(", "))
        return [r for r in reversed(self.rows) if lo <= watch.build.parse_time(r["_time"]) <= hi]


class WatchTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir, self.stores, self.now = Path(tmp.name), Stores(), T0
        builder, stderr = mock.patch.object(watch.build, "build_event", return_value={"x": 1}), mock.patch("sys.stderr")
        self.builder = builder.start()
        stderr.start()
        self.addCleanup(mock.patch.stopall)
        self.watch = self.start()

    def start(self):
        return watch.Watch(self.stores, "slice1", self.dir, clock=lambda: self.now)

    def poll(self, minute, w=None):
        self.now = T0 + dt.timedelta(minutes=minute)
        (w or self.watch).poll()

    def lines(self):
        log = self.dir / "deliveries.jsonl"
        return [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []

    def test_one_event_a_minute_after_the_notification_and_none_for_repeats(self):
        self.stores.notify(1, alert())
        self.poll(1.5)
        self.assertEqual(self.lines(), [])
        self.poll(2)
        self.stores.notify(61, alert())
        self.poll(65)
        (line,) = self.lines()
        at = T0 + dt.timedelta(minutes=1)
        self.assertEqual(self.builder.call_args.args[1:5], ("slice1", "PostgresBlockedSessions", "pg-primary", at))
        self.assertEqual((line["alerts"], line["error"], line["notified_at"]), (["f1 T1"], None, at.isoformat()))
        here = Path(watch.__file__).parent
        self.assertEqual(sorted(line["builder"]), ["build.py", "packalerts.py", "sqlmask.py"])
        for name in ("build.py", "sqlmask.py", "../../scripts/packalerts.py"):
            blob = subprocess.run(
                ["git", "hash-object", "--no-filters", here / name], capture_output=True, text=True, check=True
            )
            self.assertEqual(line["builder"][Path(name).name], blob.stdout.strip())
        self.assertRegex(line["file"], r"^events/20261227T120100Z-PostgresBlockedSessions-[0-9a-f]{12}\.json$")
        self.assertEqual(json.loads((self.dir / line["file"]).read_text()), {"x": 1})
        self.assertEqual(line["bytes"], (self.dir / line["file"]).stat().st_size)

    def test_new_start_new_member_and_shared_group(self):
        self.stores.notify(1, alert("a"), alert("b"), alert("old", status="resolved"))
        self.stores.notify(2, alert("a"), alert("b"), alert("c"))
        self.stores.notify(3, alert("a", starts="T2"))
        self.stores.notify(4, alert("a", name="ClusterAlert", instance=""))
        self.poll(10)
        self.assertEqual([x["alerts"] for x in self.lines()], [["a T1", "b T1"], ["c T1"], ["a T2"]])
        self.stores.notify(11, alert("d", name="ClusterAlert", instance=""))
        self.poll(12)
        self.assertEqual((self.lines()[3]["alertname"], self.lines()[3]["instance"]), ("ClusterAlert", ""))

    def test_each_event_is_built_for_the_cluster_of_its_alerts(self):
        # one row each, as the routes group them, and one with both clusters, as another grouping could
        self.stores.notify(1, alert("a", name="ClusterAlert", instance="", cluster="a"))
        self.stores.notify(1, alert("b", name="ClusterAlert", instance="", cluster="b"))
        self.stores.notify(2, alert("c", cluster="a"), alert("d", cluster="b"))
        self.stores.notify(3, alert("e"))
        self.poll(10)
        lines = self.lines()
        self.assertEqual(
            sorted((x["alertname"], x["cluster"], x["alerts"]) for x in lines),
            [
                ("ClusterAlert", "a", ["a T1"]),
                ("ClusterAlert", "b", ["b T1"]),
                ("PostgresBlockedSessions", "", ["e T1"]),
                ("PostgresBlockedSessions", "a", ["c T1"]),
                ("PostgresBlockedSessions", "b", ["d T1"]),
            ],
        )
        self.assertEqual([c.kwargs["cluster"] for c in self.builder.call_args_list], [x["cluster"] for x in lines])
        self.assertEqual(len({x["file"] for x in lines}), 5)

    def test_the_query_leaves_out_heartbeat_probe_and_resolved(self):
        self.poll(1)
        for part in (
            '{status="firing"}',
            "-commonLabels.alertname:=Watchdog",
            "-commonLabels.alertname:=ObenhubSinkProbe",
        ):
            self.assertIn(part, self.stores.queries[0])

    def test_nothing_from_before_the_first_start_and_all_from_a_downtime(self):
        self.stores.notify(-1, alert("before"))
        self.poll(5)
        self.stores.notify(-1, alert("before"))
        self.stores.notify(60, alert("down"))
        self.poll(20 * 60, self.start())
        self.assertEqual([x["alerts"] for x in self.lines()], [["down T1"]])

    def test_the_first_start_within_a_second(self):
        self.stores.notify(5.001, alert("before"))  # 0.06 s after the minute
        self.stores.notify(5.01, alert("after"))
        (self.dir / "since").write_text((T0 + dt.timedelta(minutes=5.005)).isoformat() + "\n")
        self.now = T0 + dt.timedelta(minutes=5.0101)
        w = watch.Watch(self.stores, "slice1", self.dir, delay=0, clock=lambda: self.now)
        w.poll()
        self.assertEqual([x["alerts"] for x in self.lines()], [["after T1"]])

    def test_an_unreadable_line_or_notification_stops_nothing(self):
        self.stores.notify(1, alert("a"))
        self.stores.notify(2, alert("b"))
        self.poll(10)
        log = self.dir / "deliveries.jsonl"
        first, second = log.read_text().splitlines()
        log.write_text(first[:40] + second + "\n" + second + "\n")
        after = self.start()
        self.stores.rows.append({"_time": "2026-12-27T12:10:30Z", "alerts": "[{"})
        self.stores.notify(11, alert("c"))
        self.poll(13, after)
        self.assertEqual([x["alerts"] for x in self.lines()], [["b T1"], ["a T1"], ["c T1"]])

    def test_a_full_disk_leaves_the_lines_whole(self):
        self.stores.notify(1, alert("a"))
        self.poll(5)
        self.stores.notify(6, alert("b"))
        with mock.patch.object(watch.os, "replace", side_effect=OSError("disk full")), self.assertRaises(OSError):
            self.poll(8)
        self.assertEqual([x["alerts"] for x in self.lines()], [["a T1"]])
        self.poll(9)
        self.assertEqual([x["alerts"] for x in self.lines()], [["a T1"], ["b T1"]])

    def test_crash_between_event_and_line_and_a_cut_line(self):
        self.stores.notify(1, alert("a"))
        self.stores.notify(2, alert("b"))
        self.poll(10)
        log = self.dir / "deliveries.jsonl"
        log.write_text(log.read_text()[:-20])  # the line of b is cut, its event file is there
        after = self.start()
        self.poll(11, after)
        self.poll(12, after)
        self.assertEqual([x["alerts"] for x in self.lines()], [["a T1"], ["b T1"]])
        self.assertEqual(len(list((self.dir / "events").iterdir())), 2)

    def test_an_outage_of_an_hour_delays_the_event(self):
        self.stores.notify(1, alert())
        self.builder.side_effect = watch.build.BuildError("VictoriaMetrics is down")
        for minute in range(2, 62):
            self.poll(minute)
        self.assertEqual(self.lines(), [])
        self.assertLess(self.builder.call_count, 15)  # it waits longer after each failure
        self.stores.notify(3, alert("other"))
        self.builder.side_effect = None
        for minute in range(62, 73):
            self.poll(minute)
        self.assertEqual([x["error"] for x in self.lines()], [None, None])

    def test_a_build_that_always_fails_gets_a_line_in_the_end(self):
        self.stores.notify(1, alert())
        self.builder.side_effect = ValueError("no")
        for minute in range(2, 300):
            self.poll(minute)
        (line,) = self.lines()
        self.assertEqual((line["file"], line["error"]), (None, "ValueError: no"))
        self.assertEqual(self.builder.call_count, watch.ATTEMPTS)

    def test_a_hostile_label_stays_out_of_the_file_name(self):
        self.stores.notify(1, alert(name="../../etc/x y"))
        self.poll(5)
        self.assertRegex(self.lines()[0]["file"], r"^events/20261227T120100Z-______etc_x_y-[0-9a-f]{12}\.json$")

    def test_the_program_goes_on_without_a_store_and_stops_on_sigterm(self):
        env = {**os.environ, "VL": "http://127.0.0.1:9"}
        cmd = [sys.executable, "-I", str(HERE / "watch.py"), "--lab", "slice1", "--dir", str(self.dir / "run")]
        p = subprocess.Popen(cmd, env=env, stderr=subprocess.PIPE, text=True)
        alive = self.dir / "run" / "alive"
        for _ in range(100):
            if alive.exists():
                break
            time.sleep(0.1)
        self.assertIsNone(p.poll())
        p.send_signal(signal.SIGTERM)
        _, err = p.communicate(timeout=5)
        self.assertTrue(alive.exists())
        self.assertIn("poll failed: BuildError", err)
        self.assertEqual(p.returncode, 0)


if __name__ == "__main__":
    unittest.main()
