#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Test targets/homelab/scripts/target-window.py and check-target-windows.py.

target-window.py runs against a local HTTP server that answers like
VictoriaMetrics (query_range) and VictoriaLogs (logsql/query) from fixtures;
check-target-windows.py reads fixture windows.jsonl files. No docker, no
network beyond 127.0.0.1, no cluster.
"""

import datetime as dt
import json
import subprocess
import sys
import tempfile
import threading
import unittest
import urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPTS = ROOT / "targets/homelab/scripts"
WINDOW = SCRIPTS / "target-window.py"
CHECK = SCRIPTS / "check-target-windows.py"

# 2026-W50: Monday 2026-12-07 00:00 UTC, 10080 minutes
W50_START = int(dt.datetime(2026, 12, 7, tzinfo=dt.UTC).timestamp())

# Per cluster, per pod: the minute indexes (0-based; minute i ends at start + 60 * (i + 1)) WITHOUT a
# heartbeat. A pod replaced under a new name is just another pod of the cluster.
MISSING = {
    "homelab-postgres": {
        "postgres-1": set(range(100, 150)),
        "postgres-2": set(range(140, 160)),  # postgres-3 is up: 2 of 3 is not enough in 100..159
        "postgres-3": set(),
    },
    "homelab-keycloak-db": {"keycloak-db-1": set(), "keycloak-db-3": set(range(0, 10))},
    # the first and the last minute of the week: a start or end one step off changes the count
    "edge": {"e-1": {0, 10079}},
}
EXPECTED = "homelab-postgres=3 homelab-keycloak-db=1"
VL_ROWS = [
    {
        "commonLabels.alertname": "PostgresTargetAbsent",
        "commonLabels.obenhub_cluster_name": "homelab-postgres",
        "commonLabels.service_instance_id": "postgres-1",
        "first": "2026-12-08T03:00:10Z",
        "last": "2026-12-08T03:05:10Z",
        "n": "3",
    },
    {
        "commonLabels.alertname": "CNPGPrimaryChanged",
        "commonLabels.obenhub_cluster_name": "homelab-postgres",
        "commonLabels.service_instance_id": "",
        "first": "2026-12-07T01:00:00Z",
        "last": "2026-12-07T01:00:00Z",
        "n": "1",
    },
]
QUERIES: list[str] = []


class Fake(BaseHTTPRequestHandler):
    def log_message(self, *args):  # noqa: ARG002
        pass

    def do_POST(self):  # noqa: N802
        form = urllib.parse.parse_qs(self.rfile.read(int(self.headers["Content-Length"])).decode())
        query = form["query"][0]
        QUERIES.append(query)
        if self.path == "/api/v1/query_range":
            cluster = query.split('obenhub.cluster.name="')[1].split('"')[0]
            start, end = int(form["start"][0]), int(form["end"][0])
            values = []
            # honour start and end like VictoriaMetrics: one evaluation per step from start up to end
            for t in range(start, end + 1, 60):
                idx = (t - W50_START) // 60 - 1  # the minute that ends at t
                if not 0 <= idx < 10080:
                    # outside the week the store has data too (the week before or after):
                    # a query that reaches past the week must not be hidden by the fake
                    values.append([t, str(len(MISSING[cluster]))])
                    continue
                n = sum(1 for gone in MISSING[cluster].values() if idx not in gone)
                if n:
                    values.append([t, str(n)])
            body = json.dumps({"status": "success", "data": {"result": [{"metric": {}, "values": values}]}})
        elif self.path == "/select/logsql/query":
            body = "\n".join(json.dumps(r) for r in VL_ROWS) + "\n"
        else:
            self.send_error(404)
            return
        self.send_response(200)
        self.end_headers()
        self.wfile.write(body.encode())


def run(script, *args):
    return subprocess.run([sys.executable, "-I", str(script), *args], capture_output=True, text=True, check=False)


def record(week, start, coverage=1.0, alerts=()):
    return {"week": week, "start": start, "coverage": coverage, "alerts": list(alerts)}


def write(path, records):
    path.write_text("".join(json.dumps(r) + "\n" for r in records))


class WindowTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = HTTPServer(("127.0.0.1", 0), Fake)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()
        cls.url = f"http://127.0.0.1:{cls.server.server_port}"

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()

    def window(self, *extra):
        return run(
            WINDOW, "--vm", self.url, "--vl", self.url, "--no-commits", "--now", "2026-12-14T00:00:01+00:00",
            "--expected", EXPECTED,
            *extra,
        )  # fmt: skip

    def test_record(self):
        r = self.window("--week", "2026-W50")
        self.assertEqual(r.returncode, 0, r.stderr)
        rec = json.loads(r.stdout)
        self.assertEqual(rec["week"], "2026-W50")
        self.assertEqual(rec["start"], "2026-12-07T00:00:00Z")
        self.assertEqual(rec["end"], "2026-12-14T00:00:00Z")
        self.assertEqual(rec["minutes"], 10080)
        # postgres has 3 expected: minutes 100..159 have only 2 or fewer; keycloak-db expects 1 and
        # keycloak-db-1 reports always, so keycloak-db-3 (a replaced name) missing 0..9 does not matter
        self.assertEqual(rec["covered"], 10080 - 60)
        self.assertEqual(rec["coverage"], (10080 - 60) / 10080)  # not rounded
        self.assertEqual(rec["expected"], {"homelab-keycloak-db": 1, "homelab-postgres": 3})
        self.assertEqual([a["alertname"] for a in rec["alerts"]], ["CNPGPrimaryChanged", "PostgresTargetAbsent"])
        self.assertTrue(all(a["explanation"] == "unexplained" for a in rec["alerts"]))
        self.assertEqual(rec["alerts"][1]["count"], 3)
        self.assertEqual(rec["alerts"][1]["instance"], "postgres-1")
        logs = [q for q in QUERIES if q.startswith("_time:")][-1]
        self.assertIn("-commonLabels.alertname:=Watchdog", logs)
        self.assertIn("status:=firing", logs)
        self.assertIn("[2026-12-07T00:00:00Z, 2026-12-14T00:00:00Z)", logs)

    def test_default_week_is_the_last_complete_one(self):
        r = self.window()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(json.loads(r.stdout)["week"], "2026-W50")

    def test_open_week_refused(self):
        r = run(WINDOW, "--vm", self.url, "--vl", self.url, "--no-commits", "--expected", "c=1",
                "--now", "2026-12-13T12:00:00+00:00", "--week", "2026-W50")  # fmt: skip
        self.assertEqual(r.returncode, 1)
        self.assertIn("not complete", r.stderr)

    def test_bad_week(self):
        r = self.window("--week", "2026-50")
        self.assertEqual(r.returncode, 2)

    def test_append_once(self):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d) / "sub" / "windows.jsonl"
            self.assertEqual(self.window("--week", "2026-W50", "--append", "--results", str(out)).returncode, 0)
            self.assertEqual(len(out.read_text().splitlines()), 1)
            again = self.window("--week", "2026-W50", "--append", "--results", str(out))
            self.assertEqual(again.returncode, 1)
            self.assertIn("already", again.stderr)
            self.assertEqual(len(out.read_text().splitlines()), 1)

    def covered(self, expected):
        r = self.window("--week", "2026-W50", "--expected", expected)
        self.assertEqual(r.returncode, 0, r.stderr)
        return json.loads(r.stdout)["covered"]

    def test_week_edges_are_counted(self):
        # minute 0 and minute 10079 have no heartbeat: 10078 of 10080, whatever start or end the script sends
        self.assertEqual(self.covered("edge=1"), 10078)

    def test_replaced_pod_counts_by_number(self):
        # 2 expected in keycloak-db: both pods report except keycloak-db-3 in minutes 0..9
        self.assertEqual(self.covered("homelab-keycloak-db=2"), 10080 - 10)
        self.assertEqual(self.covered("homelab-keycloak-db=1"), 10080)

    def test_week_is_normalised(self):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d) / "windows.jsonl"
            args = ["--append", "--results", str(out)]
            self.assertEqual(self.window("--week", "2026-W5", *args).returncode, 0)
            self.assertEqual(json.loads(out.read_text())["week"], "2026-W05")
            again = self.window("--week", "2026-W05", *args)
            self.assertEqual(again.returncode, 1)
            self.assertIn("already", again.stderr)
        for bad in ("2026-W0", "2026-W54", "2026-W123", "26-W05", "2026W05"):
            self.assertEqual(self.window("--week", bad).returncode, 2, bad)

    def test_year_boundary_week(self):
        # 2026 has 53 ISO weeks; W53 starts Monday 2026-12-28
        r = run(WINDOW, "--vm", self.url, "--vl", self.url, "--no-commits", "--expected", "homelab-keycloak-db=1",
                "--now", "2027-01-05T00:00:00+00:00", "--week", "2026-W53")  # fmt: skip
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(json.loads(r.stdout)["start"], "2026-12-28T00:00:00Z")


class CheckTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.file = Path(self.dir.name) / "windows.jsonl"

    def tearDown(self):
        self.dir.cleanup()

    def check(self, *args):
        return run(CHECK, "--file", str(self.file), *args)

    def weeks(self, first_monday, n, **kw):
        out = []
        for i in range(n):
            d = dt.date.fromisoformat(first_monday) + dt.timedelta(days=7 * i)
            iso = d.isocalendar()
            out.append(record(f"{iso.year}-W{iso.week:02d}", f"{d}T00:00:00Z", **kw))
        return out

    def test_four_good_weeks_pass_across_the_year_boundary(self):
        write(self.file, self.weeks("2026-12-14", 4))  # W51, W52, W53, 2027-W01
        r = self.check()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("2026-W51 .. 2027-W01", r.stdout)

    def test_older_bad_week_does_not_count(self):
        recs = self.weeks("2026-11-30", 1, coverage=0.5) + self.weeks("2026-12-07", 4)
        write(self.file, recs)
        self.assertEqual(self.check().returncode, 0)

    def test_three_weeks_fail(self):
        write(self.file, self.weeks("2026-12-07", 3))
        r = self.check()
        self.assertEqual(r.returncode, 1)
        self.assertIn("3 records", r.stderr)

    def test_missing_file_fails(self):
        self.assertEqual(self.check().returncode, 1)

    def test_gap_fails(self):
        recs = self.weeks("2026-12-07", 2) + self.weeks("2026-12-28", 2)
        write(self.file, recs)
        r = self.check()
        self.assertEqual(r.returncode, 1)
        self.assertIn("not consecutive", r.stderr)

    def test_rounded_ratio_does_not_pass(self):
        # 9979 of 10080 is 0.98998: it rounds to 0.99 and must still fail; 9980 passes
        recs = self.weeks("2026-12-07", 4)
        recs[1].update(minutes=10080, covered=9979, coverage=0.99)
        write(self.file, recs)
        self.assertEqual(self.check().returncode, 1)
        recs[1].update(covered=9980, coverage=9980 / 10080)
        write(self.file, recs)
        self.assertEqual(self.check().returncode, 0)

    def test_low_coverage_fails_and_boundary_passes(self):
        recs = self.weeks("2026-12-07", 4)
        recs[2]["coverage"] = 0.9899
        write(self.file, recs)
        self.assertEqual(self.check().returncode, 1)
        recs[2]["coverage"] = 0.99
        write(self.file, recs)
        self.assertEqual(self.check().returncode, 0)

    def test_unexplained_alert_fails(self):
        for explanation in ("unexplained", "", "guess"):
            recs = self.weeks("2026-12-07", 4)
            recs[1]["alerts"] = [{"alertname": "X", "cluster": "c", "instance": "i", "explanation": explanation}]
            write(self.file, recs)
            self.assertEqual(self.check().returncode, 1, explanation)
        recs[1]["alerts"] = [
            {"alertname": "X", "cluster": "c", "instance": "i", "explanation": "fault"},
            {"alertname": "Y", "cluster": "c", "instance": "i", "explanation": "rule-change"},
        ]
        write(self.file, recs)
        self.assertEqual(self.check().returncode, 0)

    def test_missing_explanation_key_fails(self):
        recs = self.weeks("2026-12-07", 4)
        recs[0]["alerts"] = [{"alertname": "X"}]
        write(self.file, recs)
        self.assertEqual(self.check().returncode, 1)

    def test_status_streak(self):
        recs = self.weeks("2026-11-23", 1) + self.weeks("2026-11-30", 1, coverage=0.2) + self.weeks("2026-12-07", 2)
        write(self.file, recs)
        r = self.check("--status")
        self.assertEqual(r.returncode, 0)
        self.assertIn("streak: 2 of 4", r.stdout)
        self.assertIn("2026-W50 .. 2026-W51", r.stdout)
        write(self.file, self.weeks("2026-12-07", 2) + self.weeks("2026-12-28", 1))
        self.assertIn("streak: 1 of 4", self.check("--status").stdout)

    def test_status_without_records(self):
        r = self.check("--status")
        self.assertEqual(r.returncode, 0)
        self.assertIn("streak: 0 of 4", r.stdout)

    def test_out_of_order_fails(self):
        write(self.file, self.weeks("2026-12-14", 1) + self.weeks("2026-12-07", 1))
        self.assertEqual(self.check().returncode, 1)


if __name__ == "__main__":
    unittest.main()
