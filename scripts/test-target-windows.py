#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Test targets/homelab/scripts/target-window.py and check-target-windows.py
(both targets of that stack: the homelab and the box).

target-window.py runs against a local HTTP server that answers like
VictoriaMetrics (query_range) and VictoriaLogs (logsql/query) from fixtures;
check-target-windows.py reads fixture windows.jsonl files. The event watcher of
that stack is checked in its files: targets.json against the vmalert inventory,
its service against the one of slice1, and the builder on a tree of exactly what
the service mounts. No docker, no network beyond 127.0.0.1, no cluster.
"""

import datetime as dt
import importlib.util
import json
import os
import re
import shutil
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
    # the box's host, by service.instance.id
    "agent-vm": {"agent-vm": set(range(200, 220))},
    # vmalert's record of the box's inventory entry: two minutes of its own and two shared with the host's gap
    "rules": {"agent-vm": {0, 1, 218, 219, 220, 221}},
}
# what the fake vmalert has loaded
RULE_GROUPS: list[str] = []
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
# the box's alerts in the same sink: its host's and its Collector's
BOX_ROWS = [
    {
        "commonLabels.alertname": "HostFilesystemSpaceLow",
        "commonLabels.service_instance_id": "agent-vm",
        "first": "2026-12-09T03:00:00Z",
        "last": "2026-12-09T04:00:00Z",
        "n": "2",
    },
    {
        "commonLabels.alertname": "CollectorAbsent",
        "commonLabels.service_instance_id": "otelcol-box",
        "first": "2026-12-10T03:00:00Z",
        "last": "2026-12-10T03:00:00Z",
        "n": "1",
    },
]
QUERIES: list[str] = []


class Fake(BaseHTTPRequestHandler):
    def log_message(self, *args):  # noqa: ARG002
        pass

    def do_GET(self):  # noqa: N802
        if self.path != "/api/v1/rules":
            self.send_error(404)
            return
        groups = [{"name": n, "rules": [{"type": "alerting"}]} for n in RULE_GROUPS]
        self.send_response(200)
        self.end_headers()
        self.wfile.write(json.dumps({"status": "success", "data": {"groups": groups}}).encode())

    def do_POST(self):  # noqa: N802
        form = urllib.parse.parse_qs(self.rfile.read(int(self.headers["Content-Length"])).decode())
        query = form["query"][0]
        QUERIES.append(query)
        if self.path == "/api/v1/query_range":
            label = "obenhub.cluster.name" if "obenhub.cluster.name" in query else "service.instance.id"
            cluster = query.split(f'{label}="')[1].split('"')[0]
            if "obenhub.expected_target" in query:
                cluster = "rules"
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
            body = "\n".join(json.dumps(r) for r in VL_ROWS + BOX_ROWS) + "\n"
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


class BoxTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = HTTPServer(("127.0.0.1", 0), Fake)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()
        cls.url = f"http://127.0.0.1:{cls.server.server_port}"

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()

    def setUp(self):
        RULE_GROUPS[:] = ["collector", "host"]

    def args(self, *extra):
        return ["--vm", self.url, "--vl", self.url, "--vmalert", self.url,
                "--now", "2026-12-14T00:00:01+00:00", "--week", "2026-W50", *extra]  # fmt: skip

    def window(self, *extra):
        return run(WINDOW, *self.args("--no-commits", *extra))

    def test_box_record(self):
        QUERIES.clear()
        r = self.window("--target", "box")
        self.assertEqual(r.returncode, 0, r.stderr)
        rec = json.loads(r.stdout)
        self.assertEqual(rec["expected"], {"agent-vm": 1})
        # the host misses minutes 200..219, vmalert 0, 1 and 218..221: 24 together
        self.assertEqual((rec["minutes"], rec["covered"], rec["rules_minutes"]), (10080, 10056, 10074))
        self.assertIn("10074 of 10080", r.stderr)
        self.assertEqual(
            [(a["alertname"], a["instance"]) for a in rec["alerts"]],
            [("HostFilesystemSpaceLow", "agent-vm"), ("CollectorAbsent", "otelcol-box")],
        )
        self.assertIn(
            'system.uptime{service.namespace="obenhub-target",service.name="host",service.instance.id="agent-vm"}',
            QUERIES[0],
        )
        self.assertIn('obenhub.expected_target{service.name="host",service.instance.id="agent-vm"}', QUERIES[1])

    def test_no_host_rules_no_record(self):
        for groups in ([], ["collector", "inventory"]):
            RULE_GROUPS[:] = groups
            r = self.window("--target", "box")
            self.assertEqual((r.returncode, r.stdout), (1, ""), groups)
            self.assertIn("no rule group 'host'", r.stderr)

    def test_inventory_never_recorded_covers_nothing(self):
        saved = MISSING["rules"]["agent-vm"]
        MISSING["rules"]["agent-vm"] = set(range(10080))
        try:
            rec = json.loads(self.window("--target", "box").stdout)
        finally:
            MISSING["rules"]["agent-vm"] = saved
        self.assertEqual((rec["covered"], rec["rules_minutes"], rec["coverage"]), (0, 0, 0.0))

    def test_homelab_record_leaves_the_box_out(self):
        RULE_GROUPS[:] = []  # the homelab's record does not ask vmalert
        r = self.window("--expected", EXPECTED)
        self.assertEqual(r.returncode, 0, r.stderr)
        rec = json.loads(r.stdout)
        self.assertNotIn("rules_minutes", rec)
        self.assertEqual([a["alertname"] for a in rec["alerts"]], ["CNPGPrimaryChanged", "PostgresTargetAbsent"])

    def test_box_reads_and_writes_its_own_files(self):
        """The default paths, in a repository of its own: results, what the check reads, commit paths."""
        with tempfile.TemporaryDirectory() as d:
            tree = Path(d)
            scripts = tree / "targets/homelab/scripts"
            scripts.mkdir(parents=True)
            for script in (WINDOW, CHECK):
                (scripts / script.name).write_text(script.read_text())
            env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
            env["GIT_CONFIG_GLOBAL"] = os.devnull
            env["GIT_CONFIG_NOSYSTEM"] = "1"
            for who in ("AUTHOR", "COMMITTER"):
                env[f"GIT_{who}_NAME"] = "t"
                env[f"GIT_{who}_EMAIL"] = "t@example.invalid"
                env[f"GIT_{who}_DATE"] = "2026-12-09T12:00:00Z"

            def git(*args):
                r = subprocess.run(["git", "-C", d, *args], capture_output=True, text=True, check=True, env=env)
                return r.stdout.strip()

            git("init", "-q", "-b", "main")
            git("add", "targets")
            git("commit", "-q", "-m", "scripts")
            (tree / "targets/box").mkdir()
            (tree / "targets/box/compose.yaml").write_text("name: x\n")
            git("add", "targets/box/compose.yaml")
            git("commit", "-q", "-m", "the box's Collector")
            box_commit = git("log", "-1", "--format=%h")

            homelab = tree / "targets/homelab/results/windows.jsonl"
            homelab.parent.mkdir()
            good = [record(f"2026-W{n}", f"2026-{d0}T00:00:00Z")
                    for n, d0 in ((46, "11-09"), (47, "11-16"), (48, "11-23"), (49, "11-30"))]  # fmt: skip
            write(homelab, good)
            before = homelab.read_text()

            r = run(scripts / WINDOW.name, *self.args("--target", "box", "--append"))
            self.assertEqual(r.returncode, 0, r.stderr)
            own = tree / "targets/box/results/windows.jsonl"
            self.assertTrue(own.exists(), "the box's record is not in targets/box/results")
            self.assertEqual(homelab.read_text(), before)
            rec = json.loads(own.read_text())
            self.assertEqual(rec["commits"], [box_commit])

            checked = run(scripts / CHECK.name, "--target", "box")
            self.assertEqual(checked.returncode, 1, checked.stdout)
            self.assertIn("1 records", checked.stderr)
            self.assertEqual(run(scripts / CHECK.name).returncode, 0)  # the homelab's four good weeks

    def test_box_identities_agree(self):
        """compose.yaml, the vmalert inventory, up.sh and the script name the same host and Collector."""
        compose = (ROOT / "targets/box/compose.yaml").read_text()
        inventory = (ROOT / "targets/homelab/mon/vmalert/inventory.yml").read_text()
        script = WINDOW.read_text()
        for variable, constant in (
            ("OBENHUB_HOST_INSTANCE_ID", "BOX_HOST"),
            ("OBENHUB_COLLECTOR_INSTANCE_ID", "BOX_COLLECTOR"),
        ):
            value = re.search(rf"{variable}: (\S+)", compose)[1]
            self.assertIn(f'{constant} = "{value}"', script)
            self.assertIn(f'"service.instance.id", "{value}"', inventory)
        host = re.search(r"OBENHUB_HOST_INSTANCE_ID: (\S+)", compose)[1]
        self.assertIn(f'service.instance.id=\\"{host}\\"', (ROOT / "targets/box/scripts/up.sh").read_text())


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


def event_watch(compose):
    """(settings, name, command, {container path: (source in the repository, mode)}) of the event-watch service of a
    compose file, read by its fixed shape (no YAML library); comments are left out."""
    lines = (ROOT / compose).read_text(encoding="utf-8").split("\n")
    block = []
    for line in lines[lines.index("  event-watch:") + 1 :]:
        if line and not line.startswith("    "):
            break
        if line and not line.lstrip().startswith("#"):
            block.append(line)
    at = block.index("    volumes:")
    end = block.index("    networks:")
    mounts = {}
    for line in block[at + 1 : end]:
        source, target, *mode = line.removeprefix("      - ").split(":")
        if source.startswith("."):
            source = os.path.normpath(Path(compose).parent / source)
        mounts[target] = (source, mode)
    rest = block[:at] + block[end:]
    own = ("    container_name:", "    command:")
    name, command = (next(x for x in rest if x.startswith(key)).split(":", 1)[1].strip() for key in own)
    return [line for line in rest if not line.startswith(own)], name, json.loads(command), mounts


class EventWatchTest(unittest.TestCase):
    SERVICE = "targets/homelab/mon/compose.yaml"

    def test_targets_json_equals_the_inventory(self):
        spec = importlib.util.spec_from_file_location("gen_inventory", ROOT / "scripts/gen-inventory.py")
        gen = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(gen)
        data = json.loads((ROOT / "targets/homelab/targets.json").read_text(encoding="utf-8"))
        inventory = (ROOT / "targets/homelab/mon/vmalert/inventory.yml").read_text(encoding="utf-8")
        # the generator's renderer without its validation, which demands a cluster: the box host has none
        self.assertEqual(gen.render_groups(data), inventory.split("\ngroups:\n", 1)[1])

    def test_service_is_the_one_of_slice1(self):
        settings, name, command, mounts = event_watch(self.SERVICE)
        lab_settings, _, lab_command, lab_mounts = event_watch("lab/slice1/compose.yaml")
        self.assertEqual(settings, lab_settings)
        self.assertEqual(name, "obenhub-homelab-event-watch")
        self.assertEqual(command, [a if a != "slice1" else "homelab" for a in lab_command])
        # slice1's vmalert directory has no counterpart: the packs hold every dotted name the inventory here uses
        expected = {t: s for t, s in lab_mounts.items() if not t.startswith("/repo/lab/slice1/")}
        expected["/repo/lab/homelab/targets.json"] = ("targets/homelab/targets.json", ["ro"])
        self.assertEqual(mounts, expected)

    def test_builder_reads_the_mounted_inventory(self):
        *_, mounts = event_watch(self.SERVICE)
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            for target, (source, _) in mounts.items():
                if not target.startswith("/repo/"):
                    continue
                path = repo / target.removeprefix("/repo/")
                path.parent.mkdir(parents=True, exist_ok=True)
                copy = shutil.copytree if (ROOT / source).is_dir() else shutil.copyfile
                copy(ROOT / source, path)
            code = (
                "import json, sys; sys.path.insert(0, sys.argv[1]); import build; "
                "host = {'service.instance.id': 'agent-vm', 'service.name': None, 'obenhub.cluster.name': None}; "
                "pg = {'service.instance.id': 'postgres-1', 'service.name': None, "
                "'obenhub.cluster.name': 'homelab-postgres'}; "
                "print(json.dumps([[build.build_inventory('homelab', t), "
                "build.target_service('homelab', t, None)[0]] for t in (host, pg)] "
                "+ [build.underscored_names().get('obenhub_upstream')]))"
            )
            done = subprocess.run(
                [sys.executable, "-I", "-B", "-c", code, str(repo / "agent/event")],
                capture_output=True,
                text=True,
                check=False,
            )
        self.assertEqual(done.returncode, 0, done.stderr)
        host, pg, upstream = json.loads(done.stdout)
        self.assertEqual((host[0]["id"], host[1]), ("agent-vm", "host"))
        self.assertEqual((pg[0]["id"], pg[1]), ("postgres-1", "postgresql"))
        self.assertEqual(upstream, "obenhub.upstream")


if __name__ == "__main__":
    unittest.main()
