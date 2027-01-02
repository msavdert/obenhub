#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Test build.py against a fake VictoriaMetrics, VictoriaLogs and vmalert on 127.0.0.1.

No docker, no lab. Every event the tests build is validated against schema-v1.json with check-jsonschema
(the tool of mise.toml; run through `mise run agent:event-test`).
"""

import contextlib
import datetime as dt
import importlib.util
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import types
import unittest
import urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
SCHEMA = HERE / "schema-v1.json"
SPEC = importlib.util.spec_from_file_location("build", HERE / "build.py")
build = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(build)
sqlmask = sys.modules["sqlmask"]  # build.py imports it

START = "2026-12-11T11:31:15Z"  # startsAt of the fake alert
FIRED = "2026-12-11T11:31:22.519887613Z"  # time of its firing notification
RESOLVED = "2026-12-11T11:40:00Z"  # endsAt
RESOLVED_SEEN = "2026-12-11T11:40:22.5Z"
AT = build.parse_time(FIRED)
NOW = build.parse_time("2026-12-12T00:00:00Z")
QUERIES: list[tuple[str, dict]] = []
STATE = {
    "extra_rows": [],
    "series": 1,
    "filesystem": True,
    "volumes": [],
    "stanza": "",
    "points": 5,
    "lines": 3,
    "resolved": True,
    "alertname": "PostgresBlockedSessions",
    "secret": None,
    "instance": "pg-primary",
    "changes": 0,
    "locks": [],
    "generators": [],  # group ids of the vmalerts whose rule delivered an alert
    "deployments": [],
    "sequences": [],
    "wal": [],  # records of queries-wal.yaml, as VictoriaLogs returns them
    "wal_total": 1_000_000,  # increase of postgresql.wal.written; None: no series
    "logged": True,  # or the time of the target's one PostgreSQL log line
    "unlabelled": False,
    "beats": [],
    "database": None,
    "alerts_of_databases": [],
    "service": "postgresql",
    "cluster": "slice1",  # read only when "service" is None
    "oracle": [],  # alert log entries, as VictoriaLogs returns them
    "requests": [],  # series of http.server.request.duration_count, as VictoriaMetrics exports them
}


def alert(name, status, ends, instance="pg-primary", starts=START, severity="warning"):
    a = {
        "status": status,
        "labels": {
            "alertgroup": "postgresql",
            "alertname": name,
            "obenhub_cluster_name": "slice1",
            "service_instance_id": instance,
            "service_name": STATE["service"],
            "service_namespace": "obenhub-lab",
            "severity": severity,
        },
        "annotations": {
            "summary": f"{name} on {instance}",
            "runbook_url": f"https://msavdert.github.io/obenhub/runbooks/postgresql/#{name.lower()}",
        },
        "startsAt": starts,
        "endsAt": ends,
        "fingerprint": f"fp-{name}",
    }
    if STATE["service"] is None:  # a rule that aggregates the label away, with the cluster given by STATE
        del a["labels"]["service_name"]
        a["labels"]["obenhub_cluster_name"] = STATE["cluster"]
        for label, value in (("obenhub_cluster_name", STATE["cluster"]), ("service_instance_id", instance)):
            if not value:
                del a["labels"][label]
    elif STATE["cluster"]:
        a["labels"]["obenhub_cluster_name"] = STATE["cluster"]
    if STATE["stanza"]:
        a["labels"]["stanza"] = STATE["stanza"]
    if STATE["unlabelled"]:
        del a["labels"]["obenhub_cluster_name"], a["labels"]["service_instance_id"]
    if STATE.get("database"):
        a["labels"]["postgresql_database_name"] = STATE["database"]
    if STATE["secret"]:  # a secret in a label, an annotation and the runbook_url
        a["labels"]["evil"] = f"password={STATE['secret']}"
        a["annotations"]["summary"] += f" postgresql://u:{STATE['secret']}@h/d"
        a["annotations"]["runbook_url"] += f"?password={STATE['secret']}"
    return a


def notifications():
    if STATE["clusters"]:  # the same alert of the same instance name on each cluster, the earlier one first
        rows = []
        for cluster, starts in STATE["clusters"]:
            a = alert(STATE["alertname"], "firing", "0001-01-01T00:00:00Z", STATE["instance"], starts)
            a["labels"]["obenhub_cluster_name"] = cluster
            a["fingerprint"] += f"-{cluster}"
            rows.append({"_time": FIRED, "alerts": json.dumps([a])})
        return rows
    i = STATE["instance"]
    if STATE["generators"]:  # one firing alert per rule, as delivered: the generatorURL names the vmalert group
        alerts = []
        for n, group in enumerate(STATE["generators"]):
            a = alert(STATE["alertname"], "firing", "0001-01-01T00:00:00Z", i)
            a["fingerprint"] += str(n)
            a["generatorURL"] = f"http://vmalert:8880/vmalert/alert?group_id={group}&alert_id={n}"
            alerts.append(a)
        return [{"_time": FIRED, "alerts": json.dumps(alerts)}]
    if STATE["alerts_of_databases"]:  # one group, an alert per database
        rows = []
        for n, database in enumerate(STATE["alerts_of_databases"]):
            STATE["database"] = database
            a = alert(STATE["alertname"], "firing", "0001-01-01T00:00:00Z", i)
            rows.append({"_time": FIRED, "alerts": json.dumps([{**a, "fingerprint": f"fp-{n}"}])})
        STATE["database"] = None
        return rows
    rows = [{"_time": FIRED, "alerts": json.dumps([alert(STATE["alertname"], "firing", "0001-01-01T00:00:00Z", i)])}]
    if STATE["resolved"]:
        rows.append(
            {"_time": RESOLVED_SEEN, "alerts": json.dumps([alert(STATE["alertname"], "resolved", RESOLVED, i)])}
        )
    return rows


RULE = {
    "name": "PostgresBlockedSessions",
    "query": "postgresql.lock.oldest_wait_age\n  > on() group_left()\n(obenhub.postgresql.lock_wait_age.limit or on() vector(120))\n",
    "duration": 30,
    "labels": {"severity": "warning"},
}
LOG_RULE = {"name": "PostgresAuthenticationFailures", "query": "_time:5m error_severity:=FATAL", "duration": 0}
# one name in both vmalerts, as PostgresDataCorruption is
BOTH = "PostgresDataCorruption"
METRIC_TWIN = {"name": BOTH, "query": "last_over_time(postgresql.checksum.failure[10m]) > 0", "duration": 0}
LOG_TWIN = {"name": BOTH, "query": "_time:10m state_code:in(XX001, XX002)", "duration": 0}
GROUPS = {
    "/a": [
        {
            "id": "111",
            "name": "postgresql",
            "file": "/etc/vmalert/pack/rules.yml",
            "type": "prometheus",
            "rules": [RULE, METRIC_TWIN],
        }
    ],
    "/b": [
        {
            "id": "222",
            "name": "postgresql-logs",
            "file": "/etc/vmalert/pack/log-rules.yml",
            "type": "vlogs",
            "rules": [LOG_RULE, LOG_TWIN],
        }
    ],
}


def selected(rows, query):
    """The rows the LogsQL filters of `query` select: the _time range, the cluster, the instance, the database and
    the fields that must be there."""
    lo, hi = (build.parse_time(t) for t in re.search(r"_time:\[([^,]+), ([^\]]+)\]", query).groups())
    out = []
    for r in rows:
        keep = lo <= build.parse_time(r["_time"]) <= hi
        keep = keep and all(r.get(f) for f in re.findall(r"(?<![\w.])([a-z_][a-z0-9_.]*):\*", query))
        for field in ("obenhub.cluster.name", "service.instance.id"):
            wanted = re.search(re.escape(field) + r':="([^"]*)"', query)
            keep = keep and (not wanted or field not in r or r[field] == wanted.group(1))
        databases = re.search(r"db\.namespace:in\(([^)]*)\)", query)
        keep = keep and (not databases or r.get("db.namespace") in json.loads(f"[{databases.group(1)}]"))
        if keep:
            out.append(r)
    return out


def epoch(text):
    return int(build.parse_time(text).timestamp())


def counted(
    route="/orders/{id}",
    rate=1.0,
    method="GET",
    status="200",
    service="order-api",
    instance="api-1",
    start="2026-12-11T10:00:00Z",
    end="2026-12-11T11:40:00Z",
    cluster="slice1",
    first=0,
    every=10,
    restart=None,
    stop=None,
):
    """One series of the request counter, a sample every `every` seconds; `rate`: requests a second, or a function
    of the sample's time; at `restart` the counter starts again at zero."""
    labels = {
        "__name__": "http.server.request.duration_count",
        "obenhub.cluster.name": cluster,
        "service.namespace": "obenhub-lab",
        "service.name": service,
        "service.instance.id": instance,
        "http.request.method": method,
        "http.route": route,
        "http.response.status_code": status,
    }
    if int(status) >= 500:
        labels["error.type"] = status
    times, values, value = [], [], first
    for t in range(epoch(start), epoch(end) + 1, every):
        if t > epoch(start):
            seconds = every if stop is None else max(0, min(t, epoch(stop)) - (t - every))
            value += (rate(t) if callable(rate) else rate) * seconds
        if restart and t - every < epoch(restart) <= t:
            value = (rate(t) if callable(rate) else rate) * every
        times.append(t * 1000)
        values.append(value)
    return {"metric": labels, "values": values, "timestamps": times}


def until(moment, rate):
    """`rate` requests a second up to `moment`, none after it: the counter stands still."""
    return lambda t: rate if t <= epoch(moment) else 0


def step_at_eleven(day):
    """Acme's load changes by the hour: 30 requests a second up to 11:00 of `day`, 12 after it."""
    return lambda t: 30 if t <= epoch(f"{day}T11:00:00Z") else 12


def earlier_day(rate, day="10", route="/orders/{id}", **kw):
    """The same series on December `day`, around the window of before_firing (11:26:15 to 11:31:15)."""
    kw = {"start": f"2026-12-{day}T11:00:00Z", "end": f"2026-12-{day}T11:40:00Z", **kw}
    return counted(route, rate, **kw)


def exported(rows, form):
    """The lines of /api/v1/export: the series of the cluster of match[], their samples from start to end."""
    cluster = re.search(r'"obenhub\.cluster\.name"="([^"]*)"', form["match[]"]).group(1)
    lo, hi = int(form["start"]) * 1000, int(form["end"]) * 1000
    out = []
    for r in rows:
        kept = [(t, v) for t, v in zip(r["timestamps"], r["values"], strict=True) if lo <= t <= hi]
        if kept and r["metric"]["obenhub.cluster.name"] == cluster:
            times, values = zip(*kept, strict=True)
            out.append({"metric": r["metric"], "values": values, "timestamps": times})
    return out


class Fake(BaseHTTPRequestHandler):
    def log_message(self, *args):  # noqa: ARG002
        pass

    def reply(self, body):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(body.encode())

    def do_GET(self):  # noqa: N802
        for prefix, groups in GROUPS.items():
            if self.path == f"{prefix}/api/v1/rules":
                return self.reply(json.dumps({"status": "success", "data": {"groups": groups}}))
        self.send_error(404)

    def do_POST(self):  # noqa: N802
        form = {
            k: v[0]
            for k, v in urllib.parse.parse_qs(self.rfile.read(int(self.headers["Content-Length"])).decode()).items()
        }
        QUERIES.append((self.path, form))
        query = form.get("query", "")
        if self.path == "/api/v1/query_range":
            start, step = int(form["start"]), int(form["step"])
            if "increase(" in query and "postgresql.wal.written" in query:
                total = STATE["wal_total"]
                result = [] if total is None else [{"metric": {}, "values": [[start, str(total)]]}]
                return self.reply(json.dumps({"status": "success", "data": {"result": result}}))
            if "system.filesystem.usage" in query:
                volume = re.search(r'k8s\.volume\.available\{[^}]*k8s\.volume\.name="([^"]+)"', query)
                stored = STATE["filesystem"] or bool(volume and volume.group(1) in STATE["volumes"])
                result = [{"metric": {}, "values": [[start, "3"]]}] if stored else []
                return self.reply(json.dumps({"status": "success", "data": {"result": result}}))
            result = []
            for i in range(STATE["series"]):
                # series 0..n-1 belong to pg-primary, one more to another instance (must be filtered out)
                labels = {"service.instance.id": "pg-primary", "obenhub.cluster.name": "slice1", "n": str(i)}
                values = [[start + k * step, str(k)] for k in range(STATE["points"])]
                if STATE["secret"]:
                    labels["evil"] = f"password: {STATE['secret']}"
                result.append({"metric": labels, "values": values})
            result.append({"metric": {"service.instance.id": "pg-standby", "n": "x"}, "values": [[start, "1"]]})
            return self.reply(json.dumps({"status": "success", "data": {"result": result}}))
        if self.path == "/api/v1/export":
            return self.reply("".join(json.dumps(r) + "\n" for r in exported(STATE["requests"], form)))
        if self.path != "/select/logsql/query":
            return self.send_error(404)
        if "| fields _time, alerts" in query:
            rows = notifications()
        elif "^(statement: |execute )" in query:
            rows = sorted(selected(STATE["ddl"], query), key=lambda r: r["_time"], reverse=True)
            string = r'("(?:\\.|[^"\\])*")'
            either = re.search(rf"\(-_msg:~{string} or _msg:~{string}\)", query)
            if either:
                noise, cut = (json.loads(p) for p in either.groups())
                rows = [r for r in rows if not re.search(noise, r["_msg"]) or re.search(cut, r["_msg"])]
                query = query.replace(either.group(0), "")
            for negated, pattern in re.findall(r'(-?)_msg:~("(?:\\.|[^"\\])*")', query):
                rows = [r for r in rows if bool(re.search(json.loads(pattern), r["_msg"])) != bool(negated)]
            rows = rows[: int(form.get("limit", "100000"))]
        elif "session_id:in(" in query:
            wanted = json.loads("[" + re.search(r"session_id:in\(([^)]*)\)", query).group(1) + "]")
            rows = [r for r in selected(STATE["ddl_errors"], query) if r["session_id"] in wanted]
        elif 'service.name:="pgbackrest"' in query or "backend_type:=archive_command" in query:
            rows = pgbackrest_answer(query, int(form.get("limit", "100000")))
        elif re.search(r'(?<!-)service\.name:="pgbouncer"', query):
            rows = selected(STATE["pgbouncer"], query)
            wanted = re.search(r"error_severity:in\(([^)]*)\)", query)
            rows = [r for r in rows if not wanted or r["error_severity"] in wanted.group(1).split(", ")]
            only = re.search(r"error_severity:=(\w+)", query)
            rows = [r for r in rows if not only or r["error_severity"] == only.group(1)]
            said = re.search(r'_msg:~("(?:\\.|[^"\\])*")', query)
            rows = [r for r in rows if not said or re.search(json.loads(said.group(1)), r["_msg"])]
            if "stats max(_time) v" in query:
                rows = [{"v": max((r["_time"] for r in rows), default="")}]
            elif "stats by (error_severity)" in query:
                found = [r["error_severity"] for r in rows]
                rows = [{"error_severity": v, "n": str(found.count(v))} for v in sorted(set(found))]
            elif "stats by (state_code)" in query:
                rows = []
            else:
                rows = sorted(rows, key=lambda r: r["_time"], reverse=True)[: int(form.get("limit", "100000"))]
        elif "/filelogreceiver$" in query:
            rows = oracle_rows(query, int(form.get("limit", "100000")))
        elif "stats max(_time) v" in query:
            logged = "2026-12-11T11:00:00Z" if STATE["logged"] is True else STATE["logged"]
            line = (
                {"_time": logged, "error_severity": "LOG", "obenhub.cluster.name": STATE["cluster"] or "slice1"}
                if logged
                else None
            )
            stored = [*STATE["beats"], *STATE["deployments"], *STATE["locks"], *([line] if line else [])]
            rows = [{"v": max((r["_time"] for r in selected(stored, query)), default="")}]
        elif "obenhub.change.heartbeat:*" in query:
            rows = sorted(selected(STATE["beats"], query), key=lambda r: r["_time"], reverse=True)
            rows = rows[: int(form.get("limit", "100000"))]
        elif "obenhub.change.applied_at:*" in query:
            # applied_at is compared by the builder: the fake filters, sorts and limits only as the query says
            rows = selected(STATE["deployments"], query)
            if "| stats count() n" in query:
                rows = [{"n": str(len(rows))}]
            if "sort by (obenhub.change.applied_at desc)" in query:
                rows = sorted(rows, key=lambda r: r["obenhub.change.applied_at"], reverse=True)
            if "max(_time) collected" in query:
                rows = [{**r, "collected": r["_time"]} for r in rows]
            limit = re.search(r"\| limit (\d+)", query)
            rows = rows[: int(limit.group(1))] if limit else rows
        elif "postgresql.sequence.name:*" in query:
            rows = selected(STATE["sequences"], query)
            if "sort by (_time desc)" in query:
                rows = sorted(rows, key=lambda r: r["_time"], reverse=True)
        elif "postgresql.statement.wal.written:*" in query:
            rows = selected(STATE["wal"], query)
        elif "postgresql.lock.role:*" in query:
            rows = STATE["locks"]
        elif "oracledb.lock.role:*" in query:
            rows = selected(STATE["locks"], query)
        elif "stats by (commonLabels.alertname" in query:
            rows = [
                {
                    "commonLabels.alertname": "PostgresIdleInTransaction",
                    "commonLabels.service_instance_id": "pg-primary",
                    "status": "firing",
                    "first": "2026-12-11T11:31:52Z",
                    "last": "2026-12-11T11:35:52Z",
                },
                {
                    "commonLabels.alertname": "PostgresIdleInTransaction",
                    "commonLabels.service_instance_id": "pg-primary",
                    "status": "resolved",
                    "first": "2026-12-11T11:40:30Z",
                    "last": "2026-12-11T11:40:30Z",
                },
                {
                    "commonLabels.alertname": STATE["alertname"],
                    "commonLabels.service_instance_id": "pg-primary",
                    "status": "firing",
                    "first": FIRED,
                    "last": FIRED,
                },
            ]
            if STATE["secret"]:
                rows.append(
                    {
                        "commonLabels.alertname": f"Related password={STATE['secret']}",
                        "commonLabels.service_instance_id": "pg-primary",
                        "status": "firing",
                        "first": FIRED,
                        "last": FIRED,
                    }
                )
        elif "stats by (error_severity)" in query:
            rows = [{"error_severity": "ERROR", "n": "2"}, {"error_severity": "FATAL", "n": "1"}]
            if STATE["secret"]:
                rows.append({"error_severity": f"password={STATE['secret']}", "n": "1"})
        elif "stats by (state_code)" in query:
            rows = [{"state_code": "57P01", "n": "1"}, {"state_code": "", "n": "2"}]
        elif "received SIGHUP" in query:
            rows = [
                {"_time": "2026-12-11T11:30:00.5Z", "_msg": 'parameter "work_mem" changed to "8MB"'},
                {"_time": "2026-12-11T11:30:00.4Z", "_msg": "received SIGHUP, reloading configuration files"},
                {
                    "_time": "2026-12-11T11:29:30Z",
                    "_msg": 'parameter "port" cannot be changed without restarting the server',
                },
                {
                    "_time": "2026-12-11T11:29:20Z",
                    "_msg": 'configuration file "/x/postgresql.conf" contains errors; no changes were applied',
                },
                {"_time": "2026-12-11T11:29:00Z", "_msg": 'parameter "x" is a word, but no change'},
            ]
            if STATE["secret"]:
                rows.append(
                    {"_time": "2026-12-11T11:28:00Z", "_msg": f'parameter "w" changed to "password={STATE["secret"]}"'}
                )
            rows = [
                {"_time": f"2026-12-11T11:20:{i % 60:02d}Z", "_msg": f'parameter "p{i}" changed to "{i}"'}
                for i in range(STATE["changes"])
            ] + rows
            rows = rows[: int(form.get("limit", "100000"))]
        else:
            n = int(form.get("limit", "1000")) if STATE["lines"] > 50 else STATE["lines"]
            rows = [dict(r) for r in STATE["extra_rows"]] + [
                {
                    "_time": f"2026-12-11T11:35:{i % 60:02d}.{i:03d}Z",
                    "error_severity": "ERROR",
                    "state_code": "23505" if i % 2 else "",
                    "_msg": f"line {i}",
                }
                for i in range(min(n, STATE["lines"]))
            ]
        self.reply("\n".join(json.dumps(r) for r in rows) + "\n")


def oracle_rows(query, limit):
    """The fake alert log answers as the query says: its _msg regex, its severities, its stats."""
    rows = STATE["oracle"]
    if "stats by (service.instance.id) max(_time) v" in query:
        newest = {}
        for r in rows:
            name = r["service.instance.id"]
            newest[name] = max(newest.get(name, ""), r["_time"])
        return [{"service.instance.id": k, "v": v} for k, v in newest.items()]
    scoped = re.search(r'service\.instance\.id:="([^"]+)"', query)
    if scoped:
        rows = [r for r in rows if r["service.instance.id"] == scoped.group(1)]
    pattern = re.search(r'_msg:~("(?:\\.|[^"\\])*")', query)
    errors = "severity_text:in(WARN, ERROR)" in query
    if pattern:
        regex = re.compile(json.loads(pattern.group(1)))
        rows = [r for r in rows if regex.search(r["_msg"]) or (errors and r["severity_text"] != "INFO")]
    elif errors:
        rows = [r for r in rows if r["severity_text"] != "INFO"]
    if query.count("severity_text:in(WARN, ERROR)") > 1:  # the second filter of a cut answer
        rows = [r for r in rows if r["severity_text"] != "INFO"]
    for field in ("severity_text", "db.response.status_code"):
        if f"stats by ({field})" in query:
            values = [r.get(field, "") for r in rows]
            return [{field: v, "n": str(values.count(v))} for v in sorted(set(values))]
    return sorted(rows, key=lambda r: r["_time"], reverse=True)[:limit]


def entry(time_, msg, severity="INFO", instance="CDB19", code=""):
    """An alert log record (packs/oracledb-dg/otelcol.yaml)."""
    return {
        "_time": time_,
        "_msg": msg,
        "severity_text": severity,
        "db.response.status_code": code,
        "service.instance.id": instance,
    }


def pgbackrest_answer(query, limit):
    """The rows of STATE["pgbackrest"] a query of the pgBackRest search selects: each source in its own period, then
    the severity and the file of the filter."""
    clauses = re.findall(
        r'_time:\[([^,]+), ([^\]]+)\] (?:obenhub\.cluster\.name:="[^"]*" )?(service\.name:="pgbackrest"|'
        r"backend_type:=archive_command)",
        query,
    )
    severity = re.search(r"error_severity:(?:in\(([^)]*)\)|=(\w+))", query)
    wanted = (severity.group(1) or severity.group(2)).split(", ") if severity else None
    string = r'("(?:\\.|[^"\\])*")'
    group = re.search(
        rf"\(log\.file\.name:~{string} or !log\.file\.name:~{string} or log\.file\.name:~{string}\)", query
    )
    theirs, named_one, nobody = (json.loads(g) for g in group.groups()) if group else (None, None, None)
    file = re.search(rf"log\.file\.name:~{string}", query.replace(group.group(0), "") if group else query)
    rows = []
    for r in STATE["pgbackrest"]:
        name = r.get("log.file.name", "")
        if (
            group
            and r.get("service.name") == "pgbackrest"
            and not (re.search(theirs, name) or not re.search(named_one, name) or re.search(nobody, name))
        ):
            continue
        source = (
            'service.name:="pgbackrest"' if r.get("service.name") == "pgbackrest" else "backend_type:=archive_command"
        )
        in_a_clause = any(
            s == source and build.parse_time(lo) <= build.parse_time(r["_time"]) <= build.parse_time(hi)
            for lo, hi, s in clauses
        )
        if not in_a_clause or (wanted and r["error_severity"] not in wanted):
            continue
        if file and not re.search(json.loads(file.group(1)), name):
            continue
        rows.append(r)
    if "stats max(_time) v" in query:
        return [{"v": max((r["_time"] for r in rows), default="")}]
    for field in ("error_severity", "state_code"):
        if f"stats by ({field})" in query:
            found = [r.get(field, "") for r in rows]
            return [{field: v, "n": str(found.count(v))} for v in sorted(set(found))]
    return sorted(rows, key=lambda r: build.parse_time(r["_time"]), reverse=True)[:limit]


def backrest_row(time_, severity, msg, file="slice1-backup.log", host="db-1"):
    """A record of packs/pgbackrest/otelcol-log.yaml."""
    return {
        "_time": time_,
        "service.name": "pgbackrest",
        "service.instance.id": "pgbackrest",
        "log.file.name": file,
        "host.name": host,
        "error_severity": severity,
        "_msg": msg,
    }


def archive_row(time_, msg="[104]: archive-push command encountered error(s)"):
    """A record of archive_command from PostgreSQL's standard error (lab/slice1/otelcol/config.yaml)."""
    return {
        "_time": time_,
        "service.name": "postgresql",
        "service.instance.id": "pg-primary",
        "backend_type": "archive_command",
        "error_severity": "ERROR",
        "_msg": msg,
    }


def lock_row(
    time_, instance, role, pid, blocks="0", blocked_by="{}", wait="", xact="", statement="", cut="false", clause=""
):
    """A lock record as VictoriaLogs returns it (packs/postgresql/queries-locks.yaml): every value a string."""
    return {
        "_time": time_,
        "service.instance.id": instance,
        "postgresql.lock.role": role,
        "postgresql.pid": str(pid),
        "postgresql.lock.blocked_session.count": blocks,
        "postgresql.blocking.pids": blocked_by,
        "postgresql.blocking.wait_duration": wait,
        "postgresql.lock.transaction_age": xact,
        "postgresql.lock.truncated": cut,
        "postgresql.application_name": "head",
        "user.name": "postgres",
        "db.namespace": "postgres",
        "postgresql.state": "idle in transaction",
        "postgresql.lock.clause": clause,
        "db.query.text": statement,
    }


ORACLE_LOCK_ATTRIBUTES = (
    "oracledb.lock.role",
    "oracledb.sid",
    "oracledb.serial",
    "oracledb.lock.blocked_session.count",
    "oracledb.blocking.blocker.sid",
    "oracledb.lock.blocker_instance",
    "oracledb.blocking.blocker.root_sid",
    "oracledb.lock.root_blocker_instance",
    "oracledb.blocking.wait_duration",
    "oracledb.lock.transaction_age",
    "oracledb.lock.truncated",
    "oracledb.lock.object_id",
    "user.name",
    "db.namespace",
    "oracledb.status",
    "oracledb.program",
    "oracledb.module",
    "oracledb.event",
    "oracledb.wait_class",
    "oracledb.sql_id",
    "oracledb.lock.statement",
    "db.query.text",
    "oracledb.database.unique_name",
)
SQLPLUS = "sqlplus@ora-au-lab.lab.local (TNS V1-V3)"


def oracle_lock_row(time_, sid, serial, instance="CDB19", cluster="slice1", **attributes):
    """A record of packs/oracledb-dg/queries-locks.yaml as VictoriaLogs returns it: every value a string, "none" for
    no value. `attributes` replaces values by the last part of their name."""
    row = dict.fromkeys(ORACLE_LOCK_ATTRIBUTES, "none")
    row.update(
        {
            "oracledb.lock.role": "waiter",
            "oracledb.sid": str(sid),
            "oracledb.serial": str(serial),
            "oracledb.lock.blocked_session.count": "0",
            "oracledb.lock.truncated": "false",
            "user.name": "SYS",
            "db.namespace": "PDB19",
            "oracledb.status": "ACTIVE",
            "oracledb.program": SQLPLUS,
            "oracledb.module": SQLPLUS,
            "oracledb.database.unique_name": instance,
        }
    )
    names = {name.rsplit(".", 1)[1]: name for name in ORACLE_LOCK_ATTRIBUTES if name.startswith("oracledb.")}
    names |= {
        "role": "oracledb.lock.role",
        "blocks": "oracledb.lock.blocked_session.count",
        "blocker": "oracledb.blocking.blocker.sid",
        "root": "oracledb.blocking.blocker.root_sid",
        "statement": "oracledb.lock.statement",
        "text": "db.query.text",
        "user": "user.name",
        "container": "db.namespace",
    }
    for key, value in attributes.items():
        row[names[key]] = value
    return {"_time": time_, "service.instance.id": instance, "obenhub.cluster.name": cluster, **row}


def oracle_chain(time_="2026-12-11T11:31:20Z"):
    """Three sessions as recorded on the lab (19.33, 2026-12-31): an idle blocker, a waiter that blocks a third."""
    return [
        oracle_lock_row(
            time_,
            157,
            8358,
            role="blocker",
            blocks="1",
            transaction_age="21",
            status="INACTIVE",
            event="SQL*Net message from client",
            wait_class="Idle",
            sql_id="5x3frhf3zz6m1",
            statement="previous",
            text="update system.obenhub_try set v=? ? where id=?",
        ),
        oracle_lock_row(
            time_,
            154,
            13499,
            blocks="1",
            blocker="157",
            blocker_instance="1",
            root="157",
            root_blocker_instance="1",
            wait_duration="16",
            transaction_age="16",
            object_id="77908",
            event="enq: TX - row lock contention",
            wait_class="Application",
            statement="current",
            text="update system.obenhub_try set v=? ?",
        ),
        oracle_lock_row(
            time_,
            407,
            30249,
            blocker="154",
            blocker_instance="1",
            root="157",
            root_blocker_instance="1",
            wait_duration="11",
            object_id="77908",
            event="enq: TX - row lock contention",
            wait_class="Application",
            statement="current",
            text="update system.obenhub_try set v=? where id=?",
        ),
    ]


def beat(time_, cluster="slice1", count=0, truncated="false", start="2026-12-09T11:31:00Z"):
    return {
        "_time": time_,
        "obenhub.cluster.name": cluster,
        "obenhub.change.heartbeat": "true",
        "obenhub.change.period_start": start,
        "obenhub.change.period_count": str(count),
        "obenhub.change.period_truncated": truncated,
    }


def change_row(
    applied,
    version="2.0",
    summary="one transaction",
    cluster="slice1",
    author="mira.kaya",
    collected="2026-12-11T11:31:00Z",
    previous="",
):
    """A change record as VictoriaLogs returns it (agent/README.md, "Change records")."""
    return {
        "_time": collected,
        "_msg": f"inventory-sync changed to version {version} ({author}): {summary}",
        "deployment.id": version,
        "obenhub.cluster.name": cluster,
        "obenhub.change.applied_at": applied,
        "obenhub.change.component": "inventory-sync",
        "obenhub.change.version": version,
        **({"obenhub.change.previous_version": previous} if previous else {}),
        "obenhub.change.author": author,
        "obenhub.change.link": f"changes/inventory-sync-{version}.sql",
    }


def sequence_row(time_, name, share, database="app"):
    return {
        "_time": time_,
        "obenhub.cluster.name": "slice1",
        "service.instance.id": "pg-primary",
        "db.namespace": database,
        "postgresql.sequence.schema": "public",
        "postgresql.sequence.name": name,
        "postgresql.sequence.column": "t.id",
        "postgresql.sequence.utilization": str(share),
        "postgresql.sequence.truncated": "false",
    }


FROM_READING, UNTIL_READING = "2026-12-11T11:25:00Z", "2026-12-11T11:31:00Z"  # first firing 11:31:15, `for:` 6m
JOB = "INSERT INTO obenhub_newt SELECT g, md5(g::text) FROM generate_series($1, $2) g"


def wal_row(time_, query_id, written, statement=JOB, calls=1, images=0, since="2026-12-11T10:00:00.000000Z", **kw):
    """A record of queries-wal.yaml as VictoriaLogs returns it: every value a string."""
    return {
        "_time": time_,
        "obenhub.cluster.name": "slice1",
        "service.instance.id": "pg-primary",
        "db.namespace": "postgres",
        "postgresql.queryid": query_id,
        "db.query.text": statement,
        "postgresql.statement.wal.written": str(written),
        "postgresql.statement.wal.full_page_images": str(images),
        "postgresql.statement.calls": str(calls),
        "postgresql.statement.entries": "1",
        "postgresql.statement.stats_since": since,
        "postgresql.statement.latest_stats_since": since,
        "postgresql.statement.own_stats_since": "true",
        "postgresql.statement.wal.truncated": "false",
        **kw,
    }


def ddl_row(second, query, line=1, session="6b30.1", instance="pg-primary", prefix="statement", minute=30):
    """A log_statement line as VictoriaLogs returns it (field names read from slice1, 2026-12-27)."""
    return {
        "_time": f"2026-12-11T11:{minute:02d}:{second:02d}.000Z",
        "_msg": f"{prefix}: {query}",
        "obenhub.cluster.name": "slice1",
        "service.instance.id": instance,
        "user": "postgres",
        "dbname": "postgres",
        "application_name": "psql",
        "session_id": session,
        "line_num": str(line),
    }


def ddl_error(second, query, line, session="6b30.1", instance="pg-primary", code="55006", minute=30):
    return {
        "_time": f"2026-12-11T11:{minute:02d}:{second:02d}.000Z",
        "statement": query,
        "obenhub.cluster.name": "slice1",
        "service.instance.id": instance,
        "session_id": session,
        "line_num": str(line),
        "state_code": code,
    }


RENAME = "ALTER DATABASE invoices_1211113000 RENAME TO invoices_1211113000_old"


def validate(path):
    tool = shutil.which("check-jsonschema")
    if not tool:
        raise AssertionError("check-jsonschema is not on PATH: run through `mise run agent:event-test`")
    done = subprocess.run([tool, "--schemafile", str(SCHEMA), str(path)], capture_output=True, text=True, check=False)
    return done.returncode == 0, done.stdout + done.stderr


class MaskTest(unittest.TestCase):
    """sqlmask.py: (input, output), PostgreSQL and Oracle."""

    CASES = (
        ("SELECT 'it''s S'", "SELECT ?"),
        ("SELECT E'a\\'S', e'b\\\\'", "SELECT ?, ?"),
        ("SELECT $$S$$, $tag$ S $$ S $tag$, $1", "SELECT ?, ?, $1"),
        ("SELECT B'101', X'1F', N'S', n'S', U&'d!0061t' UESCAPE '!'", "SELECT ?, ?, ?, ?, ? UESCAPE ?"),
        ("SELECT q'[it's S]', q'{S}', q'!S!', NQ'<S>'", "SELECT ?, ?, ?, ?"),
        ("SELECT 1, 1.5e-3, .5, 1_000, 0x1F, 2f FROM t", "SELECT ?, ?, ?, ?, ?, ? FROM t"),
        ("WHERE a = -5 AND b IN (-1, - 2) AND c - 3 > x", "WHERE a = ? AND b IN (?,  ?) AND c - ? > x"),
        (
            'SELECT "Col 1", stock_levels2.a3, v$database FROM s1.t2',
            'SELECT "Col 1", stock_levels2.a3, v$database FROM s1.t2',
        ),
        ("SELECT '5'::int4, x::numeric(10,2), 'r'::regclass", "SELECT ?::int4, x::numeric(10,2), ?::regclass"),
        ("WHERE id = :1 AND n = :name", "WHERE id = :1 AND n = :name"),
        ("SELECT 1 /* a /* S */ b */ -- S\nFOR UPDATE NOWAIT", "SELECT ? /* ? */ -- ?\nFOR UPDATE NOWAIT"),
        ("SELECT a FROM t WHERE b = 'S cut", "SELECT a FROM t WHERE b = ?"),
        ("SELECT /* S cut", "SELECT ?"),
        ("SELECT $x$ S cut", "SELECT ?"),
        ("SELECT \"a, 'S'", "SELECT ?"),
        ("SELECT 'it\\'s S'", "SELECT ?"),  # standard_conforming_strings off: to the end
        ("SELECT q'[S cut", "SELECT ?"),
        ("ALTER SYSTEM SET work_mem = '64MB'", "ALTER SYSTEM SET work_mem = '64MB'"),
        (
            "ALTER DATABASE d SET statement_timeout = 5000; SELECT 7",
            "ALTER DATABASE d SET statement_timeout = 5000; SELECT ?",
        ),
        ("ALTER ROLE r SET password_encryption = 'md5'", "ALTER ROLE r SET password_encryption = 'md5'"),
        ("ALTER SYSTEM SET ssl_passphrase_command = 'echo S'", "ALTER SYSTEM SET ssl_passphrase_command = ?"),
        ("ALTER SYSTEM SET my.api_key = 'S'", "ALTER SYSTEM SET my.api_key = ?"),
        ("ALTER TABLE t ALTER c SET DEFAULT 'S'", "ALTER TABLE t ALTER c SET DEFAULT ?"),
        ("SET app.user = 'S'", "SET app.user = ?"),
        ("SELECT `S`", sqlmask.UNREADABLE),
        ("SELECT 'a' \x00", sqlmask.UNREADABLE),
    )

    def test_cases(self):
        for text, want in self.CASES:
            out, count = sqlmask.mask(text, oracle="$database" in text or ":1" in text)
            self.assertEqual(out, want, text)
            self.assertEqual(count > 0, out != text, text)
            if want != sqlmask.UNREADABLE:
                self.assertEqual(
                    sqlmask.mask(out, oracle="$database" in text or ":1" in text), (out, 0), f"not idempotent: {text}"
                )

    def test_messages_without_a_statement_are_unchanged(self):
        for text in (
            "process 19198 still waiting for ShareLock on transaction 12423513 after 1000.063 ms",
            'parameter "work_mem" changed to "8MB"',
            "checkpoint complete: wrote 51 buffers (0.3%)",
            'sequence "orders_id_seq" reached 2147483647',
            'update or delete on table "a" violates foreign key constraint "b" on table "c"',
            "Thread 1 advanced to log sequence 38 (LGWR switch)",
            "inventory-sync changed to version 2.0: Stock sync applies the whole update in one transaction.",
            "Completed: ALTER DATABASE CLOSE NORMAL",
        ):
            self.assertEqual(sqlmask.mask_message(text), (text, 0), text)

    def test_identified_by_in_every_event(self):
        self.assertEqual(build.Redactor().text("CREATE USER u IDENTIFIED BY S3"), "CREATE USER u IDENTIFIED BY ***")

    def test_linear_on_long_input(self):
        for unit in ("'", '"', "/*", "$a$", "q'[", "a.", "1", "statement: ", "\\", "-- ", ")=("):
            started = time.process_time()
            sqlmask.mask_message((unit * 5000)[:4096], oracle=True)
            self.assertLess(time.process_time() - started, 2, unit)


class AuditTest(unittest.TestCase):
    """Reproducers of the two audits of the literal masking, through Redactor.tree as build_event calls it."""

    STATEMENT = "blocking_sessions.sessions.statement"
    LINE = "logs.lines.message"
    CHANGE = "recent_changes.message"
    RECORD = build.RECORD_MESSAGE

    def red(self, text, path, oracle=False):
        return build.Redactor(oracle=oracle).tree(text, tuple(path.split(".")))

    def gone(self, texts, path=LINE, oracle=False):
        for text in texts:
            out = self.red(text, path, oracle)
            self.assertNotIn("PLANT", out, f"{text!r} -> {out!r}")

    def exact(self, cases, path=LINE, oracle=False):
        for text, want in cases:
            self.assertEqual(self.red(text, path, oracle), want, text)

    def test_only_the_line_of_an_alter_set_keeps_its_values(self):
        for head in ("", "PDB19(3):"):
            for tail in (
                "SELECT 'PLANTED'",
                "ALTER DATABASE LINK l CONNECT TO 'PLANTED'",
                "SET app.ssn = 'PLANTED'",
                ", x = 'PLANTED'",
            ):
                text = f"{head}ALTER SYSTEM SET log_archive_dest_1='ok'\n{tail}"
                out = self.red(text, self.LINE, oracle=True)
                self.assertNotIn("PLANT", out, text)
                self.assertIn("log_archive_dest_1='ok'", out, text)

    def test_a_comment_over_a_line_end_does_not_carry_the_exception(self):
        out = self.red("ALTER SYSTEM SET a='1' /*\n*/ SELECT 'PLANTED'", self.LINE, oracle=True)
        self.assertNotIn("PLANT", out)
        self.exact((("Completed: ALTER SYSTEM SET a='ok'",) * 2,), oracle=True)

    def test_more_commands_that_begin_a_line(self):
        self.gone(
            (
                "values ('PLANTED')",
                "explain analyze select 'PLANTED'",
                "EXPLAIN (ANALYZE, BUFFERS) SELECT 'PLANTED'",
                "PREPARE q (int) AS SELECT 'PLANTED'",
                "execute <unnamed>: SELECT 'PLANTED'",
            )
        )
        self.exact((("explain the values of the pool",) * 2,))

    def test_a_quote_inside_an_sql_statement_context_does_not_end_it(self):
        text = 'SQL statement "SELECT 1 -- end quote "\nWHERE a = \'PLANTED\'"\nPL/pgSQL function f() line 3'
        out = self.red(text, self.LINE)
        self.assertNotIn("PLANT", out)
        self.assertTrue(out.endswith("PL/pgSQL function f() line 3"), out)

    def test_migration_statements_in_a_change_record(self):
        self.gone(
            (
                "CREATE INDEX CONCURRENTLY i ON t (a) WHERE b = 'PLANTED';",
                "CREATE TABLE IF NOT EXISTS t (c text DEFAULT 'PLANTED');",
                "ALTER TABLE IF EXISTS t ALTER COLUMN c SET DEFAULT 'PLANTED';",
                "CREATE OR REPLACE FUNCTION f() RETURNS int LANGUAGE sql AS $$ select 'PLANTED' $$",
                "DELETE FROM users u WHERE mail = 'PLANTED'",
            ),
            self.CHANGE,
        )

    def test_commands_that_begin_a_line(self):
        self.gone(
            (
                "WITH RECURSIVE t AS (SELECT 'PLANTED') SELECT 1",
                "WITH t(a) AS (SELECT 'PLANTED') SELECT 1",
                "with t as materialized (select 'PLANTED') select 1",
                "update t a set x='PLANTED'",
                "  SELECT 'PLANTED'",
                "/* app:x */ SELECT * FROM t WHERE a='PLANTED'",
                "(select 'PLANTED')",
                "INSERT /*+ APPEND */ INTO t VALUES ('PLANTED')",
                "duration: 12.3 ms  plan:\nQuery Text: SELECT 'PLANTED'",
            )
        )
        head = "ORA-01555 caused by SQL statement below (SQL ID: 4jd, Query Duration=905 sec, SCN: 0x1):\n"
        self.gone(
            (
                head + "update accounts a set pin='PLANTED' where id=7",
                head + "/* app */ select * from t where ssn='PLANTED'",
                head + "with x(a) as (select 'PLANTED' from dual) select * from x",
                head + "lock_it('PLANTED')",
                "ORA-00001 signalled\nINSERT /*+ APPEND */ INTO t VALUES ('PLANTED')",
            ),
            oracle=True,
        )

    def test_user_mappings_options_and_secret_names(self):
        self.gone(
            (
                "ALTER USER MAPPING FOR app SERVER s OPTIONS (SET account_key 'PLANTED')",
                "ALTER USER MAPPING FOR app SERVER s OPTIONS (SET private_key 'PLANTED')",
                "ALTER DATABASE d SET x.y = 'a' OPTIONS (k 'PLANTED')",
                "ALTER SYSTEM SET password_encryption_key = 'PLANTED'",
            ),
            self.STATEMENT,
        )
        self.exact([("ALTER ROLE r SET password_encryption = 'md5'",) * 2], self.STATEMENT)

    def test_regions_of_a_message_end(self):
        self.exact(
            (
                (
                    'SQL statement "SELECT \'PLANTED\' AS "Col"\nFROM t"\nPL/pgSQL function f(int) line 3',
                    'SQL statement "SELECT ? AS "Col"\nFROM t"\nPL/pgSQL function f(int) line 3',
                ),
                (
                    "Process 101: UPDATE t SET a=1 WHERE id=2\nProcess 202: UPDATE t SET a = 'PLANTED'",
                    "Process 101: UPDATE t SET a=? WHERE id=?\nProcess 202: UPDATE t SET a = ?",
                ),
                (
                    "Process 101: SELECT 'abc\nProcess 202: UPDATE t SET a = 'PLANTED' WHERE id=1",
                    "Process 101: SELECT ?\nProcess 202: UPDATE t SET a = ? WHERE id=?",
                ),
                (
                    "statement: SELECT 'a\nstatement: SELECT 'PLANTED'",
                    "statement: SELECT ?\nstatement: SELECT ?",
                ),
                (
                    "statement: SELECT 1\nHINT:  Perhaps you meant column 2 of table t3.",
                    "statement: SELECT ?\nHINT:  Perhaps you meant column 2 of table t3.",
                ),
                (
                    "statement: ALTER SYSTEM SET work_mem = '4MB'\nLOG:  checkpoint of 'x'",
                    "statement: ALTER SYSTEM SET work_mem = '4MB'\nLOG:  checkpoint of ?",
                ),
            )
        )
        self.exact(
            (
                (
                    "ALTER SYSTEM SET x='a'\nALTER DATABASE LINK l CONNECT TO 'PLANTED'",
                    "ALTER SYSTEM SET x='a'\nALTER DATABASE LINK l CONNECT TO ?",
                ),
                ("ALTER SYSTEM SET x='a'\nnote 'PLANTED'", "ALTER SYSTEM SET x='a'\nnote ?"),
                ("ALTER SYSTEM SET a='1'\n  SCOPE=BOTH SID='*'", "ALTER SYSTEM SET a='1'\n  SCOPE=BOTH SID=?"),
                (
                    "ALTER DATABASE OPEN\nORA-01110: data file 1: '/u01/system01.dbf'",
                    "ALTER DATABASE OPEN\nORA-01110: data file 1: '/u01/system01.dbf'",
                ),
            ),
            self.CHANGE,
            oracle=True,
        )

    def test_a_line_that_looks_like_a_boundary_inside_a_literal(self):
        self.gone(
            (
                "statement: SELECT /* \nstatement: PLANTED */ 1",
                "statement: SELECT E'\nprocess 1: PLANTED'",
                "statement: SELECT 'a\nDETAIL: PLANTED'",
                "statement: SELECT 'a\nDETAIL: x\nPLANTED'",
                "statement: ALTER TA\nSQL statement \"SELECT E'PLANTED;'\"",
                "statement: SELECT 'password\nSELECT 'PLANTED'",
            )
        )
        self.gone(("SELECT 'a\nORA-1 PLANTED'",), oracle=True)

    def test_standard_conforming_strings_off(self):
        self.gone(
            (
                r"SELECT 'a\'' , 'PLANTED'",
                r"SELECT 'it\'s', 'PLANTED'",
                r"SELECT 'x\'', 'PLANTED', 'y'",
                r"SELECT B'a\'' , 'PLANTED'",
            ),
            self.STATEMENT,
        )

    def test_binds_and_comments_of_each_engine(self):
        self.exact([("SELECT arr[1:5] FROM t", "SELECT arr[?:?] FROM t")], self.STATEMENT)
        self.exact([("SELECT :1, :name /* /* a */ x", "SELECT :1, :name /* ? */ x")], self.LINE, oracle=True)
        for text, want in (
            ("CAST(a AS numeric(10,2))", "CAST(a AS numeric(10,2))"),
            ("a::pg_catalog.numeric(10,2)", "a::pg_catalog.numeric(10,2)"),
            ("SELECT b AS values (31337)", "SELECT b AS values (?)"),
        ):
            self.assertEqual(sqlmask.mask(text)[0], want)

    def test_row_values(self):
        self.exact(
            (
                ("Key (url)=(?k=PLANTED) already exists.", "Key (url)=(?) already exists."),
                ("Failing row contains (***, PLANTED).", "Failing row contains (?)."),
                ("Key (a)=(x) is PLANTED) already exists.", "Key (a)=(?) already exists."),
                (
                    "Key (a)=(PLANTED) conflicts with existing key (a)=(PLANTED2).",
                    "Key (a)=(?) conflicts with existing key (a)=(?).",
                ),
                ("Failing row contains (***",) * 2,
                ("Key (a)=(?) already exists.",) * 2,
            )
        )

    def test_prose_of_a_change_record_needs_a_whole_sql_shape(self):
        prose = (
            "Select new pool size 50 for the customer's service, 2024.10 release",
            "Create index on orders(customer_id) - ticket ABC-123, build 4.5.1",
            "Update pool settings of service 2",
            "Grant the team access, 3 people",
            "With version 2.0 as agreed",
        )
        self.exact([(t, t) for t in prose], self.RECORD)
        self.gone(
            (
                "SELECT * FROM t WHERE a='PLANTED'",
                "update t set a = 'PLANTED'",
                "INSERT INTO t (a) VALUES ('PLANTED')",
                "ALTER TABLE t ALTER c SET DEFAULT 'PLANTED'",
                "ALTER ROLE r IDENTIFIED BY PLANTED",
                "statement: SELECT 'PLANTED'",
            ),
            self.RECORD,
        )
        # in a log line, in doubt, it is masked
        self.assertNotIn("50", self.red(prose[0], self.LINE))


class CollectorMaskTest(unittest.TestCase):
    """transform/obenhub-postgresql-cut-secrets of the postgresql pack: its statements as they stand in the pack's
    fragment, applied in order (scripts/check-otelcol-fragments.py holds the labs and the cnpg pack to them). The
    regexes use RE2 syntax that Python reads the same way but for `$`, the end of the text."""

    def setUp(self):
        self.config = (build.ROOT / "packs" / "postgresql" / "otelcol.yaml").read_text(encoding="utf-8")
        string = r'("(?:\\.|[^"\\])*")'
        statement = re.compile(
            rf'^replace_pattern\(log\.(body|attributes\["\w+"\]), {string}, {string}\)(?: where IsString\(log\.body\))?$'
        )
        lines = re.findall(r"^          - \|-\n            (.*)$", self.config, re.MULTILINE)
        unparsed = 'set(log.body, "unparsed log line ***[cut]") where log.attributes["error_severity"] == nil'
        self.assertEqual(lines[0], unparsed)  # first: the cut rules below see its text only
        del lines[0]

        def regex(quoted):
            # the Collector reads $$ as $; OTTL reads the string
            text = re.sub(r"(?<!\\)\$(?=[)|]|$)", r"\\Z", json.loads(quoted).replace("$$", "$"))
            return text.replace("(?is)", "(?ais)")

        self.body, self.attributes = [], {}
        for line in lines:
            field, pattern, replacement = statement.match(line).groups()
            rule = (regex(pattern), json.loads(replacement).replace("$$", "$").replace("${1}", r"\g<1>"))
            if field == "body":
                self.body.append(rule)
            else:
                self.attributes[field.split('"')[1]] = rule

    def masked(self, field, value):
        rules = self.body if field == "body" else [self.attributes[field]] if field in self.attributes else []
        for pattern, replacement in rules:
            value = re.sub(pattern, replacement, value)
        return value

    def test_cnpg_error_is_cut_at_credentials_and_keeps_plain_urls(self):
        pack = (build.ROOT / "packs" / "cnpg" / "otelcol.yaml").read_text(encoding="utf-8")
        rule = re.search(r'replace_pattern\(log\.attributes\["error"\], ("(?:\\.|[^"\\])*"), ("[^"]*")\)', pack)
        pattern = json.loads(rule[1])
        replacement = json.loads(rule[2]).replace("$${1}", r"\g<1>").replace("$${2}", r"\g<2>")
        for text, kept in [
            ("dial postgres://u:SECRET@host/db: refused", "dial postgres://***[cut]"),
            ("dial postgres://u@srv:SEC/RET@host/db: refused", "dial postgres://***[cut]"),
            ("dial redis://SECRET@host/0: refused", "dial redis://***[cut]"),
            ("record: ALTER ROLE r PASSWORD 'SECRET'", "record: ALTER ROLE r PASSWORD***[cut]"),
            *(
                (w, w)
                for w in (
                    'Get "https://10.96.0.1:443/apis/x": dial tcp 10.96.0.1:443: i/o timeout',
                    "while archiving to s3://bucket/pg: exit status 4, permission denied",
                )
            ),
        ]:
            with self.subTest(text=text):
                self.assertEqual(re.sub(pattern, replacement, text), kept)

    def test_text_is_cut_after_a_secret_word_and_nothing_else(self):
        # (statement, what leaves the Collector); every secret holds SECRET
        cut = "***[cut]"
        cases = [
            (
                "ALTER ROLE r PASSWORD ''; DROP TABLE keepme1; CREATE TABLE t(a text DEFAULT '');",
                "ALTER ROLE r PASSWORD",
            ),
            ("UPDATE users SET password = '' WHERE id = 1; DROP TABLE keepme2;", "UPDATE users SET password"),
            (
                "CREATE SUBSCRIPTION s CONNECTION 'password=''ab SECRET'' host=h' PUBLICATION p",
                "CREATE SUBSCRIPTION s CONNECTION 'password",
            ),
            (
                "ALTER SYSTEM SET primary_conninfo = 'password=''SECRET'''",
                "ALTER SYSTEM SET primary_conninfo = 'password",
            ),
            (
                "CREATE SUBSCRIPTION s CONNECTION 'postgresql://repl:pa''ss?#SECRET@h/db' PUBLICATION p",
                "CREATE SUBSCRIPTION s CONNECTION 'postgresql://",
            ),
            ("ALTER ROLE r PASSWORD 'abc'\n'SECRET'", "ALTER ROLE r PASSWORD"),
            ("CONNECTION 'host=h password=ab''SECRET'", "CONNECTION 'host=h password"),
            ("CONNECTION 'host=h password=ab\\ SECRET'", "CONNECTION 'host=h password"),
            ("CONNECTION 'host=h password=***SECRET'", "CONNECTION 'host=h password"),
            ("ALTER ROLE r PASSWORD /* a /* b */ c */ 'SECRET'", "ALTER ROLE r PASSWORD"),
            (
                "CREATE FUNCTION f() RETURNS void LANGUAGE sql AS 'ALTER ROLE r PASSWORD E''SECRET'''",
                "CREATE FUNCTION f() RETURNS void LANGUAGE sql AS 'ALTER ROLE r PASSWORD",
            ),
            ("ALTER ROLE r PASSWORD 'a\\'; ALTER ROLE r PASSWORD 'SECRET'", "ALTER ROLE r PASSWORD"),
            ("ALTER ROLE r PASSWORD $$SECRET$$", "ALTER ROLE r PASSWORD"),
            ("OPTIONS (user 'u', password 'SECRET')", "OPTIONS (user 'u', password"),
            (
                "CREATE USER MAPPING FOR u SERVER s OPTIONS (sslpassword 'SECRET')",
                "CREATE USER MAPPING FOR u SERVER s OPTIONS (sslpassword",
            ),
            ("CREATE ROLE r ENCRYPTED/**/PASSWD'SECRET'", "CREATE ROLE r ENCRYPTED/**/PASSWD"),
            ("SELECT set_config('app.client_secret', 'SECRET', false)", "SELECT set_config('app.client_secret"),
            ("ALTER TABLE users ADD COLUMN password text; DROP TABLE x", "ALTER TABLE users ADD COLUMN password"),
        ]
        whole = [
            "ALTER DATABASE a RENAME TO b",
            "ALTER TABLE users DROP COLUMN password",  # ends at the word: nothing to cut
            "ALTER TABLE t DROP COLUMN old_passwords",
        ]
        heads = (
            "statement: ",
            "execute s1: ",
            "duration: 3.1 ms  statement: ",
            "execute fetch from c/p: ",
            "AUDIT: SESSION,1,1,ROLE,ALTER ROLE,,,",  # pgaudit
            "duration: 3.1 ms  plan:\nQuery Text: ",  # auto_explain
        )
        for statement, kept in [*((s, k + cut) for s, k in cases), *((w, w) for w in whole)]:
            for head in heads:
                got = self.masked("body", head + statement)
                self.assertEqual(got, head + kept)
                self.assertEqual(self.masked("body", got), got)  # a cut text does not change again
            for key in ("statement", "internal_query", "context", "detail", "hint"):
                self.assertEqual(self.masked(key, statement), kept)
                self.assertEqual(self.masked(key, kept), kept)
        # the word is looked for in the statement or the value, not in the text around it
        audit = "AUDIT: SESSION,1,1,DDL,DROP TABLE,TABLE,public.t,DROP TABLE t,<not logged>"
        plan = "duration: 3.1 ms  plan:\nQuery Text: SELECT 1\nResult  (cost=0.00..0.01 rows=1 width=4)"
        for text, expected in [
            (audit, audit),
            (plan, plan),
            ("execute reset_password: DROP TABLE orders", "execute reset_password: DROP TABLE orders"),
            (
                "execute reset_password: ALTER ROLE r PASSWORD 'SECRET'",
                "execute reset_password: ALTER ROLE r PASSWORD***[cut]",
            ),
            ("execute s:1: ALTER ROLE r PASSWORD 'SECRET'", "execute s:1: ALTER ROLE r PASSWORD***[cut]"),
            ("execute a\nb: ALTER ROLE r PASSWORD\n'SECRET'", "execute a\nb: ALTER ROLE r PASSWORD***[cut]"),
            (
                "duration: 3.1 ms  execute reset_password: ALTER ROLE r PASSWORD 'SECRET'",
                "duration: 3.1 ms  execute reset_password: ALTER ROLE r PASSWORD***[cut]",
            ),
            ('parameter "password_encryption" changed to "md5"', 'parameter "password_encryption" changed to "md5"'),
            (
                'parameter "primary_conninfo" changed to "host=h password=SECRET"',
                'parameter "primary_conninfo" changed to "host=h password***[cut]',
            ),
            ('parameter "app.password" changed to "SECRET"', 'parameter "app.password" changed to "***[cut]'),
            ('parameter "secrets.api" changed to "SECRET"', 'parameter "secrets.api" changed to "***[cut]'),
            ('parameter "app.name" changed to "kept"', 'parameter "app.name" changed to "kept"'),
        ]:
            got = self.masked("body", text)
            self.assertEqual(got, expected)
            self.assertEqual(self.masked("body", got), got)
        for key in ("user", "dbname", "application_name"):
            self.assertEqual(self.masked(key, "secret-app"), "secret-app")
        for message in ('password authentication failed for user "x"', 'connection to "postgres://u:x@h" failed'):
            self.assertEqual(self.masked("body", message), message)

    def test_slice1_logs_ddl_and_its_scripts_keep_secrets_and_harness_statements_out(self):
        slice1 = build.ROOT / "lab" / "slice1"
        self.assertIn("  - log_statement=ddl\n", (slice1 / "compose.yaml").read_text(encoding="utf-8"))
        for script in [*slice1.glob("scenarios/**/*.sh"), *slice1.glob("postgres/*.sh")]:
            text = script.read_text(encoding="utf-8")
            sends = re.findall(r"(?:CREATE|ALTER) (?:ROLE|SUBSCRIPTION)[^\n]*(?:PASSWORD|CONNECTION) ['%:]", text)
            if sends:
                self.assertRegex(text, r"SET log_statement = (?:'none'|\\047none\\047)", script.name)
        quiet = (slice1 / "scenarios" / "lib.sh").read_text(encoding="utf-8").split("psql_quiet() {")[1].split("\n}")[0]
        self.assertIn("-c log_statement=none", quiet)
        fault = (slice1 / "scenarios" / "lib.sh").read_text(encoding="utf-8").split("psql_fault() {")[1].split("\n}")[0]
        self.assertNotIn("log_statement", fault)
        dropped = (slice1 / "scenarios" / "dropped-index.sh").read_text(encoding="utf-8")
        self.assertRegex(dropped, r'psql_fault [^\n]*"DROP INDEX order_lines_product_id_idx"')
        self.assertIn('_msg:=\\"statement: DROP INDEX order_lines_product_id_idx\\"', dropped)

    def test_every_postgresql_log_pipeline_masks(self):
        cut = "transform/obenhub-postgresql-cut-secrets"
        self.assertIn(f"processors: [memory_limiter/obenhub, {cut}, resource/obenhub-postgresql,", self.config)
        slice1 = (build.ROOT / "lab" / "slice1" / "otelcol" / "config.yaml").read_text(encoding="utf-8")
        for name in ("primary", "standby", "subscriber"):
            self.assertIn(f"processors: [memory_limiter, transform/cut-secrets, resource/{name}, batch]", slice1)


class BuildTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = HTTPServer(("127.0.0.1", 0), Fake)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()
        cls.base = f"http://127.0.0.1:{cls.server.server_port}"
        cls.env = {"VM": cls.base, "VL": cls.base, "VMALERT": cls.base + "/a", "VMALERT_LOGS": cls.base + "/b"}
        cls.tmp = tempfile.TemporaryDirectory()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.tmp.cleanup()

    def setUp(self):
        QUERIES.clear()
        STATE.update(
            secret=None,
            instance="pg-primary",
            changes=0,
            locks=[],
            clusters=[],
            deployments=[],
            sequences=[],
            wal=[],
            wal_total=1_000_000,
            logged=True,
            filesystem=True,
            volumes=[],
            stanza="",
            unlabelled=False,
            beats=[],
            database=None,
            alerts_of_databases=[],
            extra_rows=[],
            series=1,
            points=5,
            lines=3,
            resolved=True,
            alertname="PostgresBlockedSessions",
            generators=[],
            service="postgresql",
            cluster="slice1",
            oracle=[],
            requests=[],
            ddl=[],
            ddl_errors=[],
            pgbackrest=[],
            pgbouncer=[],
        )

    def event(self, **kw):
        ep = build.Endpoints(self.env)
        event = build.build_event(
            ep,
            kw.get("lab", "slice1"),
            STATE["alertname"],
            kw.get("instance", "pg-primary"),
            kw.get("at", AT),
            kw.get("now", NOW),
        )
        path = Path(self.tmp.name) / f"event-{len(QUERIES)}.json"
        path.write_text(json.dumps(event), encoding="utf-8")
        ok, out = validate(path)
        self.assertTrue(ok, out)
        return event

    # `application`: the first firing is 11:31:15, the rule's `for:` 30 s, the event's time 11:31:22

    def application(self, *series, **kw):
        STATE["requests"] = list(series)
        return self.event(**kw)["application"]

    def test_application_rates_of_each_service_and_route(self):
        got = self.application(counted("/orders", 2, "POST"), counted("/orders/{id}", 1))
        self.assertEqual(got["query"], '{"http.server.request.duration_count","obenhub.cluster.name"="slice1"}')
        self.assertEqual(got["windows"]["usual"], {"from": "2026-12-11T10:30:45Z", "to": "2026-12-11T11:30:45Z"})
        self.assertEqual(got["windows"]["before_firing"]["from"], "2026-12-11T11:26:15Z")
        (service,) = got["services"]
        self.assertEqual((service["namespace"], service["name"]), ("obenhub-lab", "order-api"))
        self.assertEqual(service["last"], {"requests_per_second": 3.0, "error_share": 0.0})
        self.assertEqual(service["before_firing"], {"requests_per_second": 3.0, "error_share": 0.0})
        self.assertEqual((service["usual_requests_per_second"], service["stopped"]), (3.0, False))
        self.assertEqual(service["last_report"], "2026-12-11T11:31:20Z")  # nothing after the event's time
        self.assertEqual(
            [(r["method"], r["route"], r["last"]["requests_per_second"]) for r in service["routes"]],
            [("POST", "/orders", 2.0), ("GET", "/orders/{id}", 1.0)],
        )
        self.assertEqual((got["truncated"], service["routes_truncated"]), (False, False))
        self.assertIn("one that hangs is in no number here", got["statement"])
        self.assertIn("can still hold requests from before they stopped", got["statement"])
        self.assertEqual((service["no_request_since"], service["routes"][0]["no_request_since"]), (None, None))
        self.assertNotIn("No request to", got["statement"])

    def test_application_usual_rate_is_the_median_of_the_5_minute_rates(self):
        def rate(t):  # 9 requests a second in two of the twelve intervals of the hour, 2 else
            return 9 if epoch("2026-12-11T10:40:00Z") < t <= epoch("2026-12-11T10:50:00Z") else 2

        (service,) = self.application(counted(rate=rate))["services"]
        self.assertEqual(service["usual_requests_per_second"], 2.0)

    def test_application_usual_rate_needs_three_intervals(self):
        (service,) = self.application(counted(start="2026-12-11T11:21:00Z"))["services"]
        self.assertEqual((service["usual_requests_per_second"], service["stopped"]), (None, False))
        self.assertEqual(service["before_firing"]["requests_per_second"], 1.0)
        (service,) = self.application(counted(start="2026-12-11T11:15:00Z"))["services"]
        self.assertEqual(service["usual_requests_per_second"], 1.0)

    def test_application_stopped_routes_are_zero_and_named(self):
        got = self.application(
            counted("/orders", until("2026-12-11T11:29:00Z", 2), "POST"), counted("/products/{id}", 1)
        )
        (service,) = got["services"]
        stopped, other = service["routes"]
        self.assertEqual((stopped["route"], stopped["stopped"]), ("/orders", True))
        self.assertEqual(stopped["last"], {"requests_per_second": 0.0, "error_share": None})
        self.assertEqual(stopped["usual_requests_per_second"], 2.0)
        self.assertLess(stopped["before_firing"]["requests_per_second"], 2.0)
        self.assertEqual((other["stopped"], service["stopped"]), (False, False))
        self.assertEqual(stopped["no_request_since"], "2026-12-11T11:29:00Z")
        self.assertIn(
            "No request to POST /orders of order-api ended since 2026-12-11T11:29:00Z (140 s before the last "
            "report); usual are 2.0 a second.",
            got["statement"],
        )
        self.assertNotIn("No request to order-api ended", got["statement"])

    def test_application_service_without_requests_is_stopped(self):
        (service,) = self.application(counted(rate=until("2026-12-11T11:29:00Z", 2)))["services"]
        self.assertEqual((service["stopped"], service["last"]["requests_per_second"]), (True, 0.0))

    def test_application_error_share_and_an_error_series_that_appears(self):
        # the first 503 of a route make a new series: its first value counts, the process was reporting before
        got = self.application(
            counted(rate=1),
            counted(rate=0, status="503", start="2026-12-11T11:30:00Z", first=60),
            at=build.parse_time("2026-12-11T11:31:20Z"),  # a report: the windows are covered to their ends
        )
        (service,) = got["services"]
        (route,) = service["routes"]
        self.assertEqual(service["last"]["error_share"], round(60 / 180, 4))
        self.assertEqual(route["last"], service["last"])
        self.assertEqual(route["last"]["requests_per_second"], 1.5)
        self.assertEqual(service["before_firing"]["error_share"], round(60 / 360, 4))

    def test_application_first_value_of_a_process_that_starts_is_not_counted(self):
        # a counter seen for the first time holds what was counted before anyone looked
        got = self.application(counted(rate=1, start="2026-12-11T11:20:00Z", first=100_000))
        (service,) = got["services"]
        self.assertEqual(service["last"]["requests_per_second"], 1.0)
        self.assertEqual(service["before_firing"]["requests_per_second"], 1.0)

    def test_application_counter_that_starts_again_is_no_rate(self):
        got = self.application(counted(rate=2, first=50_000, restart="2026-12-11T11:30:00Z"))
        (service,) = got["services"]
        for window in ("last", "before_firing"):
            self.assertEqual(service[window]["requests_per_second"], 2.0, window)
        self.assertEqual(service["usual_requests_per_second"], 2.0)

    def test_application_without_series_is_unknown_not_zero(self):
        got = self.application()
        self.assertEqual(
            got["statement"],
            "No application reports requests for this cluster: what users notice is not known.",
        )
        self.assertEqual((got["services"], got["truncated"]), ([], False))
        self.assertEqual(self.application(counted(cluster="pgha"))["statement"], got["statement"])

    def test_application_without_a_cluster_is_not_searched(self):
        STATE.update(unlabelled=True)
        got = self.application(counted(), instance="")
        self.assertEqual((got["query"], got["services"]), (None, []))
        self.assertIn("names no cluster", got["statement"])

    def test_application_series_that_ended_before_the_window(self):
        series = counted(rate=1, end="2026-12-11T11:20:00Z")
        series["timestamps"] += [epoch("2026-12-11T11:20:10Z") * 1000]
        series["values"] = [*series["values"], None]  # VictoriaMetrics' staleness marker
        got = self.application(series)
        (service,) = got["services"]
        unknown = {"requests_per_second": None, "error_share": None}
        self.assertEqual((service["last"], service["before_firing"], service["stopped"]), (unknown, unknown, None))
        self.assertEqual(service["last_report"], "2026-12-11T11:20:00Z")
        self.assertEqual(service["usual_requests_per_second"], 1.0)
        self.assertEqual(service["routes"][0]["stopped"], None)
        self.assertIn("order-api has not reported enough in the last 2 minutes", got["statement"])
        self.assertIn("is not known", got["statement"])

    def test_application_route_whose_series_ended_is_not_zero(self):
        # also when its count stood still before the series ended: its process goes on reporting, so not known
        for still in ("2026-12-11T11:20:00Z", "2026-12-11T11:10:00Z"):
            ending = counted("/b", 1, stop=still, end="2026-12-11T11:20:00Z")
            got = self.application(counted("/a", 1), ending)
            ended = next(r for r in got["services"][0]["routes"] if r["route"] == "/b")
            got = (ended["last"]["requests_per_second"], ended["stopped"], ended["no_request_since"])
            self.assertEqual(got, (None, None, None), still)

    def test_application_series_not_reported_for_90_s_has_no_rate(self):
        # most of the 5 minutes before the first firing are reported, the end is not
        (service,) = self.application(counted(end="2026-12-11T11:29:30Z"))["services"]
        self.assertEqual(service["before_firing"]["requests_per_second"], None)
        # and a route that ended inside the last window, while its service goes on
        got = self.application(counted("/a", 1), counted("/b", 1, end="2026-12-11T11:29:40Z"))
        ended = next(r for r in got["services"][0]["routes"] if r["route"] == "/b")
        self.assertEqual((ended["last"]["requests_per_second"], ended["stopped"]), (None, None))

    # completions ended 45 s before the first firing (11:30:30), the event is built 30 s after it (11:31:45)

    def built(self, *series, at="2026-12-11T11:31:45Z"):
        return self.application(*series, at=build.parse_time(at))

    def test_application_usual_rate_across_the_hourly_step_of_the_load(self):
        today = counted(rate=step_at_eleven("2026-12-11"), start="2026-12-11T10:00:00Z")
        # the hour before the alert holds both steps: the load of 11 o'clock reads as a fall
        (service,) = self.built(today)["services"]
        self.assertEqual((service["usual_from"], service["usual_requests_per_second"]), ("hour_before", 19.65))
        self.assertEqual(service["before_firing"]["requests_per_second"], 12.0)
        got = self.built(today, earlier_day(step_at_eleven("2026-12-10"), start="2026-12-10T10:00:00Z"))
        (service,) = got["services"]
        self.assertEqual((service["usual_from"], service["usual_requests_per_second"]), ("yesterday", 12.0))
        self.assertEqual(service["routes"][0]["usual_requests_per_second"], 12.0)
        self.assertIn("The usual rate of order-api is of yesterday", got["statement"])

    def test_application_a_fall_against_yesterday_still_shows(self):
        got = self.built(counted(rate=3), earlier_day(12))
        (service,) = got["services"]
        self.assertEqual((service["usual_from"], service["usual_requests_per_second"]), ("yesterday", 12.0))
        self.assertEqual(service["before_firing"]["requests_per_second"], 3.0)

    def test_application_the_window_of_before_firing_one_day_and_seven_days_earlier(self):
        def only(day, rate):  # `rate` in the 5 minutes up to 11:31:15, 99 a second around them
            return lambda t: rate if epoch(f"2026-12-{day}T11:26:20Z") <= t <= epoch(f"2026-12-{day}T11:31:20Z") else 99

        got = self.built(counted(rate=1), earlier_day(only("10", 7)), earlier_day(only("04", 5), day="04"))
        self.assertEqual(got["windows"]["yesterday"], {"from": "2026-12-10T11:26:15Z", "to": "2026-12-10T11:31:15Z"})
        self.assertEqual(got["windows"]["week_ago"], {"from": "2026-12-04T11:26:15Z", "to": "2026-12-04T11:31:15Z"})
        self.assertEqual(got["windows"]["usual"], {"from": "2026-12-11T10:30:45Z", "to": "2026-12-11T11:30:45Z"})
        (service,) = got["services"]
        for entry in (service, service["routes"][0]):
            self.assertEqual((entry["usual_yesterday"], entry["usual_week_ago"]), (7.0, 5.0))
            self.assertEqual((entry["usual_from"], entry["usual_requests_per_second"]), ("yesterday", 7.0))
        self.assertIn("the same time yesterday: 7 a second; a week ago: 5 a second.", got["statement"])

    def test_application_a_week_ago_where_yesterday_is_not_stored(self):
        # another process then: the usual rate is the service's, not one instance's
        got = self.built(counted(rate=1), earlier_day(5, day="04", instance="api-0"))
        (service,) = got["services"]
        self.assertEqual((service["usual_from"], service["usual_requests_per_second"]), ("week_ago", 5.0))
        self.assertEqual((service["usual_yesterday"], service["usual_week_ago"]), (None, 5.0))
        self.assertIn("The usual rate of order-api is of a week ago", got["statement"])
        self.assertIn("yesterday: no rate (reports of less than 90% of those 5 minutes: not running", got["statement"])

    def test_application_each_route_has_its_own_usual_rate(self):
        got = self.built(
            counted("/a", 1), counted("/b", 1), counted("/c", 1), earlier_day(6, route="/a"), earlier_day(2, route="/b")
        )
        (service,) = got["services"]
        routes = {r["route"]: (r["usual_from"], r["usual_requests_per_second"]) for r in service["routes"]}
        self.assertEqual(routes, {"/a": ("yesterday", 6.0), "/b": ("yesterday", 2.0), "/c": ("hour_before", 1.0)})
        self.assertEqual(service["usual_requests_per_second"], 8.0)

    def test_application_a_day_without_requests_is_not_a_usual_one(self):
        def stated(yesterday, week_ago):
            got = self.built(counted(rate=2), earlier_day(yesterday, first=100), earlier_day(week_ago, "04", first=100))
            (service,) = got["services"]
            return service, got["statement"]

        service, statement = stated(0, 5)
        self.assertEqual((service["usual_from"], service["usual_requests_per_second"]), ("week_ago", 5.0))
        self.assertEqual(service["usual_yesterday"], 0.0)
        self.assertIn("yesterday: 0 a second, too few to be usual; a week ago: 5 a second.", statement)
        service, statement = stated(0, 0)
        self.assertEqual((service["usual_from"], service["usual_requests_per_second"]), ("hour_before", 2.0))
        self.assertEqual((service["usual_yesterday"], service["usual_week_ago"]), (0.0, 0.0))
        self.assertIn("is of the hour before the alert only", statement)
        self.assertIn("a week ago: 0 a second, too few to be usual.", statement)
        # 5 requests in the 5 minutes are the least
        self.assertEqual(stated(4 / 300, 5)[0]["usual_from"], "week_ago")
        self.assertEqual(stated(6 / 300, 5)[0]["usual_from"], "yesterday")

    def test_application_one_sample_or_a_part_of_the_window_is_no_usual_rate(self):
        def read(**kw):
            (service,) = self.built(counted(rate=2), earlier_day(9, **kw))["services"]
            return service["usual_yesterday"], service["usual_from"]

        unread = (None, "hour_before")
        self.assertEqual(read(start="2026-12-10T11:31:10Z", end="2026-12-10T11:31:10Z"), unread)
        self.assertEqual(read(start="2026-12-10T11:31:00Z"), unread)
        self.assertEqual(read(start="2026-12-10T11:27:50Z"), unread)  # reports of 68 % of the window
        self.assertEqual(read(start="2026-12-10T11:26:50Z"), unread)  # of 88 %
        self.assertEqual(read(start="2026-12-10T11:26:30Z"), (9.0, "yesterday"))  # of 95 %

    def test_application_the_hour_before_is_named_when_neither_day_is_stored(self):
        got = self.built(counted(rate=2))
        (service,) = got["services"]
        self.assertEqual((service["usual_from"], service["usual_requests_per_second"]), ("hour_before", 2.0))
        self.assertEqual((service["usual_yesterday"], service["usual_week_ago"]), (None, None))
        self.assertIn(
            "The usual rate of order-api, 2 a second, is of the hour before the alert only, so a change of load by the "
            "time of day is not allowed for; the same time yesterday: no rate (reports of less than 90% of",
            got["statement"],
        )
        got = self.built(counted(rate=2, start="2026-12-11T11:21:00Z"))
        (service,) = got["services"]
        self.assertEqual((service["usual_from"], service["usual_requests_per_second"]), (None, None))
        self.assertIn(
            "order-api has no usual rate; the same time yesterday: no rate (reports of less than 90% of",
            got["statement"],
        )

    def test_application_stopped_is_judged_by_yesterday(self):
        # they stopped an hour ago: the hour before the alert has none, yesterday at this time had 4 a second
        series = counted(rate=until("2026-12-11T10:35:00Z", 2), start="2026-12-11T09:00:00Z")
        got = self.built(series, earlier_day(4))
        (service,) = got["services"]
        self.assertEqual((service["usual_from"], service["usual_requests_per_second"]), ("yesterday", 4.0))
        self.assertEqual(service["stopped"], True)
        self.assertIn(
            "at this time yesterday there were 4.0 a second. There is no rate for a week ago at this time.",
            got["statement"],
        )
        # before they stopped they were busier than yesterday was: that is the rate named
        got = self.built(series, earlier_day(1))
        self.assertIn("before that there were 2.0 a second.", got["statement"])
        self.assertNotIn("There is no rate for", got["statement"])
        # a Monday: none on Sunday, 4 a second a week ago
        got = self.built(series, earlier_day(0, first=100), earlier_day(4, "04"))
        self.assertIn(
            "at this time a week ago there were 4.0 a second. At the same time yesterday there were too few to count: "
            "that may be usual on such a day.",
            got["statement"],
        )

    def test_application_a_day_on_which_little_ran_cannot_hide_a_stop(self):
        # 10 a second until 11:30; the event is 100 s later, too short for a poor usual rate to expect 5 requests
        today = counted(rate=until("2026-12-11T11:30:00Z", 10))
        for yesterday in (0.017, 0.03, 0.049, 0.06):
            got = self.built(today, earlier_day(yesterday), earlier_day(10, day="04"))
            (service,) = got["services"]
            for entry in (service, service["routes"][0]):
                shown = (entry["usual_from"], entry["usual_requests_per_second"], entry["stopped"])
                self.assertEqual(shown, ("yesterday", round(yesterday, 4), True))
            self.assertIn(
                "s before the last report); in the hour before the alert there were 10.0 a second.", got["statement"]
            )
            self.assertNotIn("usual are", got["statement"])
        # the rate of the day is the larger one: it is named as that, for the service and for a route
        got = self.built(today, earlier_day(12))
        for to in ("order-api", "GET /orders/{id} of order-api"):
            self.assertRegex(
                got["statement"],
                rf"No request to {re.escape(to)} ended [^;]*; at this time yesterday there were 12.0 a second\.",
            )
        self.assertNotIn("in the hour before the alert there were", got["statement"])

    def test_application_the_earlier_days_take_no_stop_away(self):
        # `stopped` as the builder answered before it read earlier days, written down; the first firing is 11:31:15
        cases = [  # stopped at, reports from, requests a second, stopped
            ("10:25:00", "09:00:00", 2, None),  # under 5 minutes of them in what is read
            ("10:31:00", "09:00:00", 2, True),
            ("10:40:00", "09:00:00", 2, True),
            ("10:50:00", "09:00:00", 2, True),  # the median of the hour before is 0
            ("10:58:00", "09:00:00", 2, True),
            ("11:30:00", "11:21:00", 10, True),  # no hour before
            ("11:25:00", "11:21:00", 10, None),
        ]
        days = {"not stored": (), "down": (0,), "a trickle": (0.03,), "a lesser trickle": (0.06,), "busy": (10,)}
        for stop, start, rate, stopped in cases:
            series = counted(rate=until(f"2026-12-11T{stop}Z", rate), start=f"2026-12-11T{start}Z")
            for name, rates in days.items():
                if stop not in ("10:40:00", "11:30:00") and name == "a lesser trickle":
                    continue
                with self.subTest(stop=stop, start=start, yesterday=name):
                    (service,) = self.built(series, *(earlier_day(r, first=100) for r in rates))["services"]
                    self.assertEqual((service["stopped"], service["routes"][0]["stopped"]), (stopped, stopped))

    def test_application_the_usual_rate_of_an_earlier_day_can_find_a_stop(self):
        # a route used on working days, on a Saturday: flat all morning, busy on Friday, not used a week ago. Before
        # the earlier days were read it was not called stopped
        got = self.built(
            counted("/a", 5),
            counted("/b", lambda t: 0, first=500),
            earlier_day(5, route="/a"),
            earlier_day(10, route="/b"),
            earlier_day(5, "04", route="/a"),
            earlier_day(0, "04", route="/b", first=500),
        )
        routes = {r["route"]: r["stopped"] for r in got["services"][0]["routes"]}
        self.assertEqual(routes, {"/a": False, "/b": True})
        self.assertRegex(
            got["statement"],
            r"No request to GET /b of order-api ended, [^;]*; at this time yesterday there were 10\.0 a second\. At the "
            r"same time a week ago there were too few to count: that may be usual on such a day\.",
        )

    def test_application_a_stop_that_the_earlier_days_have_too_is_still_one(self):
        today = counted(rate=until("2026-12-11T11:25:00Z", 10))
        got = self.built(today, earlier_day(0, first=100), earlier_day(0, "04", first=100))
        (service,) = got["services"]
        self.assertEqual((service["usual_from"], service["stopped"]), ("hour_before", True))
        self.assertIn(
            "in the hour before the alert there were 10.0 a second. At the same time yesterday and a week ago there "
            "were too few to count as well: it may end every day at this time, or requests failed to run then too.",
            got["statement"],
        )
        self.assertIn("At the same time yesterday there were", self.built(today, earlier_day(0, first=1))["statement"])
        self.assertNotIn("At the same time", self.built(today)["statement"])
        # too rare in the hour before to have been expected since: not stopped, and no words about it
        got = self.built(counted(rate=until("2026-12-11T11:30:00Z", 0.02)), earlier_day(0, first=100))
        self.assertEqual(got["services"][0]["stopped"], False)
        self.assertNotIn("No request to", got["statement"])

    def test_application_past_days_with_reports_every_60_s(self):
        # yesterday the report before the window is needed (45 s after its start the next), a week ago the one after
        # it (35 s before its end the last)
        got = self.built(
            counted(rate=1),
            earlier_day(9, every=60),
            earlier_day(5, "04", every=60, start="2026-12-04T11:00:40Z"),
        )
        (service,) = got["services"]
        self.assertEqual((service["usual_yesterday"], service["usual_week_ago"]), (9.0, 5.0))

    def test_application_five_requests_are_the_least_of_a_usual_day(self):
        def read(requests):
            got = self.built(counted(rate=2), earlier_day(requests / 300))
            (service,) = got["services"]
            said = re.search(r"the same time yesterday: ([^;]*);", got["statement"]).group(1)
            return service["usual_yesterday"], service["usual_from"], said

        self.assertEqual(read(5), (0.0167, "yesterday", "0.0167 a second"))
        # the choice and the sentence are of the number the event gives, to 4 places
        self.assertEqual(read(4.996), (0.0167, "yesterday", "0.0167 a second"))
        self.assertEqual(read(4.98), (0.0166, "hour_before", "0.0166 a second, too few to be usual"))

    def test_application_requests_stopped_30_s_after_the_first_firing(self):
        hang = "2026-12-11T11:30:30Z"
        got = self.built(counted("/orders", 4, "POST", stop=hang), counted("/orders/{id}", 2, stop=hang))
        (service,) = got["services"]
        self.assertEqual((service["stopped"], service["no_request_since"]), (True, hang))
        # the 2-minute window still holds the requests of before: 45 s of the 115 s it has reports for
        self.assertEqual(service["last"]["requests_per_second"], round(6 * 45 / 115, 4))
        self.assertEqual([(r["stopped"], r["no_request_since"]) for r in service["routes"]], [(True, hang)] * 2)
        first = got["statement"].index("No request to order-api ended since 2026-12-11T11:30:30Z (70 s before")
        self.assertIn("usual are 6.0 a second.", got["statement"])
        self.assertGreater(got["statement"].index("No request to POST /orders of order-api"), first)

    def test_application_requests_stopped_with_reports_of_60_s(self):
        hang = "2026-12-11T11:30:30Z"
        every = {"every": 60, "start": "2026-12-11T10:00:40Z", "stop": hang}  # reports at :40
        got = self.built(counted("/orders", 4, "POST", **every), counted(rate=2, **every))
        (service,) = got["services"]
        # the report of 11:30:40 holds the last requests, that of 11:31:40 none
        self.assertEqual((service["stopped"], service["no_request_since"]), (True, "2026-12-11T11:30:40Z"))
        self.assertEqual([r["stopped"] for r in service["routes"]], [True, True])
        self.assertGreater(service["last"]["requests_per_second"], 0)
        # with reports at :00 there is no silent one yet: the count grew in the last report
        (service,) = self.built(counted(rate=2, every=60, stop=hang))["services"]
        self.assertEqual((service["stopped"], service["no_request_since"]), (False, None))

    def test_application_instances_with_staggered_reports_add_up(self):
        for n in (2, 10):
            series = [
                counted(instance=f"api-{i}", every=60, start=f"2026-12-11T10:00:{i * 60 // n + 2:02d}Z")
                for i in range(n)
            ]
            (service,) = self.built(*series)["services"]
            got = (service["last"], service["before_firing"], service["usual_requests_per_second"])
            exact = {"requests_per_second": float(n), "error_share": 0.0}
            self.assertEqual(got, (exact, exact, float(n)), n)
            self.assertEqual(service["routes"][0]["last"], exact)
            self.assertEqual((service["stopped"], service["no_request_since"]), (False, None), n)

    def test_application_one_instance_still_served_is_not_stopped(self):
        # its last report grew, though the other reports after it without growth
        busy = counted(instance="a", every=60, start="2026-12-11T10:00:10Z")
        idle = counted(instance="b", every=60, start="2026-12-11T10:00:40Z", rate=until("2026-12-11T11:00:00Z", 1))
        (service,) = self.built(busy, idle)["services"]
        self.assertEqual((service["stopped"], service["no_request_since"]), (False, None))

    def test_application_a_replaced_instance_does_not_count_twice(self):
        swap = "2026-12-11T11:30:20Z"  # in the middle of the last 2 minutes
        old = counted(instance="old", end=swap)
        new = counted(instance="new", start=swap)
        (service,) = self.built(old, new, at="2026-12-11T11:31:22Z")["services"]
        for window in ("last", "before_firing"):
            self.assertAlmostEqual(service[window]["requests_per_second"], 1.0, delta=0.05, msg=window)
        self.assertAlmostEqual(service["routes"][0]["last"]["requests_per_second"], 1.0, delta=0.05)
        # reports of 60 s, replaced in the middle of the 5 minutes before the first firing
        swap = "2026-12-11T11:28:00Z"
        old = counted(instance="old", end=swap, every=60)
        new = counted(instance="new", start=swap, every=60)
        (service,) = self.built(old, new)["services"]
        self.assertAlmostEqual(service["before_firing"]["requests_per_second"], 1.0, delta=0.05)

    def test_application_a_quiet_route_is_not_stopped(self):
        def seldom(t):  # one request every 10 minutes, the last at 11:22:00
            return 0.1 if t % 600 == 120 and t <= epoch("2026-12-11T11:30:00Z") else 0

        (service,) = self.built(counted("/a", 5), counted("/rare", seldom))["services"]
        rare = next(r for r in service["routes"] if r["route"] == "/rare")
        self.assertEqual((rare["stopped"], rare["no_request_since"]), (False, "2026-12-11T11:22:00Z"))
        # 0.7 a second for 40 s: 28 expected. 0.05 a second for 40 s: 2
        (service,) = self.built(counted(rate=until("2026-12-11T11:31:00Z", 0.7)))["services"]
        self.assertEqual(service["stopped"], True)
        (service,) = self.built(counted(rate=until("2026-12-11T11:31:00Z", 0.05)))["services"]
        self.assertEqual((service["stopped"], service["no_request_since"]), (False, "2026-12-11T11:31:00Z"))

    def test_application_requests_that_stopped_long_before_the_alert(self):
        for stop in ("2026-12-11T10:51:00Z", "2026-12-11T10:35:00Z"):
            with self.subTest(stop):
                got = self.built(counted("/a", until(stop, 2)))
                (service,) = got["services"]
                self.assertEqual((service["stopped"], service["no_request_since"]), (True, stop))
                self.assertEqual(service["routes"][0]["stopped"], True)
                self.assertEqual(service["usual_requests_per_second"], 0.0)  # as it was in the hour before the alert
                self.assertIn(f"No request to order-api ended since {stop}", got["statement"])
                self.assertIn("before that there were 2.0 a second.", got["statement"])

    def test_application_a_series_that_ended_beside_a_silent_instance_is_unknown(self):
        hang = "2026-12-11T11:20:00Z"
        got = self.built(
            counted("/a", stop=hang, instance="one"),
            counted("/a", instance="two", end=hang),
            counted("/healthz", instance="two"),
        )
        a = next(r for r in got["services"][0]["routes"] if r["route"] == "/a")
        self.assertEqual((a["stopped"], a["no_request_since"]), (None, None))

    def test_application_a_route_without_any_request_has_no_time(self):
        (service,) = self.built(counted("/a"), counted("/never", 0, first=7))["services"]
        never = next(r for r in service["routes"] if r["route"] == "/never")
        self.assertEqual((never["stopped"], never["no_request_since"]), (False, None))

    def test_application_a_stop_before_an_alert_that_fired_for_hours_keeps_its_time(self):
        STATE["resolved"] = False
        every = {"every": 60, "start": "2026-12-11T10:00:40Z", "end": "2026-12-11T15:00:00Z"}
        got = self.built(counted(stop="2026-12-11T11:30:50Z", **every), at="2026-12-11T15:00:00Z")
        self.assertEqual(got["services"][0]["no_request_since"], "2026-12-11T11:31:40Z")

    def test_application_a_series_new_after_a_long_gap_of_its_process_is_not_counted(self):
        old = self.gap(counted("/a"), "2026-12-11T11:10:00Z", "2026-12-11T11:20:00Z")
        new = counted("/b", 0, start="2026-12-11T11:20:00Z", first=9000)
        (service,) = self.built(old, new)["services"]
        self.assertLess(service["before_firing"]["requests_per_second"], 1.1)
        self.assertIsNone(next(r for r in service["routes"] if r["route"] == "/b")["no_request_since"])

    def test_application_a_route_that_only_a_replaced_instance_served(self):
        swap = "2026-12-11T11:28:00Z"
        got = self.built(
            counted("/a", instance="old", end=swap),
            counted("/b", instance="old", end=swap),
            counted("/a", instance="new", start=swap),
        )
        (service,) = got["services"]
        routes = {r["route"]: (r["stopped"], r["no_request_since"]) for r in service["routes"]}
        self.assertEqual(routes, {"/a": (False, None), "/b": (True, swap)})
        self.assertEqual((service["stopped"], service["no_request_since"]), (False, None))

    def gap(self, series, lo, hi):
        """`series` without the reports after lo and before hi."""
        kept = [
            (t, v)
            for t, v in zip(series["timestamps"], series["values"], strict=True)
            if not epoch(lo) * 1000 < t < epoch(hi) * 1000
        ]
        series["timestamps"], series["values"] = [t for t, _ in kept], [v for _, v in kept]
        return series

    def test_application_reports_missing_for_4_minutes(self):
        series = self.gap(counted(), "2026-12-11T11:24:00Z", "2026-12-11T11:28:00Z")
        (service,) = self.built(series)["services"]
        for window in ("last", "before_firing"):
            self.assertEqual(service[window]["requests_per_second"], 1.0, window)
        self.assertEqual((service["usual_requests_per_second"], service["stopped"]), (1.0, False))
        # requests until 11:26, inside the gap: what was counted then is spread over the gap
        series = self.gap(
            counted(rate=until("2026-12-11T11:26:00Z", 1)), "2026-12-11T11:24:00Z", "2026-12-11T11:28:00Z"
        )
        (service,) = self.built(series)["services"]
        self.assertEqual((service["no_request_since"], service["stopped"]), ("2026-12-11T11:28:00Z", True))
        # from 11:26:15: 105 of the 240 s of the gap, which holds 120 requests
        self.assertEqual(service["before_firing"]["requests_per_second"], round(120 * 105 / 240 / 300, 4))

    def test_application_reports_further_apart_than_5_minutes_are_not_joined(self):
        series = self.gap(counted(), "2026-12-11T11:24:00Z", "2026-12-11T11:31:00Z")
        (service,) = self.built(series)["services"]
        self.assertEqual(service["before_firing"]["requests_per_second"], None)
        # what was counted in a longer gap is in no window: 195 of the 300 s are reported
        series = self.gap(counted(), "2026-12-11T11:22:00Z", "2026-12-11T11:28:00Z")
        (service,) = self.built(series)["services"]
        self.assertEqual(service["before_firing"]["requests_per_second"], 0.65)

    def test_application_requests_that_ended_between_the_two_reads(self):
        STATE["resolved"] = False
        series = counted(rate=until("2026-12-11T12:00:00Z", 1), end="2026-12-11T15:00:00Z")
        got = self.built(series, at="2026-12-11T15:00:00Z")
        (service,) = got["services"]
        self.assertEqual((service["no_request_since"], service["stopped"]), ("2026-12-11T14:48:00Z", True))
        self.assertIn("No request to order-api ended, not since at least 2026-12-11T14:48:00Z", got["statement"])

    def test_application_a_counter_that_never_grows_says_so(self):
        # a delta sender with a steady rate looks like this, and so does an idle application
        series = counted(rate=0, first=20)
        got = self.built(series)
        (service,) = got["services"]
        self.assertEqual((service["stopped"], service["no_request_since"]), (None, None))
        self.assertEqual((service["routes"][0]["stopped"], service["routes"][0]["no_request_since"]), (None, None))
        self.assertIn(
            "order-api reports but counted no request in what was read, from 2026-12-11T10:", got["statement"]
        )
        self.assertIn("idle, or its requests stopped before that, or its counter", got["statement"])
        self.assertIn("delta temporality is not supported", got["statement"])

    def test_application_requests_without_a_route(self):
        # skipped requests: no route, and their series appears in the middle of the last 2 minutes
        skipped = counted(route="", rate=0, method="_OTHER", status="503", start="2026-12-11T11:31:00Z", first=60)
        del skipped["metric"]["http.route"]
        got = self.built(counted(), skipped, at="2026-12-11T11:31:20Z")
        other = next(r for r in got["services"][0]["routes"] if r["method"] == "_OTHER")
        self.assertIsNone(other["route"])
        self.assertEqual(other["last"], {"requests_per_second": 0.5, "error_share": 1.0})
        self.assertEqual(other["stopped"], False)

    def test_application_of_an_alert_that_has_fired_for_hours_is_read_twice(self):
        STATE["resolved"] = False
        at = build.parse_time("2026-12-11T15:00:00Z")
        series = counted(rate=until("2026-12-11T11:00:00Z", 1), end="2026-12-11T15:00:00Z")
        (service,) = self.application(series, at=at)["services"]
        self.assertEqual((service["last"]["requests_per_second"], service["stopped"]), (0.0, True))
        reads = [f for p, f in QUERIES if p == "/api/v1/export"]
        self.assertEqual(
            [(int(f["start"]), int(f["end"])) for f in reads],
            [
                (epoch("2026-12-11T10:20:45Z"), epoch("2026-12-11T11:36:15Z")),
                (epoch("2026-12-11T14:48:00Z"), epoch("2026-12-11T15:00:00Z")),
                # the window of before_firing yesterday and a week ago, whatever the time of the event
                (epoch("2026-12-10T11:16:15Z"), epoch("2026-12-10T11:36:15Z")),
                (epoch("2026-12-04T11:16:15Z"), epoch("2026-12-04T11:36:15Z")),
            ],
        )

    def test_application_caps_services_and_routes_and_lists_the_stopped_first(self):
        series = [counted(f"/r{i:02}", i + 1, service="big") for i in range(12)]
        series.append(counted("/stopped", until("2026-12-11T11:29:00Z", 0.1), service="big"))
        series += [counted(rate=i + 1, service=f"s{i}", instance=f"s{i}") for i in range(6)]
        series.append(counted(rate=until("2026-12-11T11:29:00Z", 0.1), service="quiet", instance="q"))
        got = self.application(*series)
        self.assertEqual([s["name"] for s in got["services"]], ["quiet", "big", "s5", "s4", "s3"])
        big = got["services"][1]
        self.assertEqual([r["route"] for r in big["routes"]], ["/stopped", *(f"/r{i:02}" for i in range(11, 2, -1))])
        self.assertEqual((big["routes_truncated"], got["truncated"]), (True, True))
        self.assertEqual(self.application(*reversed(series)), got)  # the order of the answer does not matter

    def test_application_names_are_redacted(self):
        got = self.application(counted("/login?password=hunter2", until("2026-12-11T11:29:00Z", 1)))
        self.assertNotIn("hunter2", json.dumps(got))
        self.assertEqual(got["services"][0]["routes"][0]["route"], "/login?password=***")

    def test_event_shape_and_label_conversion(self):
        e = self.event()
        self.assertEqual(e["schema_version"], "obenhub.diagnosis/v1")
        self.assertEqual(
            e["target"],
            {
                "service.namespace": "obenhub-lab",
                "service.name": "postgresql",
                "service.instance.id": "pg-primary",
                "obenhub.cluster.name": "slice1",
            },
        )
        labels = e["alerts"][0]["labels"]
        self.assertEqual(labels["service.instance.id"], "pg-primary")
        self.assertNotIn("service_instance_id", labels)
        self.assertEqual(labels["alertgroup"], "postgresql")  # no dotted name behind it: unchanged
        self.assertEqual((e["alerts"][0]["status"], e["alerts"][0]["ends_at"]), ("resolved", RESOLVED))
        self.assertEqual(e["rule"]["for"], "30s")
        self.assertEqual(e["rule"]["group"], "postgresql")
        self.assertIn("oldest_wait_age", e["rule"]["expr"])
        self.assertEqual([r["alertname"] for r in e["related_alerts"]], ["PostgresIdleInTransaction"])
        self.assertEqual(e["related_alerts"][0]["status"], "resolved")  # the later record wins
        self.assertLess(e["related_alerts"][0]["first_seen"], e["related_alerts"][0]["last_seen"])
        for part in (
            "of every target in the log store",
            "with the name and the instance of this one (or its name and no instance, when it has none), also on another",
            "An empty list means that no other alert than these was notified",
        ):
            self.assertIn(part, e["related_alerts_statement"])
        self.assertEqual(e["logs"]["counts"]["state_code"], {"57P01": 1, "none": 2})

    def history(self, since):
        ep = build.Endpoints(self.env)
        since = build.parse_time(since)
        return build.build_event(ep, "slice1", STATE["alertname"], "pg-primary", AT, NOW, since)

    def test_history_from_starts_the_change_search_of_every_source(self):
        STATE["changes"] = 1
        plain = self.event()
        QUERIES.clear()
        first = plain["alerts"][0]["starts_at"]
        since = "2026-12-11T11:00:00Z"
        self.assertLess(since, first)
        limited = self.history(since)
        searched = {s["searched_from"] for s in limited["recent_changes_coverage"]["sources"]}
        self.assertEqual(searched, {since})
        self.assertEqual(len(limited["recent_changes_coverage"]["sources"]), 3)
        ddl = next(s for s in limited["recent_changes_coverage"]["sources"] if s["source"] == build.DDL)
        self.assertIn(f"is stored from {since} to", ddl["statement"])
        queries = [f.get("query", "") for _, f in QUERIES]
        change = [q for q in queries if "received SIGHUP" in q]
        ddl_reads = [q for q in queries if "^(statement: |execute )" in q]
        records = [q for q in queries if build.APPLIED + ":*" in q and "max(_time) collected" in q]
        self.assertEqual((len(change), len(ddl_reads), len(records)), (1, 2, 1))
        self.assertIn(f"_time:[{since},", change[0])
        self.assertIn("_time:[2026-12-11T11:00:00.000Z,", ddl_reads[0])
        # 5 minutes of clock difference for the collection time; applied_at itself is compared in the builder
        self.assertIn("_time:[2026-12-11T10:55:00Z,", records[0])
        for key in ("window", "series", "logs", "related_alerts", "alerts", "blocking_sessions"):
            self.assertEqual(limited[key], plain[key], key)

    def test_history_from_leaves_out_change_records_applied_before_it(self):
        def record(version, applied):
            return {
                "_time": "2026-12-11T11:30:00Z",
                "_msg": f"inventory-sync changed to version {version}",
                "obenhub.cluster.name": "slice1",
                "obenhub.change.applied_at": applied,
                "obenhub.change.version": version,
            }

        STATE["deployments"] = [record("1.0", "2026-12-11T10:00:00Z"), record("2.0", "2026-12-11T11:10:00Z")]
        versions = lambda e: [c["version"] for c in e["recent_changes"] if c["source"] == build.DEPLOYMENT]  # noqa: E731
        self.assertEqual(versions(self.event()), ["2.0", "1.0"])
        self.assertEqual(versions(self.history("2026-12-11T11:00:00Z")), ["2.0"])

    def test_history_from_within_the_hour_bounds_the_server_log_too(self):
        since = "2026-12-11T11:20:00Z"  # less than LOGGED_BEFORE before the first firing
        QUERIES.clear()
        self.history(since)
        logged = [
            f.get("query", "") for _, f in QUERIES if "error_severity:* | stats max(_time) v" in f.get("query", "")
        ]
        # the section `logs` asks too, for the hour before the first firing as without the option
        self.assertEqual(sum(f"_time:[{since}," in q for q in logged), 1, logged)

    def test_history_from_bounds_the_oracle_alert_log_too(self):
        first, end = build.parse_time("2026-12-11T12:00:00Z"), build.parse_time("2026-12-11T12:10:00Z")
        for since, start in (
            ("2026-12-11T11:30:00Z", "2026-12-11T11:30:00Z"),
            ("2026-12-10T12:00:00Z", "2026-12-11T11:00:00Z"),
        ):
            ep = mock.Mock()
            ep.vl_rows.return_value = []
            _, statement = build.oracle_coverage(ep, "x:y", "db", first, build.parse_time(since), end)
            self.assertIn(f"_time:[{start},", ep.vl_rows.call_args.args[0])
            self.assertIn(f"from {start} to", statement)

    def test_history_from_older_than_the_day_changes_nothing(self):
        plain = self.event()
        older = self.history("2026-12-01T00:00:00Z")
        self.assertEqual(older["recent_changes_coverage"], plain["recent_changes_coverage"])

    def test_history_from_after_the_first_firing_is_refused(self):
        first = self.event()["alerts"][0]["starts_at"]
        self.history(first)  # the first firing itself is allowed
        later = build.fmt_time(build.parse_time(first) + dt.timedelta(seconds=1))
        with self.assertRaisesRegex(build.BuildError, "after the first firing"):
            self.history(later)

    def test_history_from_on_the_command_line(self):
        out = Path(self.tmp.name) / "history.json"
        argv = ["--lab", "slice1", "--alertname", STATE["alertname"], "--instance", "pg-primary"]
        argv += ["--at", build.fmt_time(AT), "--out", str(out)]
        with mock.patch.dict(os.environ, self.env):
            self.assertEqual(build.main([*argv, "--history-from", "2026-12-11T11:00:00Z"], NOW), 0)
            sources = json.loads(out.read_text(encoding="utf-8"))["recent_changes_coverage"]["sources"]
            self.assertEqual({s["searched_from"] for s in sources}, {"2026-12-11T11:00:00Z"})
            for bad in ("yesterday", "", "2026-12-12T00:00:00Z"):
                with contextlib.redirect_stderr(io.StringIO()):
                    self.assertEqual(build.main([*argv, "--history-from", bad], NOW), 2, bad)

    def test_firing_alert_has_no_end(self):
        STATE["resolved"] = False
        e = self.event()
        self.assertEqual((e["alerts"][0]["status"], e["alerts"][0]["ends_at"]), ("firing", None))
        self.assertEqual(e["window"]["end"], build.fmt_time(NOW))

    def test_not_firing_at_that_time_fails(self):
        ep = build.Endpoints(self.env)
        late = build.parse_time("2026-12-11T11:45:00Z")
        with self.assertRaises(build.NotFound):
            build.build_event(ep, "slice1", "PostgresBlockedSessions", "pg-primary", late, NOW)

    def test_window_rule(self):
        t = build.parse_time(START)
        now = build.parse_time("2026-12-12T00:00:00Z")
        res = t + dt.timedelta(minutes=9)
        # for = 30 s: the 30 minute floor
        start, end = build.window_of(t, res, 30, now)
        self.assertEqual((t - start, end - res), (dt.timedelta(minutes=30), dt.timedelta(minutes=10)))
        # for = 1 h: for + 15 minutes
        start, _ = build.window_of(t, res, 3600, now)
        self.assertEqual(t - start, dt.timedelta(minutes=75))
        # for = 15 min: exactly the floor
        start, _ = build.window_of(t, res, 900, now)
        self.assertEqual(t - start, dt.timedelta(minutes=30))
        # still firing: the build time; resolved just before now: not beyond now
        self.assertEqual(build.window_of(t, None, 30, now)[1], now)
        self.assertEqual(build.window_of(t, now - dt.timedelta(minutes=1), 30, now)[1], now)
        e = self.event()
        self.assertEqual(e["window"], {"start": "2026-12-11T11:01:15Z", "end": "2026-12-11T11:50:00Z"})

    def test_series_cap_and_points(self):
        STATE.update(series=25, points=300)
        e = self.event()
        self.assertEqual(len(e["series"]), 20)
        self.assertTrue(all(len(s["values"]) == 240 for s in e["series"]))
        self.assertTrue(e["series_truncated"])
        self.assertIn("26 series were returned, 25 of them of this target", e["series_statement"])
        self.assertIn("only the first 20 of these are listed", e["series_statement"])
        self.assertTrue(all(s["labels"]["service.instance.id"] == "pg-primary" for s in e["series"]))  # standby dropped
        form = next(f for p, f in QUERIES if p == "/api/v1/query_range")
        span = int(form["end"]) - int(form["start"])
        self.assertGreaterEqual(int(form["step"]) * 239, span)  # the step keeps the window within 240 points

    def test_no_series_returned_says_so(self):
        STATE["series"] = 0  # the fake still returns one series of another instance
        e = self.event()
        self.assertEqual((e["series"], e["series_truncated"]), ([], False))
        self.assertIn("1 series were returned, 0 of them of this target", e["series_statement"])
        self.assertIn(
            "Where the expression returned no value, its condition did not hold, or there was no data",
            e["series_statement"],
        )

    def test_series_at_the_cap_are_not_called_cut(self):
        STATE["series"] = 20
        e = self.event()
        self.assertEqual((len(e["series"]), e["series_truncated"]), (20, False))
        self.assertNotIn("are listed", e["series_statement"])

    def test_same_alert_on_another_cluster_is_left_out(self):
        rows = [
            {"commonLabels.alertname": n, "status": "firing", "first": FIRED, "last": FIRED}
            for n in ("EtcdHighLeaderChanges", "PatroniClusterPaused")
        ]
        ep = types.SimpleNamespace(vl_rows=lambda query: rows)
        got = build.build_related(ep, ("EtcdHighLeaderChanges", None), AT, NOW)
        self.assertEqual([r["alertname"] for r in got], ["PatroniClusterPaused"])  # as the statement says

    def test_series_under_the_caps(self):
        STATE.update(series=3, points=10)
        e = self.event()
        self.assertEqual((len(e["series"]), e["series_truncated"]), (3, False))
        step = next(f for p, f in QUERIES if p == "/api/v1/query_range")["step"]
        self.assertIn(f"once every {step} s of the window", e["series_statement"])
        self.assertNotIn("are listed", e["series_statement"])
        self.assertIn("no data or none visible yet", e["series_statement"])
        self.assertIn("What happened between two points may not be seen.", e["series_statement"])
        self.assertEqual(
            e["series"][0]["values"][1],
            [
                e["series"][0]["values"][0][0] + int(next(f for p, f in QUERIES if p == "/api/v1/query_range")["step"]),
                "1",
            ],
        )

    def test_missing_filesystem_metric_is_said(self):
        def said(e):
            return [n for n in e["notes"] if "system.filesystem.usage" in n]

        self.assertEqual(said(self.event()), [])
        STATE["filesystem"] = False
        e = self.event()
        self.assertEqual(len(said(e)), 1)
        self.assertIn("obenhub.cluster.name slice1", said(e)[0])
        query = next(f["query"] for p, f in reversed(QUERIES) if "system.filesystem.usage" in f.get("query", ""))
        self.assertIn('{obenhub.cluster.name="slice1"}', query)

    def test_a_cnpg_cluster_with_data_volume_metrics_needs_no_note(self):
        # the fake answers by the metrics the query names: here only the kubelet's volume metrics are stored
        STATE.update(filesystem=False, volumes=["pgdata"])
        self.assertFalse([n for n in self.event()["notes"] if "filesystem" in n])
        # scratch space and shared memory say nothing of the data volume
        STATE.update(volumes=["scratch-data", "shm"])
        self.assertTrue([n for n in self.event()["notes"] if "k8s.volume.available" in n])

    def test_blocking_sessions_newest_run_of_every_instance(self):
        STATE["locks"] = [
            lock_row(
                "2026-12-11T11:31:20Z",
                "pg-primary",
                "waiter",
                122,
                blocked_by="{113,0}",
                wait="17",
                clause="FOR UPDATE",
            ),
            lock_row("2026-12-11T11:31:20Z", "pg-primary", "blocker", 113, blocks="3", xact="18"),
            lock_row("2026-12-11T11:30:50Z", "pg-primary", "blocker", 99, blocks="1"),  # an older run
            lock_row("2026-12-11T11:30:55.5Z", "pg-standby", "blocker", 7, blocks="1"),
        ]
        e = self.event()
        b = e["blocking_sessions"]
        self.assertFalse(b["truncated"])
        self.assertEqual(
            [(s["role"], s["instance"], s["pid"]) for s in b["sessions"]],
            [("blocker", "pg-primary", 113), ("waiter", "pg-primary", 122), ("blocker", "pg-standby", 7)],
        )
        blocker, waiter = b["sessions"][:2]
        self.assertEqual(
            (blocker["blocks"], blocker["transaction_age"], blocker["wait_age"], blocker["blocked_by"]),
            (3, 18, None, []),
        )
        self.assertEqual((waiter["blocked_by"], waiter["wait_age"], waiter["statement"]), ([113, 0], 17, None))
        self.assertEqual(blocker["application"], "head")
        self.assertEqual((waiter["lock_clause"], blocker["lock_clause"]), ("FOR UPDATE", None))
        # the whole cluster, 5 minutes before the first firing to 60 s after it
        self.assertEqual(
            b["query"],
            '_time:[2026-12-11T11:26:15Z, 2026-12-11T11:32:15Z] obenhub.cluster.name:="slice1" '
            "postgresql.lock.role:* | sort by (_time desc)",
        )

    def test_first_symptom_is_the_earliest_wait_and_marks_later_changes(self):
        STATE["locks"] = [
            lock_row("2026-12-11T11:31:20.5Z", "pg-primary", "blocker", 1, blocks="2", xact="600"),
            lock_row("2026-12-11T11:31:20.5Z", "pg-primary", "waiter", 2, blocked_by="{1}", wait="17"),
            lock_row("2026-12-11T11:31:20.5Z", "pg-primary", "waiter", 3, blocked_by="{1}", wait="80"),
            lock_row("2026-12-11T11:29:00Z", "pg-primary", "waiter", 4, blocked_by="{9}", wait="100"),  # an older run
        ]
        start = "2026-12-11T11:30:00.500Z"  # not the blocker's transaction, 11:21:20
        STATE["deployments"] = [
            change_row("2026-12-11T11:25:00Z", "1"),  # after the blocker's transaction began, before the wait
            change_row("2026-12-11T11:30:10.5Z", "2"),  # exactly the margin
            change_row("2026-12-11T11:30:10.6Z", "3"),
        ]
        e = self.event()
        self.assertEqual(e["first_symptom"]["time"], start)
        self.assertEqual(
            {c["version"]: c["recorded_after_first_symptom"] for c in self.deployments(e)},
            {"1": False, "2": False, "3": True},
        )
        # configuration changes are marked by the same rule
        late = build.parse_time(start) + dt.timedelta(seconds=10)
        marks = [
            (c["recorded_after_first_symptom"], build.parse_time(c["time"]) > late)
            for c in e["recent_changes"]
            if c["source"] == "postgresql_configuration"
        ]
        self.assertTrue(marks)
        self.assertTrue(all(got == want for got, want in marks), marks)

    def test_first_symptom_ignores_waits_that_may_be_over_or_unrelated(self):
        old_run = lock_row("2026-12-11T11:27:00Z", "pg-primary", "waiter", 2, blocked_by="{1}", wait="11")
        STATE["locks"] = [old_run]  # over 60 s before the first firing, 11:31:15
        e = self.event()
        self.assertEqual(len(e["blocking_sessions"]["sessions"]), 1)
        self.assertIsNone(e["first_symptom"])
        # kept because it is the alert's own instance, but the current wait is the standby's
        STATE["locks"] = [lock_row("2026-12-11T11:31:20Z", "pg-standby", "waiter", 7, wait="30"), old_run]
        e = self.event()
        self.assertEqual(len(e["blocking_sessions"]["sessions"]), 2)
        self.assertEqual(e["first_symptom"]["time"], "2026-12-11T11:30:50.000Z")
        # a wait of two hours began before the window
        STATE["locks"] = [
            lock_row("2026-12-11T11:31:20Z", "pg-primary", "waiter", 2, blocked_by="{1}", wait="20"),
            lock_row("2026-12-11T11:31:20Z", "pg-primary", "waiter", 50, blocked_by="{40}", wait="7200"),
        ]
        self.assertEqual(self.event()["first_symptom"]["time"], "2026-12-11T11:31:00.000Z")

    def symptom_of(self, time_, wait):
        STATE["locks"] = [lock_row(time_, "pg-primary", "waiter", 2, blocked_by="{1}", wait=str(wait))]
        e = self.event()
        return e["first_symptom"] and e["first_symptom"]["time"], e

    def test_first_symptom_bounds(self):
        # a run counts from 60 s before the first firing (11:31:15) on
        self.assertEqual(self.symptom_of("2026-12-11T11:30:15Z", 11)[0], "2026-12-11T11:30:04.000Z")
        self.assertIsNone(self.symptom_of("2026-12-11T11:30:14.9Z", 11)[0])
        # a wait counts when it began at the window's start or later
        read = build.parse_time("2026-12-11T11:31:20Z")
        start = build.parse_time(self.event()["window"]["start"])
        age = int((read - start).total_seconds())
        self.assertEqual(self.symptom_of("2026-12-11T11:31:20Z", age)[0], build.fmt_precise(start))
        self.assertIsNone(self.symptom_of("2026-12-11T11:31:20Z", age + 1)[0])

    def test_first_symptom_marks_a_later_configuration_change(self):
        _, e = self.symptom_of("2026-12-11T11:31:20Z", 120)  # from 11:29:20
        marks = {c["message"]: c["recorded_after_first_symptom"] for c in e["recent_changes"]}
        self.assertTrue(marks['parameter "work_mem" changed to "8MB"'])

    def test_first_symptom_counts_a_wait_the_cap_cuts(self):
        at = "2026-12-11T11:31:20Z"
        STATE["locks"] = [
            *(lock_row(at, "pg-primary", "waiter", n, blocks="1", blocked_by="{1}", wait="20") for n in range(2, 22)),
            lock_row(at, "pg-primary", "waiter", 99, blocked_by="{1}", wait="50"),
        ]
        e = self.event()
        self.assertNotIn(99, [s["pid"] for s in e["blocking_sessions"]["sessions"]])
        self.assertEqual(e["first_symptom"]["time"], "2026-12-11T11:30:30.000Z")

    def test_no_first_symptom_without_a_wait_age(self):
        STATE["locks"] = [lock_row("2026-12-11T11:31:20Z", "pg-primary", "blocker", 1, blocks="1", xact="90")]
        e = self.event()
        self.assertIsNone(e["first_symptom"])
        self.assertFalse(any("recorded_after_first_symptom" in c for c in e["recent_changes"]))

    def test_blocking_sessions_drop_an_old_run_of_another_instance(self):
        STATE["locks"] = [
            lock_row("2026-12-11T11:31:20Z", "pg-primary", "blocker", 1, blocks="1"),
            lock_row("2026-12-11T11:30:19Z", "pg-standby", "blocker", 2, blocks="9", cut="true"),  # 61 s older
            lock_row("2026-12-11T11:30:20Z", "pg-subscriber", "blocker", 3, blocks="1"),  # 60 s older
        ]
        b = self.event()["blocking_sessions"]
        self.assertEqual(([s["pid"] for s in b["sessions"]], b["truncated"]), ([1, 3], False))

    def test_blocking_sessions_say_where_each_session_came_from(self):
        def row(pid, **attributes):
            return {**lock_row("2026-12-11T11:31:20Z", "pg-primary", "blocker", pid, blocks="1"), **attributes}

        start = "postgresql.backend.connection.start"
        STATE["locks"] = [
            row(1, **{"network.peer.port": "-1", start: "2026-12-11T10:00:00Z"}),
            row(2, **{"network.peer.address": "10.0.0.7", "network.peer.port": "50312"}),
            # without pg_monitor, a background process, or a record of an older query: not known
            row(3, **{"network.peer.address": "", "network.peer.port": "", start: ""}),
            row(4),
        ]
        self.assertEqual(
            [(s["pid"], s["connected_from"], s["connected_at"]) for s in self.event()["blocking_sessions"]["sessions"]],
            [
                (1, "local socket", "2026-12-11T10:00:00Z"),
                (2, "10.0.0.7", None),
                (3, None, None),
                (4, None, None),
            ],
        )

    def test_blocking_sessions_keep_the_old_run_of_the_alert_instance(self):
        STATE["locks"] = [
            lock_row("2026-12-11T11:32:05Z", "pg-standby", "blocker", 2, blocks="9"),
            lock_row("2026-12-11T11:30:50Z", "pg-primary", "blocker", 1, blocks="1"),  # 75 s older, the alert's own
        ]
        self.assertEqual([s["pid"] for s in self.event()["blocking_sessions"]["sessions"]], [1, 2])

    def test_blocking_sessions_blocker_before_a_waiter_that_blocks_more(self):
        STATE["locks"] = [
            lock_row("2026-12-11T11:31:20Z", "pg-primary", "waiter", 2, blocks="9", blocked_by="{1}", wait="20"),
            lock_row("2026-12-11T11:31:20Z", "pg-primary", "blocker", 1, blocks="1"),
        ]
        self.assertEqual([s["pid"] for s in self.event()["blocking_sessions"]["sessions"]], [1, 2])

    def test_blocking_sessions_truncated_by_the_records_and_not_looked_up(self):
        STATE["locks"] = [lock_row("2026-12-11T11:31:20Z", "pg-primary", "waiter", 5, blocked_by="", cut="true")]
        b = self.event()["blocking_sessions"]
        self.assertEqual((b["truncated"], b["sessions"][0]["blocked_by"]), (True, None))

    def test_blocking_sessions_cut_url_is_masked(self):
        head = "SELECT dblink('postgresql://app:"
        statement = (head + "SeCr3tVal" * 40)[: build.STATEMENT_CUT]
        STATE["locks"] = [lock_row("2026-12-11T11:31:20Z", "pg-primary", "blocker", 1, statement=statement)]
        e = self.event()
        self.assertEqual(e["blocking_sessions"]["sessions"][0]["statement"], "SELECT dblink(?")
        self.assertEqual(e["redactions"], 2)  # the URL, then the literal that holds it
        # a statement that was not cut keeps a URL without a password at its end
        STATE["locks"] = [lock_row("2026-12-11T11:31:20Z", "pg-primary", "blocker", 1, statement="x http://h:?")]
        e = self.event()
        self.assertEqual(e["blocking_sessions"]["sessions"][0]["statement"], "x http://h:?")

    def test_blocking_sessions_cap_and_none(self):
        self.assertEqual(self.event()["blocking_sessions"]["sessions"], [])
        STATE["locks"] = [lock_row("2026-12-11T11:31:20Z", "pg-primary", "waiter", n) for n in range(12)] + [
            lock_row("2026-12-11T11:31:21Z", "pg-standby", "blocker", n, blocks="1") for n in range(12)
        ]
        b = self.event()["blocking_sessions"]
        self.assertEqual((len(b["sessions"]), b["truncated"]), (20, True))
        STATE["locks"] = STATE["locks"][:20]  # exactly the cap and no flag: nothing was cut
        self.assertFalse(self.event()["blocking_sessions"]["truncated"])
        # the cap cuts the other instance, not the alert's own
        self.assertEqual([s["instance"] for s in b["sessions"]], ["pg-primary"] * 12 + ["pg-standby"] * 8)

    def test_blocking_sessions_statement_is_redacted(self):
        STATE["locks"] = [
            lock_row("2026-12-11T11:31:20Z", "pg-primary", "blocker", 1, statement="ALTER ROLE x PASSWORD 'SeCr3tVal'")
        ]
        e = self.event()
        self.assertNotIn("SeCr3tVal", json.dumps(e))
        self.assertEqual(e["blocking_sessions"]["sessions"][0]["statement"], "ALTER ROLE x PASSWORD ***")
        self.assertEqual(e["redactions"], 1)

    def test_log_cap(self):
        STATE["lines"] = 80
        e = self.event()
        self.assertEqual(len(e["logs"]["lines"]), 50)
        self.assertTrue(e["logs"]["truncated"])
        STATE["lines"] = 50
        e = self.event()
        self.assertEqual((len(e["logs"]["lines"]), e["logs"]["truncated"]), (50, False))
        self.assertIn('service.instance.id:="pg-primary"', e["logs"]["query"])
        self.assertIn('obenhub.cluster.name:="slice1"', e["logs"]["query"])
        self.assertIn("error_severity:in(WARNING, ERROR, FATAL, PANIC)", e["logs"]["query"])

    def test_log_lines_keep_lock_waits_and_drop_other_log_lines(self):
        def log(msg):
            return {"_time": "2026-12-11T11:36:00Z", "error_severity": "LOG", "state_code": "", "_msg": msg}

        waits = [
            "process 424182 still waiting for AccessShareLock on relation 17060 of database 5 after 1000.105 ms",
            "process 7 acquired ShareLock on transaction 745 after 2500.001 ms",
            "process 7 failed to acquire ShareLock on transaction 745 after 1000.000 ms",
            "process 7 avoided deadlock for ShareLock on transaction 745 by rearranging queue order after 1000.000 ms",
            "process 7 detected deadlock while waiting for ShareLock on transaction 745 after 1000.000 ms",
        ]
        other = [
            "checkpoint starting: time",
            "automatic vacuum of table x: index scans: 1",
            "the process 7 still waiting for a coffee",  # not at the start of the message
            "process abc still waiting for x on y after 1 ms",
        ]
        STATE["extra_rows"] = [log(m) for m in waits + other]
        e = self.event()
        messages = [line["message"] for line in e["logs"]["lines"]]
        for m in waits:
            self.assertIn(m, messages)
        for m in other:
            self.assertNotIn(m, messages)
        self.assertEqual(e["logs"]["lines"][0]["severity"], "LOG")
        # the same regex is in the LogsQL the server runs
        self.assertIn("error_severity:=LOG _msg:~", e["logs"]["query"])
        self.assertIn("still waiting for", e["logs"]["query"])

    def test_diagnostic_log_pattern(self):
        for ok in (
            "process 1 still waiting for ShareLock on transaction 5 after 1000.1 ms",
            "process 12 acquired ExclusiveLock on x after 3 ms",
        ):
            self.assertTrue(build.DIAGNOSTIC_LOG.match(ok), ok)
        for no in ("process 1 terminated with signal 9", "checkpoint complete", " process 1 acquired x"):
            self.assertIsNone(build.DIAGNOSTIC_LOG.match(no), no)

    def oracle_event(self, rows, instance="CDB19"):
        STATE.update(service="oracledb", instance=instance, oracle=rows)
        return self.event(instance=instance)

    def test_oracle_log_query_and_lines(self):
        waited = "Thread 1 cannot allocate new log, sequence 37\nCheckpoint not complete\n  Current log# 3"
        rows = [
            entry("2026-12-11T11:30:05Z", waited),
            entry("2026-12-11T11:30:04Z", "Errors in file x.trc:\nORA-16037: canceled", "ERROR", code="ORA-16037"),
            entry("2026-12-11T11:30:03Z", "WARNING: inbound connection timed out (ORA-3136)", "WARN", code="ORA-03136"),
            entry("2026-12-11T11:30:02Z", "PR00 (PID:1): Media Recovery Waiting for T-1.S-35"),
            entry("2026-12-11T11:30:01Z", "PR00 (PID:1): Media Recovery Waiting for T-1.S-36 (in transit)"),
            entry("2026-12-11T11:30:00Z", "Thread 1 advanced to log sequence 38 (LGWR switch)"),
            entry("2026-12-11T11:29:59Z", "ALTER SYSTEM ARCHIVE LOG"),
            entry("2026-12-11T11:29:58Z", "ARC2 (PID:1): Archived Log entry 9 added for T-1.S-37"),
        ]
        e = self.oracle_event(rows)
        self.assertEqual([line["message"] for line in e["logs"]["lines"]], [r["_msg"] for r in rows[:4]])
        self.assertEqual([line["severity"] for line in e["logs"]["lines"]], ["INFO", "ERROR", "WARN", "INFO"])
        self.assertEqual([line["state_code"] for line in e["logs"]["lines"]], [None, "ORA-16037", "ORA-03136", None])
        self.assertEqual(e["logs"]["counts"]["error_severity"], {"ERROR": 1, "INFO": 2, "WARN": 1})
        self.assertEqual(e["logs"]["counts"]["state_code"], {"none": 2, "ORA-16037": 1, "ORA-03136": 1})
        query = e["logs"]["query"]
        for part in (
            'service.instance.id:="CDB19"',
            "service.name:=oracledb",
            'scope.name:~"/filelogreceiver$"',
            "-event_name:*",
            "severity_text:in(WARN, ERROR)",
        ):
            self.assertIn(part, query)
        self.assertNotIn("error_severity", query)

    def test_oracle_log_cap_keeps_errors_before_info(self):
        rows = [entry("2026-12-11T11:20:00Z", "ORA-00600: x", "ERROR", code="ORA-00600")]
        rows += [entry(f"2026-12-11T11:30:{i:02d}Z", "LGWR: RT_PMODE: x") for i in range(60)]
        e = self.oracle_event(rows)
        self.assertEqual((len(e["logs"]["lines"]), e["logs"]["truncated"]), (50, True))
        self.assertEqual(e["logs"]["lines"][-1]["state_code"], "ORA-00600")
        self.assertEqual(e["logs"]["lines"][0]["time"], "2026-12-11T11:30:59.000Z")

    def test_oracle_statements_are_the_changes_of_the_whole_cluster(self):
        reset = "ALTER SYSTEM SET log_archive_dest_state_2='RESET' SCOPE=BOTH;"
        pdb = "PDB19(3):ALTER TABLESPACE X OFFLINE NORMAL\nPDB19(3):Completed: ALTER TABLESPACE X OFFLINE NORMAL"
        second = "Completed: ALTER DATABASE CLOSE NORMAL\nalter database dismount"
        rows = [
            entry("2026-12-11T11:30:00Z", reset),
            entry("2026-12-11T11:29:00Z", pdb),
            entry("2026-12-11T11:28:00Z", second, instance="CDB19_STBY"),
            entry("2026-12-11T11:27:00Z", "ALTER SYSTEM ARCHIVE LOG"),
            entry("2026-12-11T11:26:00Z", "Completed: ALTER DATABASE DISMOUNT"),
        ]
        e = self.oracle_event(rows, instance="CDB19_STBY")
        self.assertEqual(
            [c["message"] for c in e["recent_changes"]], [reset, pdb.splitlines()[0], "alter database dismount"]
        )
        self.assertEqual([c["instance"] for c in e["recent_changes"]], ["CDB19", "CDB19", "CDB19_STBY"])
        self.assertEqual({c["source"] for c in e["recent_changes"]}, {"oracle_alert_log"})
        sent = next(f["query"] for _, f in QUERIES if "ALTER +SYSTEM" in f.get("query", ""))
        self.assertIn('obenhub.cluster.name:="slice1"', sent)
        self.assertNotIn("service.instance.id:=", sent)
        self.assertIn("_time:[2026-12-10T11:31:15Z", sent)

    def test_oracle_statement_repeats_are_one_entry(self):
        x, y = "ALTER SYSTEM SET x=1 SCOPE=BOTH;", "ALTER SYSTEM SET y=1 SCOPE=BOTH;"
        rows = [
            entry("2026-12-11T11:33:00Z", x),  # after the first firing at 11:31:15
            entry("2026-12-11T11:30:00Z", f"noise\n{x}\nnoise\n{y}"),
            entry("2026-12-11T10:00:00Z", x + "\nStarting background process NSV0"),
            entry("2026-12-11T09:00:00Z", x, instance="CDB19_STBY"),
        ]
        got = [
            (c["time"].replace(".000", ""), c["message"], c["instance"], c["occurrences"])
            for c in self.oracle_event(rows)["recent_changes"]
        ]
        self.assertEqual(got[0], ("2026-12-11T11:33:00Z", x, "CDB19", 1))
        self.assertEqual(
            sorted(got[1:3]), [("2026-12-11T11:30:00Z", x, "CDB19", 2), ("2026-12-11T11:30:00Z", y, "CDB19", 1)]
        )
        self.assertEqual(got[3:], [("2026-12-11T09:00:00Z", x, "CDB19_STBY", 1)])

    def oracle_messages(self, *messages):
        rows = [entry(f"2026-12-11T11:{29 - n}:00Z", m) for n, m in enumerate(messages)]
        return [(c["message"], c["occurrences"]) for c in self.oracle_event(rows)["recent_changes"]]

    def test_oracle_statement_text(self):
        add = "ALTER DATABASE ADD STANDBY LOGFILE GROUP g"
        got = self.oracle_messages(
            "banner\nCREATE TABLESPACE T\nDATAFILE x\n  SIZE y\nStarting background process NSV0",
            f"{build.ORACLE_ADVICE} to create\n{add}",
            "ALTER DATABASE FORCE LOGGING command is waiting for existing direct writes.",
            add,
            "\n".join(["ALTER DATABASE OPEN", *["  more"] * 20]),
        )
        long = "\n".join(["ALTER DATABASE OPEN", *["  more"] * 9, "…[cut]"])
        self.assertEqual(got, [("CREATE TABLESPACE T\nDATAFILE x\n  SIZE y", 1), (add, 1), (long, 1)])

    def test_oracle_statements_that_differ_stay_apart(self):
        got = self.oracle_messages("ALTER DATABASE DATAFILE a\nRESIZE x", "ALTER DATABASE DATAFILE a\nOFFLINE DROP")
        self.assertEqual([n for _, n in got], [1, 1])
        for first, one, other in (
            ("ALTER PLUGGABLE DATABASE p", "OPEN READ WRITE", "CLOSE IMMEDIATE"),
            ("ALTER TABLESPACE u", "BEGIN BACKUP", "END BACKUP"),
            ("ALTER DATABASE", "FORCE LOGGING", "NO FORCE LOGGING"),
            ("PDB19(3):ALTER TABLESPACE u", "PDB19(3):OFFLINE", "PDB19(3):ONLINE"),
        ):
            with self.subTest(first):
                got = self.oracle_messages(f"{first}\n{one}", f"{first}\n{other}")
                self.assertEqual(got, [(f"{first}\n{one}", 1), (f"{first}\n{other}", 1)])
        tail = "CREATE TABLESPACE t\n" + "  x,\n" * 12
        self.assertEqual(
            [n for _, n in self.oracle_messages(tail + "OFFLINE", tail + "ONLINE")], [1, 1]
        )  # past the cut
        got = self.oracle_messages("ALTER DATABASE OPEN", "ALTER DATABASE OPEN\n  Current log# x seq# y mem# z")
        self.assertEqual(got, [("ALTER DATABASE OPEN", 2)])
        got = self.oracle_messages("ALTER SYSTEM SET a=b;\nwhatever follows\nALTER DATABASE OPEN\nALTER DATABASE MOUNT")
        self.assertEqual(
            sorted(m for m, _ in got), ["ALTER DATABASE MOUNT", "ALTER DATABASE OPEN", "ALTER SYSTEM SET a=b;"]
        )
        got = self.oracle_messages(*(f"ALTER DATABASE SWITCHOVER TO X [Process Id: {n}] (X)" for n in (17, 18)))
        self.assertEqual([n for _, n in got], [2])

    def test_oracle_statement_after_a_secret_is_masked(self):
        got = self.oracle_messages("x password:\nALTER SYSTEM SET a='s3cr3t';")
        self.assertEqual(got, [("x password:***", 1)])

    def test_oracle_statement_cap(self):
        def rows(names, minute):
            return [entry(f"2026-12-11T{minute}:{i:02d}Z", f"ALTER SYSTEM SET {n}=1;") for i, n in enumerate(names)]

        def names(e):
            return [re.search(r"SET (\w+)=", c["message"]).group(1) for c in e["recent_changes"] if "instance" in c]

        often = [f"often{i}" for i in range(20)]
        new = [*(f"new{i}" for i in range(24)), "often0"]  # often0 again just before the first firing, 11:31:15
        old = [f"rare{i}" for i in range(10)]
        late = [f"late{i}" for i in range(30)]
        data = rows(old, "09:00") + rows(often, "09:10") + rows(often, "09:20") + rows(new, "11:30")
        e = self.oracle_event(data)
        self.assertEqual((len(names(e)), e["recent_changes_truncated"]), (50, True))
        self.assertEqual({*often, *new, *old} - set(names(e)), {f"often{i}" for i in range(1, 5)})
        times = [c["time"] for c in e["recent_changes"]]
        self.assertEqual(times, sorted(times, reverse=True))
        # what came after the firing pushes out nothing that came before it
        before = set(names(e))
        self.assertEqual(set(names(self.oracle_event(data + rows(late, "11:33")))), before)
        # with change records 25 statements are left: the newest 12, then the rare ones, the newer first
        STATE["deployments"] = [change_row("2026-12-11T11:20:00Z", f"release {i}") for i in range(30)]
        rare = [f"rare{i}" for i in range(20)]
        e = self.oracle_event(
            rows(rare, "09:00") + rows(often, "09:10") + rows(often, "09:20") + rows(new[:12], "11:30")
        )
        self.assertEqual((len(e["recent_changes"]), len(names(e))), (50, 25))
        self.assertEqual(set(names(e)), {*new[:12], *rare[-13:]})
        STATE["deployments"] = []
        e = self.oracle_event(data[:40])
        self.assertEqual((len(names(e)), e["recent_changes_truncated"]), (30, False))

    def test_oracle_statement_at_the_first_firing_counts_as_before(self):
        rows = [entry(t, "ALTER DATABASE OPEN") for t in (START, "2026-12-11T11:00:00Z")]
        self.assertEqual([c["occurrences"] for c in self.oracle_event(rows)["recent_changes"]], [2])

    def test_oracle_long_statement_is_cut_with_a_note(self):
        e = self.oracle_event([entry("2026-12-11T11:30:00Z", "ALTER DATABASE OPEN " + "x" * 5000)])
        self.assertTrue(any("were cut at" in n for n in e["notes"]))

    def test_oracle_statement_row_limit_is_a_cut(self):
        many = [entry("2026-12-11T11:30:00Z", "ALTER DATABASE OPEN")] * (build.MAX_ORACLE_ROWS + 1)
        e = self.oracle_event(many)
        self.assertEqual((e["recent_changes"][0]["occurrences"], e["recent_changes_truncated"]), (1000, True))
        self.assertFalse(self.oracle_event(many[1:])["recent_changes_truncated"])

    def test_oracle_statement_secrets_are_masked(self):
        rows = [
            entry("2026-12-11T11:30:00Z", 'ALTER SYSTEM SET ENCRYPTION KEY IDENTIFIED BY "s3cr3t"'),
            entry("2026-12-11T11:29:00Z", "ALTER DATABASE LINK l CONNECT TO u IDENTIFIED BY VALUES 's3cr3t'"),
            entry("2026-12-11T11:28:00Z", "ALTER SYSTEM SET x='password=s3cr3t' SCOPE=BOTH;"),
        ]
        e = self.oracle_event(rows)
        self.assertNotIn("s3cr3t", json.dumps(e))
        self.assertEqual(e["redactions"], 4)  # the third value is also an unterminated literal after `***`
        self.assertEqual(build.Redactor().text("identified by x"), "identified by ***")

    def test_oracle_coverage(self):
        line = entry("2026-12-11T11:00:00Z", "ALTER SYSTEM ARCHIVE LOG")
        cover = self.coverage(self.oracle_event([line]), "oracle_alert_log")
        self.assertTrue(cover["reports"])
        self.assertIn("CDB19 at 2026-12-11T11:00:00Z", cover["statement"])
        other = {**line, "service.instance.id": "CDB19_STBY"}
        e = self.oracle_event([other])
        cover = self.coverage(e, "oracle_alert_log")
        self.assertFalse(cover["reports"])
        self.assertIn("may NOT be visible", cover["statement"])
        self.assertNotIn("PostgreSQL", json.dumps(e["recent_changes_coverage"]))
        self.assertEqual(
            [s["source"] for s in e["recent_changes_coverage"]["sources"]], ["oracle_alert_log", "deployment_records"]
        )

    def unlabelled_service(self, lab, instance, cluster):
        """An event of an alert without a service_name label, with these instance and cluster labels."""
        STATE.update(service=None, instance=instance or None, cluster=cluster, oracle=self.pair_rows())
        return self.event(lab=lab, instance=instance)

    def pair_rows(self):
        return [
            entry("2026-12-11T11:30:00Z", "Starting ORACLE instance (normal)"),
            entry("2026-12-11T11:29:00Z", "DBROLE: x", instance="CDB19_STBY"),
        ]

    def assert_oracle(self, event, how):
        self.assertIsNone(event["target"]["service.name"])
        self.assertTrue(all("instance" in line for line in event["logs"]["lines"]))
        self.assertIn("statement", event["blocking_sessions"])
        self.assertEqual(event["recent_changes_coverage"]["sources"][0]["source"], "oracle_alert_log")
        note = next(n for n in event["notes"] if "no service.name" in n)
        self.assertIn(how, note)

    def test_oracle_service_from_the_inventory_instance(self):
        for cluster in ("cdb19", None):
            e = self.unlabelled_service("oracle", "CDB19", cluster)
            self.assert_oracle(e, "the target CDB19 of lab/oracle/targets.json")
            self.assertEqual([line["instance"] for line in e["logs"]["lines"]], ["CDB19"])

    def test_oracle_service_from_the_cluster_and_instance_on_lines(self):
        e = self.unlabelled_service("oracle", "", "cdb19")
        self.assert_oracle(e, "the targets of cluster cdb19")
        self.assertEqual([line["instance"] for line in e["logs"]["lines"]], ["CDB19", "CDB19_STBY"])
        self.assertIsNone(e["inventory"])

    def test_an_instance_the_inventory_lacks_is_decided_by_the_rule_file(self):
        target = dict.fromkeys(build.TARGET_KEYS) | {
            "service.instance.id": "CDB19_NEW",
            "obenhub.cluster.name": "cdb19",
        }
        service, how = build.target_service("oracle", target, {"file": "/etc/vmalert/pack/oracledb-dg.yml"})
        self.assertEqual((service, how), ("oracledb", "the rule file oracledb-dg.yml"))
        for rule in ({"file": "/etc/vmalert/pack/host.yml"}, None):
            with self.subTest(rule):
                self.assertEqual(build.target_service("oracle", target, rule), (None, None))

    def test_oracle_service_from_the_rule_file(self):
        rule = dict(GROUPS["/a"][0])
        with mock.patch.dict(GROUPS, {"/a": [{**rule, "file": "/etc/vmalert/pack/oracledb-dg.yml"}]}):
            STATE.update(service=None, instance=None, cluster=None)
            e = self.event(lab="oracle", instance="")
        self.assertIn("inferred from the rule file oracledb-dg.yml", "\n".join(e["notes"]))
        self.assertIn("statement", e["blocking_sessions"])
        self.assertIsNone(e["logs"]["query"])

    def test_host_alert_of_the_oracle_lab_is_not_oracle(self):
        for service, instance in (("host", "ora-au-lab"), (None, "ora-au-lab")):
            STATE.update(service=service, instance=instance, cluster=None)
            e = self.event(lab="oracle", instance=instance)
            self.assertFalse(e["blocking_sessions"]["reports"])
            self.assertIn("error_severity", e["logs"]["query"])
            self.assertFalse([n for n in e["notes"] if "Oracle" in n])

    def test_oracle_redaction(self):
        masked = {
            'IDENTIFIED BY"S3cr3t"': "IDENTIFIED BY***",
            "IDENTIFIED /*x*/ BY S3cr3t": "IDENTIFIED /*x*/ BY ***",
            "IDENTIFIED BY/*x*/S3cr3t": "IDENTIFIED BY/*x*/***",
            "identified by values 'S3cr3t'": "identified by values ***",
            "USING 'sys/S3cr3t@//host:1521/CDB19'": "USING 'sys/***@//host:1521/CDB19'",
            "SERVICE=sys/S3cr3t@cdb19_stby": "SERVICE=sys/***@cdb19_stby",
            "CONNECT sys/S3cr3t@cdb19": "CONNECT sys/***@cdb19",
            'sys/"a b@c"@cdb19': "sys/***@cdb19",
            "C##OBENHUB/S3@cr3t@cdb19 x": "C##OBENHUB/***@cdb19 x",
            "WITH SECRET S3cr3t TO x": "WITH SECRET ***",
            "ADD SECRET S3cr3t FOR CLIENT 'a'": "ADD SECRET ***",
        }
        for text, want in masked.items():
            redactor = build.Redactor(oracle=True)
            self.assertEqual(redactor.text(text), want)
            self.assertEqual(redactor.count, 1, text)
            self.assertEqual(redactor.text(want), want)
        plain = (
            "/u02/fra/CDB19_STBY/x@y",
            "Errors in file /u01/app/oracle/diag/rdbms/cdb19/CDB19/trace/a@b.trc:",
            "Shutdown is initiated by sqlplus@ora-au-lab.lab.local (TNS V1-V3).",
            "ALTER SYSTEM SET fal_server='cdb19_stby' SCOPE=BOTH;",
            "Identified database type as 'PHYSICAL'",
            "the secret of the archive/redo ratio",
        )
        for text in plain:
            self.assertEqual(build.Redactor(oracle=True).text(text), text)
        self.assertEqual(build.Redactor().text("CONNECT sys/S3cr3t@cdb19"), "CONNECT sys/S3cr3t@cdb19")

    def test_oracle_redaction_is_linear(self):
        redactor = build.Redactor(oracle=True)
        for unit in ("=a/(", " a/@@@@", "IDENTIFIED /*", "IDENTIFIED ", "WITH --", 'a/"', "sys/x@ "):
            text = (unit * 4096)[:4096]
            started = time.monotonic()
            redactor.text(text)
            self.assertLess(time.monotonic() - started, 1, unit)

    def test_oracle_searches_its_own_lock_records_only(self):
        STATE["locks"] = [lock_row("2026-12-11T11:31:20Z", "pg-primary", "waiter", 2, wait="20")]
        e = self.oracle_event([])
        self.assertEqual(e["blocking_sessions"]["sessions"], [])
        self.assertIsNone(e["first_symptom"])
        self.assertIn("oracledb.lock.role:*", e["blocking_sessions"]["query"])
        self.assertFalse([f for _, f in QUERIES if "postgresql.lock.role" in f.get("query", "")])

    # one planted value in every field that carries statement text; none may be anywhere in the event
    PLANTED = "Pl4ntedV4lue"

    def planted(self, event):
        text = json.dumps(event)
        self.assertNotIn(self.PLANTED, text)
        self.assertNotIn("987654321", text)

    def test_planted_literal_in_every_postgresql_statement_field(self):
        v = self.PLANTED
        update = f"UPDATE users SET passwd = '{v}', card = 987654321 -- {v}"
        STATE["locks"] = [
            lock_row("2026-12-11T11:31:20Z", "pg-primary", "blocker", 113, blocks="1", statement=update),
            lock_row(
                "2026-12-11T11:31:20Z",
                "pg-primary",
                "waiter",
                122,
                blocked_by="{113}",
                statement=f"SELECT * FROM stock_levels2 WHERE ssn = $${v}$$ AND id = $1 FOR UPDATE /* {v}",
                cut="true",
            ),
        ]
        messages = [
            f"duration: 1203.442 ms  statement: {update}",
            f"duration: 12 ms  execute <unnamed>: SELECT E'a\\'{v}'",
            f"STATEMENT:  INSERT INTO api_keys VALUES ('{v}', 987654321)",
            f"DETAIL:  Key (ssn)=({v}) already exists.",
            f"DETAIL:  Failing row contains (1, {v}).",
            f"canceling statement; QUERY: SELECT '{v}",
            f"statement: SELECT '{v}' \\g",
        ]
        STATE["extra_rows"] = [
            {"_time": f"2026-12-11T11:36:{i:02d}Z", "error_severity": "ERROR", "state_code": "", "_msg": m}
            for i, m in enumerate(messages)
        ]
        STATE["deployments"] = [
            {**change_row("2026-12-11T11:20:00Z"), "_msg": f"ALTER TABLE t ALTER c SET DEFAULT '{v}'"},
        ]
        e = self.event()
        self.planted(e)
        self.assertIn("ALTER TABLE t ALTER c SET DEFAULT ?", [c["message"] for c in e["recent_changes"]])
        blocker, waiter = e["blocking_sessions"]["sessions"]
        self.assertEqual(blocker["statement"], "UPDATE users SET passwd = ?, card = ? -- ?")
        self.assertEqual(waiter["statement"], "SELECT * FROM stock_levels2 WHERE ssn = ? AND id = $1 FOR UPDATE ?")
        lines = [line["message"] for line in e["logs"]["lines"]][: len(messages)]
        self.assertEqual(lines[0], "duration: 1203.442 ms  statement: UPDATE users SET passwd = ?, card = ? -- ?")
        self.assertEqual(lines[3], "DETAIL:  Key (ssn)=(?) already exists.")
        self.assertEqual(lines[6], f"statement: {sqlmask.UNREADABLE}")
        self.assertGreaterEqual(e["redactions"], 12)

    def test_planted_literal_in_every_oracle_statement_field(self):
        v = self.PLANTED
        rows = [
            entry("2026-12-11T11:30:00Z", f"ALTER DATABASE OPEN /* {v} */", "ERROR", code="ORA-01000"),
            entry("2026-12-11T11:29:00Z", f"PDB19(3):ALTER TABLESPACE X ADD DATAFILE q'[{v}]' SIZE 987654321"),
            entry("2026-12-11T11:28:00Z", f"ORA-1109 signalled during: ALTER DATABASE x '{v}'...", "WARN"),
            entry("2026-12-11T11:27:00Z", f"ALTER SYSTEM SET log_password='{v}' SCOPE=BOTH;"),
        ]
        e = self.oracle_event(rows)
        self.planted(e)
        messages = [c["message"] for c in e["recent_changes"]]
        self.assertIn("PDB19(3):ALTER TABLESPACE X ADD DATAFILE ? SIZE ?", messages)
        self.assertIn("ORA-1109 signalled during: ALTER DATABASE x ?...", [x["message"] for x in e["logs"]["lines"]])

    def oracle_blocking(self, locks, instance="CDB19"):
        STATE["locks"] = locks
        return self.oracle_event([], instance=instance)

    def test_oracle_lock_row_has_the_attributes_the_query_writes(self):
        query = (build.ROOT / "packs" / "oracledb-dg" / "queries-locks.yaml").read_text(encoding="utf-8")
        written = json.loads(re.search(r"attribute_columns: (\[[^\]]*\])", query).group(1))
        self.assertEqual(tuple(written), ORACLE_LOCK_ATTRIBUTES)

    def test_oracle_blocking_chain_as_recorded(self):
        STATE["deployments"] = []
        e = self.oracle_blocking(list(reversed(oracle_chain())))
        b = e["blocking_sessions"]
        self.assertEqual(
            b["query"],
            '_time:[2026-12-11T11:26:15Z, 2026-12-11T11:32:15Z] obenhub.cluster.name:="slice1" '
            "oracledb.lock.role:* | sort by (_time desc)",
        )
        self.assertTrue(b["reports"])
        self.assertIn("read on the primary only. These are the newest ones", b["statement"])
        self.assertFalse(b["truncated"])
        blocker, middle, last = b["sessions"]
        self.assertEqual(
            blocker,
            {
                "time": "2026-12-11T11:31:20.000Z",
                "instance": "CDB19",
                "role": "blocker",
                "pid": 157,
                "blocks": 1,
                "blocked_by": [],
                "wait_age": None,
                "transaction_age": 21,
                "database": "PDB19",
                "user": "SYS",
                "application": SQLPLUS,
                "state": "INACTIVE",
                "statement": "update system.obenhub_try set v=? ? where id=?",
                "serial": 8358,
                "object_id": None,
                "root_blocker": None,
                "previous_statement": True,
            },
        )
        self.assertEqual(
            [
                (s["pid"], s["blocked_by"], s["root_blocker"], s["wait_age"], s["object_id"], s["previous_statement"])
                for s in (middle, last)
            ],
            [(154, [157], 157, 16, 77908, False), (407, [154], 157, 11, 77908, False)],
        )
        self.assertEqual(
            [middle["statement"], last["statement"], last["transaction_age"]],
            ["update system.obenhub_try set v=? ?", "update system.obenhub_try set v=? where id=?", None],
        )
        self.assertEqual(e["redactions"], 0)
        self.assertEqual(e["first_symptom"], {"time": "2026-12-11T11:31:04.000Z", "statement": build.ORACLE_SYMPTOM})
        self.assertIn("a wait on another session", build.ORACLE_SYMPTOM)
        self.assertNotIn("lock wait", build.ORACLE_SYMPTOM)
        self.assertFalse([n for n in e["notes"] if "blocking" in n])

    def test_oracle_blocking_none_is_null(self):
        at = "2026-12-11T11:31:20Z"
        empty = {"user": "none", "container": "none", "status": "none", "program": "none", "module": "none"}
        e = self.oracle_blocking(
            [
                oracle_lock_row(at, 9, 1, role="blocker", blocks="1", **empty),
                oracle_lock_row(at, 10, 2, statement="none", text="none", **empty),
            ]
        )
        for session in e["blocking_sessions"]["sessions"]:
            for key in (
                "wait_age",
                "transaction_age",
                "database",
                "user",
                "application",
                "state",
                "statement",
                "object_id",
                "root_blocker",
                "previous_statement",
            ):
                self.assertIsNone(session[key], (session["pid"], key))
        blocker, waiter = e["blocking_sessions"]["sessions"]
        self.assertEqual((blocker["blocked_by"], waiter["blocked_by"]), ([], None))
        self.assertIsNone(e["first_symptom"])
        # the module names the application; without one, the program does
        e = self.oracle_blocking([oracle_lock_row(at, 1, 1, module="order-api", program="JDBC Thin Client")])
        self.assertEqual(e["blocking_sessions"]["sessions"][0]["application"], "order-api")
        e = self.oracle_blocking([oracle_lock_row(at, 1, 1, module="none", program="JDBC Thin Client")])
        self.assertEqual(e["blocking_sessions"]["sessions"][0]["application"], "JDBC Thin Client")

    def test_oracle_blocking_newest_run_of_every_instance_of_the_cluster(self):
        STATE["locks"] = [
            oracle_lock_row("2026-12-11T11:31:20Z", 1, 1),
            oracle_lock_row("2026-12-11T11:30:50Z", 2, 1),  # an older run of the same instance
            oracle_lock_row("2026-12-11T11:30:19Z", 3, 1, instance="CDB19_STBY", truncated="true"),  # 61 s older
            oracle_lock_row("2026-12-11T11:31:20Z", 4, 1, cluster="other"),
        ]
        b = self.oracle_event([])["blocking_sessions"]
        self.assertEqual(([s["pid"] for s in b["sessions"]], b["truncated"]), ([1], False))
        # an alert of the standby: the primary's records; its own old run is over, it was the primary then
        STATE["locks"] = [
            oracle_lock_row("2026-12-11T11:31:20Z", 1, 1, role="blocker", blocks="5"),
            oracle_lock_row("2026-12-11T11:30:19Z", 3, 1, instance="CDB19_STBY", truncated="true"),
        ]
        b = self.oracle_event([], instance="CDB19_STBY")["blocking_sessions"]
        self.assertEqual(
            ([(s["instance"], s["pid"]) for s in b["sessions"]], b["truncated"]),
            ([("CDB19", 1)], False),
        )

    def test_oracle_blocking_after_a_role_change_keeps_the_current_primary(self):
        # the alert names CDB19, which wrote records until it became the standby: they are over and must not take
        # the cap from the sessions of the current primary
        STATE["locks"] = [
            *(oracle_lock_row("2026-12-11T11:28:00Z", n, 1, wait_duration="900") for n in range(20)),
            *(oracle_lock_row("2026-12-11T11:31:20Z", n, 1, instance="CDB19_STBY") for n in range(100, 120)),
        ]
        e = self.oracle_event([])
        b = e["blocking_sessions"]
        self.assertEqual(
            ([(s["instance"], s["pid"]) for s in b["sessions"]], b["truncated"]),
            ([("CDB19_STBY", n) for n in range(100, 120)], False),
        )
        # both runs are current: no instance comes first, the order is that of the sessions
        STATE["locks"] = [
            oracle_lock_row("2026-12-11T11:31:20Z", 1, 1, wait_duration="11"),
            oracle_lock_row("2026-12-11T11:31:10Z", 2, 1, instance="CDB19_STBY", wait_duration="50"),
        ]
        b = self.oracle_event([])["blocking_sessions"]
        self.assertEqual([s["pid"] for s in b["sessions"]], [2, 1])

    def test_oracle_blocking_truncated_and_cap(self):
        at = "2026-12-11T11:31:20Z"
        self.assertTrue(
            self.oracle_blocking([oracle_lock_row(at, 1, 1, truncated="true")])["blocking_sessions"]["truncated"]
        )
        b = self.oracle_blocking([oracle_lock_row(at, n, 1) for n in range(21)])["blocking_sessions"]
        self.assertEqual((len(b["sessions"]), b["truncated"]), (20, True))

    def test_oracle_blocking_without_a_record_says_what_that_means(self):
        b = self.oracle_blocking([])["blocking_sessions"]
        self.assertEqual((b["reports"], b["sessions"], b["truncated"]), (False, [], False))
        self.assertTrue(b["query"])
        for part in ("nothing was reported", "no wait on another session was over 10 s", "the grant or the receiver"):
            self.assertIn(part, b["statement"])
        e = self.oracle_blocking(oracle_chain("2026-12-10T09:00:00Z"))
        b = e["blocking_sessions"]
        self.assertEqual((b["reports"], b["sessions"]), (True, []))
        for part in ("the last one of this target was at 2026-12-10T09:00:00Z", "were not collected then"):
            self.assertIn(part, b["statement"])
        self.assertIsNone(e["first_symptom"])

    def test_oracle_masked_lock_statements_come_out_unchanged(self):
        masked = (
            "update system.obenhub_try set v=? ? where id=?",
            'SELECT "Col ?" FROM v$session WHERE sid = :1 AND name = :name AND x IN (?, ?) FOR UPDATE',
            "begin app.p#kg.run(p_id => ?, p_name => ?); end;",
            "insert into t values (?,?,?) ?",
            "select ? a from b where c = -? and d > ?.? and e like ? || ?",
        )
        rows = [oracle_lock_row("2026-12-11T11:31:20Z", n, 1, text=text) for n, text in enumerate(masked)]
        e = self.oracle_blocking(rows)
        self.assertEqual([s["statement"] for s in e["blocking_sessions"]["sessions"]], list(masked))
        self.assertEqual(e["redactions"], 0)
        # the secret rules still cut after their words, also where the value is masked already
        e = self.oracle_blocking([oracle_lock_row("2026-12-11T11:31:20Z", 1, 1, text="alter user x identified by ?")])
        self.assertEqual(e["blocking_sessions"]["sessions"][0]["statement"], "alter user x identified by ***")

    def test_oracle_lock_statement_is_redacted(self):
        row = oracle_lock_row("2026-12-11T11:31:20Z", 1, 1, text="select 'SeCr3tVal' from dual where n = 12345")
        e = self.oracle_blocking([row])
        self.assertNotIn("SeCr3tVal", json.dumps(e))
        self.assertEqual(e["blocking_sessions"]["sessions"][0]["statement"], "select ? from dual where n = ?")

    def test_oracle_change_repeated_around_the_wait_is_dated_by_its_first_time(self):
        change = "ALTER SYSTEM SET resource_limit=TRUE;"
        STATE["locks"] = [oracle_lock_row("2026-12-11T11:31:20Z", 1, 1, blocker="2", wait_duration="60")]  # 11:30:20
        e = self.oracle_event([entry("2026-12-11T11:31:00Z", change), entry("2026-12-11T11:30:00Z", change)])
        (got,) = e["recent_changes"]
        self.assertEqual(
            (got["time"], got["first_time"], got["occurrences"], got["recorded_after_first_symptom"]),
            ("2026-12-11T11:31:00.000Z", "2026-12-11T11:30:00.000Z", 2, False),
        )
        (got,) = self.oracle_event([entry("2026-12-11T11:31:00Z", change)])["recent_changes"]
        self.assertNotIn("first_time", got)
        self.assertTrue(got["recorded_after_first_symptom"])

    def test_blocking_sessions_say_what_was_searched(self):
        b = self.event()["blocking_sessions"]
        self.assertEqual((b["reports"], b["sessions"]), (False, []))
        self.assertIn("nothing was reported", b["statement"])
        STATE["locks"] = [lock_row("2026-12-10T09:00:00Z", "pg-primary", "blocker", 1)]
        sent = build.Endpoints(self.env)
        reports, statement = build.blocking_coverage(sent, 'obenhub.cluster.name:="slice1"', False, AT, AT, NOW)
        self.assertTrue(reports)
        self.assertIn("the last one of this target was at 2026-12-10T09:00:00Z", statement)
        STATE["locks"] = [lock_row("2026-12-11T11:31:20Z", "pg-primary", "blocker", 113, blocks="1")]
        b = self.event()["blocking_sessions"]
        self.assertTrue(b["reports"])
        self.assertIn("newest ones", b["statement"])

    def test_host_alert_searches_the_postgresql_log_of_its_instance(self):
        # lab/pgha: the host resource has the service.instance.id of the PostgreSQL server
        STATE.update(service="host")
        logs = self.event()["logs"]
        self.assertIn('service.instance.id:="pg-primary"', logs["query"])
        self.assertTrue(logs["lines"])
        self.assertTrue(logs["reports"])

    def test_pgbouncer_alert_lists_the_lines_of_its_log(self):
        row = {"service.name": "pgbouncer", "service.instance.id": "pgbouncer", "obenhub.cluster.name": "slice1"}
        shutdown = "got SIGTERM, shutting down, waiting for all clients disconnect"
        STATE.update(service="pgbouncer", instance="pgbouncer", logged=False)
        STATE["pgbouncer"] = [
            {**row, "_time": "2026-12-11T11:31:00Z", "error_severity": "LOG", "_msg": shutdown},
            {**row, "_time": "2026-12-11T11:20:00Z", "error_severity": "WARNING", "_msg": "DNS lookup failed: x"},
        ]
        logs = self.event(instance="pgbouncer")["logs"]
        self.assertEqual(
            [(x["severity"], x["message"]) for x in logs["lines"]],
            [("LOG", shutdown), ("WARNING", "DNS lookup failed: x")],
        )
        self.assertIn('service.instance.id:="pgbouncer"', logs["query"])
        self.assertIn('service.name:="pgbouncer"', logs["query"])
        self.assertEqual(logs["counts"]["error_severity"], {"LOG": 1, "WARNING": 1})
        self.assertTrue(logs["reports"])
        self.assertIn("PgBouncer's own log", logs["statement"])

        STATE["pgbouncer"] = []
        logs = self.event(instance="pgbouncer")["logs"]
        self.assertEqual((logs["lines"], logs["reports"]), ([], False))
        self.assertIn("it is not known whether it is collected", logs["statement"])
        self.assertIn("SIGKILL", logs["statement"])

    def test_pgbouncer_start_and_stop_lines_keep_their_places_among_later_lines(self):
        row = {"service.name": "pgbouncer", "service.instance.id": "pgbouncer", "obenhub.cluster.name": "slice1"}
        shutdown = "got SIGTERM, shutting down, waiting for all clients disconnect"
        started = "process up: PgBouncer 1.26.2"
        newest = "got SIGINT, shutting down, waiting for all servers connections to be released"

        def line(time_, message, severity="LOG"):
            return {**row, "_time": f"2026-12-11T{time_}Z", "error_severity": severity, "_msg": message}

        STATE.update(service="pgbouncer", instance="pgbouncer")
        STATE["pgbouncer"] = [
            line("11:31:00", shutdown),
            line("11:31:30", started),
            *(line(f"11:31:{40 + i}", "got SIGHUP, re-reading config") for i in range(6)),
            *(line(f"11:31:{50 + i}", "RELOAD command issued") for i in range(6)),
            *(line(f"11:32:{i:02d}", f"later {i}", "WARNING") for i in range(60)),
            line("11:33:00", newest),
        ]
        logs = self.event(instance="pgbouncer")["logs"]
        messages = [x["message"] for x in logs["lines"]]
        self.assertEqual(len(messages), build.MAX_LINES)
        self.assertEqual((messages[:2], messages[-2:]), ([newest, "later 59"], [started, shutdown]))
        self.assertEqual(messages.count(newest), 1)  # in both reads, listed once
        self.assertTrue(logs["truncated"])

    def test_cluster_only_alert_lists_no_pgbouncer_line_as_postgresql(self):
        STATE["instance"] = ""
        self.event(instance="")
        searched = [f["query"] for _, f in QUERIES if "(error_severity:in(WARNING" in f.get("query", "")]
        self.assertTrue(searched)
        for query in searched:
            self.assertNotIn("service.instance.id:=", query)
            self.assertIn('-service.name:="pgbouncer"', query)

    def test_rule_group_of_the_pgbouncer_pack_names_the_service(self):
        target = {"service.name": "", "service.instance.id": "elsewhere", "obenhub.cluster.name": "c"}
        service, how = build.target_service("slice1", target, {"file": "/x/rules.yml", "group": "pgbouncer"})
        self.assertEqual((service, how), ("pgbouncer", "the rule group pgbouncer"))

    def test_pgbouncer_records_are_no_postgresql_log(self):
        self.event()
        searched = [f["query"] for _, f in QUERIES if "error_severity:* " in f.get("query", "")]
        self.assertTrue(searched)
        for query in searched:
            self.assertIn('-service.name:="pgbouncer"', query)

    def backrest_logs(self, *rows):
        STATE.update(service="pgbackrest", instance="pgbackrest", pgbackrest=list(rows))
        return self.event(instance="pgbackrest")["logs"]

    def test_pgbackrest_alert_searches_its_log_records_and_archive_command(self):
        logs = self.backrest_logs(
            backrest_row("2026-12-11T11:00:00Z", "ERROR", "[056]: unable to find primary cluster"),
            archive_row("2026-12-11T11:30:00Z"),
        )
        self.assertEqual(
            [(x["instance"], x.get("host"), x["severity"]) for x in logs["lines"]],
            [("pg-primary", None, "ERROR"), ("pgbackrest", "db-1", "ERROR")],
        )
        self.assertEqual(logs["counts"]["error_severity"], {"ERROR": 2})
        self.assertTrue(logs["reports"])
        self.assertFalse(logs["truncated"])
        self.assertIn('service.name:="pgbackrest" service.instance.id:="pgbackrest"', logs["query"])
        self.assertIn('obenhub.cluster.name:="slice1" backend_type:=archive_command', logs["query"])

    def test_pgbackrest_alert_finds_a_backup_that_failed_hours_before_it(self):
        # the pack's own limit, not the labs': a daily backup whose age passes 26 h failed hours before the alert
        rules = (build.ROOT / "packs" / "pgbackrest" / "rules.yml").read_text(encoding="utf-8")
        limit = int(re.search(r"vector\((\d+)\)", rules).group(1))
        self.assertEqual(limit, 26 * 3600)
        self.assertGreater(build.PGBACKREST_LOOKBACK, limit + 24 * 3600)
        logs = self.backrest_logs(
            backrest_row("2026-12-10T10:31:00Z", "ERROR", "[056]: the backup of 25 hours before the alert"),
            backrest_row("2026-12-11T09:31:00Z", "ERROR", "[041]: the backup of 2 hours before the alert"),
            backrest_row("2026-12-07T09:31:00Z", "ERROR", "[041]: four days before"),
        )
        self.assertEqual(
            [x["message"].split(": ")[1] for x in logs["lines"]],
            ["the backup of 2 hours before the alert", "the backup of 25 hours before the alert"],
        )
        since = "2026-12-08T11:31:15Z"  # 3 days before the first firing
        self.assertIn(f"pgBackRest's own log files: searched from {since} to ", logs["statement"])
        self.assertIn(f"Entries before {since} are not listed.", logs["statement"])
        self.assertNotIn("nothing failed", logs["statement"])
        self.assertIn(f"_time:[{since}, ", logs["query"])

    def test_pgbackrest_errors_are_not_pushed_out_by_archive_command(self):
        failed = backrest_row("2026-12-11T09:00:00Z", "ERROR", "[041]: the failed backup")
        flood = [archive_row(f"2026-12-11T11:{m:02d}:{sec:02d}Z") for m in range(10, 30) for sec in range(10)]
        warnings = [backrest_row(f"2026-12-11T11:25:{sec:02d}Z", "WARNING", f"page {sec}") for sec in range(60)]
        logs = self.backrest_logs(failed, *flood, *warnings)
        self.assertEqual(len(logs["lines"]), build.MAX_LINES)
        self.assertTrue(logs["truncated"])
        by_source = [x["instance"] for x in logs["lines"]]
        self.assertEqual((by_source.count("pgbackrest"), by_source.count("pg-primary")), (25, 25))
        self.assertIn("[041]: the failed backup", [x["message"] for x in logs["lines"]])

    def test_pgbackrest_newest_backup_error_is_always_listed(self):
        failed = backrest_row("2026-12-11T09:00:00Z", "ERROR", "[041]: the failed backup")
        older = backrest_row("2026-12-11T08:00:00Z", "ERROR", "[041]: an older failed backup")
        others = [
            backrest_row(f"2026-12-11T11:{m:02d}:00Z", "ERROR", f"restore {m}", file="slice1-restore.log")
            for m in range(31)
        ] + [backrest_row(f"2026-12-11T11:{m:02d}:30Z", "ERROR", f"expire {m}", file="x-expire.log") for m in range(31)]
        messages = [x["message"] for x in self.backrest_logs(failed, older, *others)["lines"]]
        self.assertIn("[041]: the failed backup", messages)
        self.assertNotIn("[041]: an older failed backup", messages)

    def test_pgbackrest_a_warning_a_minute_before_firing_is_not_pushed_out_by_old_errors(self):
        old = [backrest_row(f"2026-12-09T11:{m:02d}:00Z", "ERROR", f"old {m}") for m in range(60)]
        warning = backrest_row("2026-12-11T11:30:00Z", "WARNING", "invalid page checksum found")
        second = backrest_row("2026-12-11T11:29:00Z", "WARNING", "and on the page before")
        messages = [x["message"] for x in self.backrest_logs(warning, second, *old)["lines"]]
        self.assertEqual(messages, [warning["_msg"], second["_msg"], *[f"old {m}" for m in range(59, 11, -1)]])

    def test_pgbackrest_newest_warning_has_a_place_among_newer_errors(self):
        errors = [
            backrest_row(f"2026-12-11T11:{m:02d}:00Z", "ERROR", f"newer {m}", file="x-check.log") for m in range(30)
        ]
        errors += [
            backrest_row(f"2026-12-11T11:{m:02d}:30Z", "ERROR", f"newest {m}", file="x-info.log") for m in range(30)
        ]
        warnings = [backrest_row(f"2026-12-10T11:0{m}:00Z", "WARNING", f"warning {m}") for m in range(3)]
        messages = [x["message"] for x in self.backrest_logs(*errors, *warnings)["lines"]]
        self.assertEqual(len(messages), build.MAX_LINES)
        self.assertEqual([m for m in messages if m.startswith("warning")], ["warning 2"])
        self.assertEqual(messages[-1], "warning 2")  # by time, not by rank

    def stanza_logs(self, *stanzas):
        rows = [
            backrest_row("2026-12-11T09:00:00Z", "ERROR", "main failed", file="main-backup.log"),
            backrest_row("2026-12-11T09:01:00Z", "ERROR", "dr failed", file="main-dr-backup.log"),
            backrest_row("2026-12-11T09:02:00Z", "WARNING", "main remote", file="main-backup-async-remote-001.log"),
            backrest_row("2026-12-11T09:03:00Z", "WARNING", "dr check", file="main-dr-stanza-create.log"),
            backrest_row("2026-12-11T09:04:00Z", "ERROR", "no stanza", file="all-server.log"),
            backrest_row("2026-12-11T09:05:00Z", "ERROR", "other name", file="pgbackrest.log"),
        ]
        STATE.update(service="pgbackrest", instance="pgbackrest", pgbackrest=rows)
        target = {"service.name": "pgbackrest", "service.instance.id": "pgbackrest", "obenhub.cluster.name": "slice1"}
        lo, hi = build.parse_time("2026-12-11T11:00:00Z"), build.parse_time("2026-12-11T11:40:00Z")
        return build.build_pgbackrest_logs(build.Endpoints(self.env), target, list(stanzas), [], AT, lo, hi, [])

    def test_pgbackrest_alert_of_a_stanza_lists_no_other_stanza(self):
        for stanza, expected in (
            ("main", ["other name", "no stanza", "main remote", "main failed"]),
            ("main-dr", ["other name", "no stanza", "dr check", "dr failed"]),
        ):
            with self.subTest(stanza=stanza):
                logs = self.stanza_logs(stanza)
                self.assertEqual([x["message"] for x in logs["lines"]], expected)
                self.assertEqual([x.get("stanza_unmatched", False) for x in logs["lines"]], [True, True, False, False])
                self.assertEqual(logs["counts"]["error_severity"], {"ERROR": 3, "WARNING": 1})
                self.assertIn(f"log files of stanza {stanza} (and those whose name gives no stanza)", logs["statement"])
        both = self.stanza_logs("main", "main-dr")
        self.assertEqual(len(both["lines"]), 6)
        self.assertEqual(both["lines"][-1]["file"], "main-backup.log")
        unnamed = self.stanza_logs()
        self.assertEqual(len(unnamed["lines"]), 6)
        self.assertFalse(any("stanza_unmatched" in x for x in unnamed["lines"]))

    def test_pgbackrest_event_takes_the_stanza_from_the_alert(self):
        STATE.update(stanza="main-dr")
        logs = self.backrest_logs(
            backrest_row("2026-12-11T09:00:00Z", "ERROR", "main failed", file="main-backup.log"),
            backrest_row("2026-12-11T09:01:00Z", "ERROR", "dr failed", file="main-dr-backup.log"),
        )
        self.assertEqual([(x["message"], x["file"]) for x in logs["lines"]], [("dr failed", "main-dr-backup.log")])

    def test_pgbackrest_statement_says_that_success_leaves_no_entry_and_when_it_last_was(self):
        age = {"__name__": build.BACKUP_AGE, "stanza": "main"}
        at = int(build.parse_time("2026-12-11T11:00:00Z").timestamp())
        series = [
            {"labels": age, "values": [[at - 600, "90000"], [at, "93600"]]},
            {"labels": {**age, "stanza": "main-dr"}, "values": [[at, "100"]]},
            {"labels": {"__name__": "pgbackrest_stanza_status", "stanza": "main"}, "values": [[at, "99"]]},
        ]
        said = build.last_completed(series, ["main"])
        self.assertEqual(said, " The last completed backup of stanza main was at about 2026-12-10T09:00:00Z.")
        self.assertEqual(build.last_completed(series[2:], ["main"]), "")
        self.assertEqual(build.last_completed(series, []).count("last completed backup"), 2)
        statement = self.backrest_logs()["statement"]
        self.assertIn("succeeds without a warning leaves no entry here, so an older ERROR may be resolved", statement)
        self.assertNotIn("last completed backup", statement)
        target = {"service.name": "pgbackrest", "service.instance.id": "pgbackrest", "obenhub.cluster.name": "slice1"}
        lo, hi = build.parse_time("2026-12-11T11:00:00Z"), build.parse_time("2026-12-11T11:40:00Z")
        logs = build.build_pgbackrest_logs(build.Endpoints(self.env), target, ["main"], series, AT, lo, hi, [])
        self.assertIn(said, logs["statement"])

    def test_pgbackrest_places_unused_by_one_source_go_to_the_other(self):
        flood = [archive_row(f"2026-12-11T11:{m:02d}:00Z") for m in range(30)]
        flood += [archive_row(f"2026-12-11T11:{m:02d}:30Z") for m in range(30)]
        logs = self.backrest_logs(backrest_row("2026-12-11T11:00:00Z", "ERROR", "one"), *flood)
        self.assertEqual(len(logs["lines"]), build.MAX_LINES)
        self.assertEqual([x["instance"] for x in logs["lines"]].count("pgbackrest"), 1)

    def test_pgbackrest_statement_says_each_source_by_its_evidence(self):
        own, archive = "pgBackRest's own log files: ", "archive_command in the PostgreSQL servers: "
        unknown = "no entry of it is stored in the 7 days before "
        # neither source has ever stored an entry: no search is claimed for either
        logs = self.backrest_logs()
        self.assertFalse(logs["reports"])
        for source in (own, archive):
            said = logs["statement"].split(source)[1]
            self.assertTrue(said.startswith(unknown), said)
            self.assertIn("it is not known whether it is collected", said)
        self.assertNotIn("searched from", logs["statement"])
        # one is collected and empty in its period, the other has an entry
        logs = self.backrest_logs(
            backrest_row("2026-12-06T11:00:00Z", "WARNING", "five days before"),
            archive_row("2026-12-11T11:30:00Z"),
        )
        self.assertTrue(logs["reports"])
        said = logs["statement"].split(own)[1].split(archive)[0]
        self.assertIn("no entry is stored in that time; one of 2026-12-06T11:00:00Z is stored", said)
        self.assertIn("the newest entry found is of 2026-12-11T11:30:00Z", logs["statement"].split(archive)[1])
        # archive_command alone is no evidence of pgBackRest's files
        logs = self.backrest_logs(archive_row("2026-12-11T11:30:00Z"))
        self.assertFalse(logs["reports"])
        self.assertIn("it is not known whether it is collected", logs["statement"].split(own)[1].split(archive)[0])

    def test_pgbackrest_alert_without_a_cluster_does_not_search_archive_command(self):
        STATE["pgbackrest"] = [archive_row("2026-12-11T11:30:00Z")]
        target = {"service.name": "pgbackrest", "service.instance.id": "pgbackrest", "obenhub.cluster.name": ""}
        lo, hi = build.parse_time("2026-12-11T11:00:00Z"), build.parse_time("2026-12-11T11:40:00Z")
        logs = build.build_pgbackrest_logs(build.Endpoints(self.env), target, [], [], AT, lo, hi, [])
        self.assertEqual(logs["lines"], [])
        self.assertNotIn("backend_type", logs["query"])
        self.assertIn("archive_command was not searched: the alert names no cluster.", logs["statement"])

    def test_patroni_alert_still_searches_the_postgresql_log_of_its_instance(self):
        STATE.update(service="patroni")
        logs = self.event()["logs"]
        self.assertIsNotNone(logs["query"])
        self.assertTrue(logs["reports"])

    def no_log_source(self, e, service):
        logs = e["logs"]
        self.assertEqual((logs["query"], logs["lines"], logs["reports"]), (None, [], False))
        self.assertIn(f"This builder searches no log for service {service}.", logs["statement"])
        self.assertFalse([f for _, f in QUERIES if "stats by (error_severity)" in f.get("query", "")])

    def test_stage3_alert_says_logs_searched_and_no_lock_records(self):
        STATE.update(cluster="stage3")
        e = self.event(lab="stage3")
        self.assertIsNotNone(e["logs"]["query"])
        self.assertTrue(e["logs"]["reports"])
        self.assertIn("PostgreSQL server log", e["logs"]["statement"])
        self.assertFalse(e["blocking_sessions"]["reports"])
        self.assertIn("Either nothing ships them here", e["blocking_sessions"]["statement"])
        STATE["logged"] = False
        e = self.event(lab="stage3")
        self.assertFalse(e["logs"]["reports"])
        self.assertIn("it is not known", e["logs"]["statement"])

    def test_postgresql_target_queries_are_unchanged(self):
        e = self.event()
        where = 'service.instance.id:="pg-primary" obenhub.cluster.name:="slice1"'
        waits = json.dumps(build.DIAGNOSTIC_LOG.pattern)
        self.assertEqual(
            e["logs"]["query"],
            f"_time:[{e['window']['start']}, {e['window']['end']}] {where} "
            f"(error_severity:in(WARNING, ERROR, FATAL, PANIC) or (error_severity:=LOG _msg:~{waits})) "
            "| sort by (_time desc)",
        )
        changes = next(f["query"] for _, f in QUERIES if "received SIGHUP" in f.get("query", ""))
        self.assertTrue(changes.startswith("_time:[2026-12-10T11:31:15Z, "), changes)
        self.assertIn(f"{where} _msg:~{json.dumps(build.CHANGE.pattern)} | sort by (_time desc)", changes)
        self.assertTrue(changes.endswith("| fields _time, _msg"), changes)
        self.assertNotIn("filelogreceiver", json.dumps(QUERIES))
        self.assertFalse(e["blocking_sessions"]["reports"])
        self.assertNotIn("instance", e["recent_changes"][0])

    def ddl(self, event):
        return [c for c in event["recent_changes"] if c["source"] == "postgresql_ddl_log"]

    def test_ddl_rename_after_failed_attempts_is_one_change(self):
        # database-renamed: the rename is refused while the client is connected, then succeeds (another session)
        STATE["ddl"] = [
            ddl_row(1, RENAME, session="a.1"),
            ddl_row(3, RENAME, session="a.2"),
            ddl_row(5, RENAME, session="a.3"),
        ]
        STATE["ddl_errors"] = [
            ddl_error(1, RENAME, 2, session="a.1"),
            ddl_error(3, RENAME, 2, session="a.2"),
            ddl_error(9, "DROP TABLE x", 9, session="a.3"),  # another statement of that session
            ddl_error(9, RENAME, 2, session="a.3", instance="pg-standby"),  # the same session id elsewhere
        ]
        e = self.event()
        self.assertEqual(
            self.ddl(e),
            [
                {
                    "time": "2026-12-11T11:30:05.000Z",
                    "source": "postgresql_ddl_log",
                    "message": f"on pg-primary, database postgres, user postgres, statement: {RENAME}",
                    "component": None,
                    "version": None,
                    "previous_version": None,
                    "author": "postgres",
                    "link": None,
                }
            ],
        )
        self.assertFalse(e["recent_changes_truncated"])
        errors = next(f["query"] for _, f in QUERIES if "session_id:in(" in f.get("query", ""))
        self.assertIn("error_severity:in(ERROR, FATAL, PANIC)", errors)

    def test_ddl_failure_marks_the_latest_attempt_of_one_session(self):
        STATE["ddl"] = [ddl_row(1, "DROP TABLE a", line=1), ddl_row(2, "DROP TABLE a", line=3)]
        STATE["ddl_errors"] = [ddl_error(2, "DROP TABLE a", 4)]
        self.assertEqual([c["time"] for c in self.ddl(self.event())], ["2026-12-11T11:30:01.000Z"])

    def test_ddl_failure_that_leaves_a_part_is_kept_and_says_so(self):
        cic = "CREATE UNIQUE INDEX CONCURRENTLY uix ON u(a);"
        commit = "CREATE TABLE w(a int) ; COMMIT ; SELECT 1/0;"
        STATE["ddl"] = [ddl_row(1, cic, line=1), ddl_row(2, commit, line=3)]
        STATE["ddl_errors"] = [ddl_error(1, cic, 2, code="23505"), ddl_error(2, commit, 4, code="22012")]
        got = [c["message"] for c in self.ddl(self.event())]
        self.assertEqual(len(got), 2)
        self.assertIn("[ended in ERROR 22012: what it had committed before may remain], statement: CREATE", got[0])
        self.assertIn("[ended in ERROR 23505:", got[1])

    def test_ddl_of_the_extended_protocol_and_not_of_duration_lines(self):
        STATE["ddl"] = [
            ddl_row(1, "CREATE TABLE ext1(a int) ", prefix="execute <unnamed>"),
            ddl_row(2, "ALTER TABLE t DROP COLUMN d ", prefix="execute s2/c1", line=2),
            ddl_row(3, "CREATE TABLE slow(a int)", prefix="duration: 1113.187 ms  statement", line=3),
        ]
        STATE["ddl_errors"] = [ddl_error(2, "ALTER TABLE t DROP COLUMN d ", 3, code="42703")]
        got = [c["message"].split(", statement: ")[1] for c in self.ddl(self.event())]
        self.assertEqual(got, ["CREATE TABLE ext1(a int) "])

    def test_ddl_of_a_cloudnativepg_record_after_the_rename(self):
        # a record of CloudNativePG's csvlog reader (LoggingRecord field names), renamed as the cnpg pack does it
        pack = (build.ROOT / "packs" / "cnpg" / "otelcol.yaml").read_text(encoding="utf-8")
        renames = dict(
            (old, new)
            for new, old in re.findall(
                r'- set\(attributes\["record"\]\["(\w+)"\], attributes\["record"\]\["(\w+)"\]\)', pack
            )
        )
        record = {
            "user_name": "app",
            "database_name": "app",
            "session_id": "6a1.2",
            "session_line_num": "3",
            "query": "ALTER ROLE r PASSWORD***[cut]",
            "error_severity": "LOG",
        }
        row = {
            "_time": "2026-12-11T11:30:01.000Z",
            "_msg": "statement: ALTER ROLE r PASSWORD***[cut]",
            "obenhub.cluster.name": "slice1",
            "service.instance.id": "pg-primary",
            **{renames.get(k, k): v for k, v in record.items()},
        }
        STATE["ddl"] = [row]
        e = self.event()
        [entry] = self.ddl(e)
        self.assertEqual(entry["author"], "app")
        self.assertTrue(entry["message"].startswith("on pg-primary, database app, user app [cut by the Collector"))
        query = next(f["query"] for _, f in QUERIES if "line_num" in f.get("query", ""))
        for name in ("user", "dbname", "session_id", "line_num"):
            self.assertIn(name, row)
            self.assertIn(name, query)

    def test_ddl_commands_are_those_log_statement_ddl_logs(self):
        ddl = [
            RENAME,
            "SELECT 1 ; DROP TABLE nosuch;",  # the whole query string is logged
            "SELECT pg_sleep(1.1) ; CREATE TABLE slow1(a int);",
            "/* lead */ -- another\nALTER TABLE t ADD b text DEFAULT 'x';",
            "alter table t add c int ; select 1;",
            "SELECT * INTO newt FROM pg_class LIMIT 1;",
            "WITH x AS (SELECT 1) SELECT * INTO newt FROM x",
            "EXPLAIN ANALYZE CREATE TABLE ctas2 AS SELECT 1;",
            "EXPLAIN (ANALYZE, BUFFERS) CREATE TABLE ctas2 AS SELECT 1;",
            "GRANT SELECT ON t TO r1;",
            "REVOKE r1 FROM r2",
            "COMMENT ON TABLE t IS 'x'",
            "CLUSTER t USING ix;",
            "REPACK t;",
            "REFRESH MATERIALIZED VIEW m",
            "IMPORT FOREIGN SCHEMA s FROM SERVER x INTO y",
            "REASSIGN OWNED BY a TO b",
            "SECURITY LABEL ON TABLE t IS 'x'",
            "ALTER SYSTEM SET work_mem = '8MB'",
            "CREATE VIEW temp AS SELECT 1",
        ]
        for query in ddl:
            self.assertIn("ddl", build.ddl_statements(query)[0], query)
        other = [
            "SELECT 'DROP TABLE t'",
            "SELECT 1 -- ; DROP TABLE t",
            "INSERT INTO t VALUES (1)",
            "WITH x AS (SELECT 1) INSERT INTO t SELECT * FROM x",
            "TRUNCATE t;",
            "VACUUM t; ANALYZE t; REINDEX TABLE t",
            "DO $$ BEGIN EXECUTE 'CREATE TABLE in_do(a int)'; END $$;",
            "EXPLAIN CREATE TABLE c AS SELECT 1",
            "SET ROLE r; LOCK TABLE t",
            "CREATE TEMP TABLE tmp1(a int);",
            "create or replace temporary view v as select 1",
            "CREATE GLOBAL TEMPORARY TABLE g(a int)",
            "CREATE TABLE pg_temp.x(a int)",
            "DROP TABLE pg_temp.x",
            "SELECT 1 INTO TEMP x",
        ]
        for query in other:
            self.assertNotIn("ddl", build.ddl_statements(query)[0], query)

    def test_ddl_is_searched_in_the_whole_cluster_and_temporary_tables_are_left_out(self):
        STATE["ddl"] = [ddl_row(1, RENAME), ddl_row(2, "CREATE TEMP TABLE t(a int)", line=2)]
        STATE["instance"] = "pg-standby"
        e = self.event(instance="pg-standby")
        self.assertEqual(len(self.ddl(e)), 1)
        query = next(f["query"] for _, f in QUERIES if "^(statement: |execute )" in f.get("query", ""))
        self.assertTrue(query.startswith("_time:[2026-12-10T11:31:15.000Z, "), query)
        self.assertIn('obenhub.cluster.name:="slice1" error_severity:=LOG', query)
        self.assertNotIn("service.instance.id:=", query)

    def test_ddl_coverage_reports_only_after_a_ddl_line(self):
        cover = self.coverage(self.event(), "postgresql_ddl_log")
        self.assertFalse(cover["reports"])
        self.assertIn("it is not known whether log_statement is on", cover["statement"])
        for text in ("functions and DO blocks", "rolled back", "temporary tables", "without the setting"):
            self.assertIn(text, cover["statement"])
        STATE["ddl"] = [ddl_row(2, "DROP TABLE pg_temp.t")]  # not a change, but the setting is on
        e = self.event()
        self.assertEqual(self.ddl(e), [])
        cover = self.coverage(e, "postgresql_ddl_log")
        self.assertTrue(cover["reports"])
        self.assertIn("pg-primary at 2026-12-11T11:30:02Z", cover["statement"])
        self.assertIn("rolled back", cover["statement"])
        self.assertIn("schema changes (DDL) that the DDL log does not show", e["recent_changes_coverage"]["statement"])
        self.assertNotIn("not schema changes (DDL),", e["recent_changes_coverage"]["statement"])
        self.assertIn("changes of tables, indexes and other objects (DDL),", build.ORACLE_COVERAGE)

    def test_ddl_repeated_statements_are_one_entry_and_push_nothing_out(self):
        job = "ALTER ROLE r SET log_statement = 'none'"
        repeats = [ddl_row(i % 60, job, session=f"j.{i}", minute=10 + i // 60) for i in range(80)]
        STATE["ddl"] = [
            ddl_row(0, "DROP INDEX i", session="d.1", minute=9),
            *repeats,
            # the same beginning, longer than a message is: two entries
            ddl_row(1, f"CREATE VIEW v AS SELECT {'c, ' * 2000} 1", session="v.1", minute=8),
            ddl_row(2, f"CREATE VIEW v AS SELECT {'c, ' * 2000} 2", session="v.1", line=2, minute=8),
            ddl_row(7, job, session="j.80", instance="pg-standby", minute=12),
            ddl_row(5, job, session="j.81", minute=40),  # after the first firing
        ]
        e = self.event()
        got = [
            (c["time"][11:19], c.get("first_time", "")[11:19], c.get("occurrences"), c["message"].split(",")[0])
            for c in self.ddl(e)
        ]
        self.assertEqual(
            got,
            [
                ("11:40:05", "", None, "on pg-primary"),
                ("11:12:07", "", None, "on pg-standby"),
                ("11:11:19", "11:10:00", 80, "on pg-primary"),
                ("11:09:00", "", None, "on pg-primary"),
                ("11:08:02", "", None, "on pg-primary"),
                ("11:08:01", "", None, "on pg-primary"),
            ],
        )
        self.assertFalse(e["recent_changes_truncated"])

    def test_ddl_that_may_differ_is_never_one_entry(self):
        cut = "GRANT SELECT ON secret_notes***[cut]"  # TO alice, TO PUBLIC
        same = "GRANT SELECT ON t TO a"
        STATE["ddl"] = [
            ddl_row(1, cut, line=1),
            ddl_row(2, cut, line=2),
            ddl_row(3, same, line=3) | {"dbname": "a b"},  # both names read (name withheld)
            ddl_row(4, same, line=4) | {"dbname": "a c"},
            ddl_row(5, same, line=5) | {"user": "a b"},
            ddl_row(6, same, line=6) | {"user": "a c"},
        ]
        got = self.ddl(self.event())
        self.assertEqual(len(got), 6)
        self.assertFalse([c for c in got if "occurrences" in c])

    def test_ddl_one_long_repeated_statement_is_one_cut_message(self):
        STATE["ddl"] = [ddl_row(i, f"CREATE VIEW v AS SELECT {'c, ' * 2000} 1", line=i) for i in range(5)]
        e = self.event()
        self.assertEqual(self.ddl(e)[0]["occurrences"], 5)
        self.assertTrue(any(n.startswith("1 log message(s)") for n in e["notes"]), e["notes"])

    def test_a_repeated_change_is_judged_by_its_first_time(self):
        symptom = dt.datetime(2026, 12, 11, 11, 30, tzinfo=dt.UTC)
        changes = [
            {"time": "2026-12-11T11:31:00.000Z", "first_time": "2026-12-11T11:20:00.000Z", "occurrences": 2},
            {"time": "2026-12-11T11:31:00.000Z"},
        ]
        got = [c["recorded_after_first_symptom"] for c in build.mark_changes(changes, symptom)]
        self.assertEqual(got, [False, True])

    def test_ddl_up_to_the_first_firing_comes_first_over_the_cap(self):
        before = [ddl_row(i % 60, f"CREATE TABLE a{i}(a int)", line=i, minute=20) for i in range(3)]
        after = [ddl_row(i % 60, f"CREATE TABLE b{i}(a int)", line=i + 10, minute=40) for i in range(60)]
        STATE["ddl"] = before + after
        STATE["deployments"] = [change_row(f"2026-12-11T10:{i:02d}:00Z", f"1.{i}") for i in range(30)]
        e = self.event()
        messages = " ".join(c["message"] for c in self.ddl(e))
        for name in ("a0", "a1", "a2"):
            self.assertIn(f"CREATE TABLE {name}(", messages)
        self.assertEqual(len(e["recent_changes"]), 50)
        self.assertGreaterEqual(len(self.deployments(e)), 16)
        self.assertTrue(e["recent_changes_truncated"])

    def test_ddl_error_before_the_line_marks_nothing(self):
        STATE["ddl"] = [ddl_row(1, "DROP TABLE a", line=5)]
        STATE["ddl_errors"] = [ddl_error(1, "DROP TABLE a", 4)]
        self.assertEqual(len(self.ddl(self.event())), 1)

    def test_ddl_aborted_transaction_of_the_simple_protocol_never_ran(self):
        # jsonlog lines 19 and 20 of one session, PostgreSQL 19.0, 2026-12-27
        STATE["ddl"] = [ddl_row(1, "DROP TABLE c0;", line=19)]
        STATE["ddl_errors"] = [ddl_error(1, "DROP TABLE c0;", 20, code="25P02")]
        self.assertEqual(self.ddl(self.event()), [])
        # a COMMIT in the refused string changes nothing: none of it ran
        STATE["ddl"] = [ddl_row(1, "DROP TABLE c0; COMMIT;", line=19)]
        STATE["ddl_errors"] = [ddl_error(1, "DROP TABLE c0; COMMIT;", 20, code="25P02")]
        self.assertEqual(self.ddl(self.event()), [])

    def test_ddl_aborted_transaction_of_the_extended_protocol_leaves_the_earlier_success(self):
        # jsonlog lines 45 to 47 of one session, PostgreSQL 19.0: line 46 is the failed SELECT that aborted the
        # transaction, line 47 refuses the same text at parse, with no statement line of its own
        query = "ALTER TABLE c0 ADD COLUMN IF NOT EXISTS ok1 int "
        STATE["ddl"] = [ddl_row(1, query, line=45, prefix="execute <unnamed>")]
        STATE["ddl_errors"] = [
            ddl_error(2, "SELECT nosuch;", 46, code="42703"),
            ddl_error(3, query, 47, code="25P02"),
        ]
        self.assertEqual(len(self.ddl(self.event())), 1)

    def test_ddl_failure_after_the_window_still_counts(self):
        STATE["ddl"] = [ddl_row(1, "DROP TABLE a")]
        STATE["ddl_errors"] = [ddl_error(1, "DROP TABLE a", 2, minute=59)]
        e = self.event()
        self.assertLess(e["window"]["end"], "2026-12-11T11:59:00Z")
        self.assertEqual(self.ddl(e), [])

    def test_ddl_read_limit_keeps_the_cause_and_says_so(self):
        cause = ddl_row(1, "DROP INDEX i", minute=20)
        later = [ddl_row(i, f"CREATE TABLE r{i}(a int)", line=i + 2, minute=40) for i in range(10)]
        noise = [ddl_row(i, "CREATE TEMP TABLE t(a int)", line=i + 20, minute=25) for i in range(10)]
        noise += [ddl_row(i, "insert into t values (1);", line=i + 40, minute=26) for i in range(10)]
        STATE["ddl"] = [cause, *later, *noise]
        with mock.patch.object(build, "MAX_CHANGE_ROWS", 3):
            e = self.event()
            self.assertIn("DROP INDEX i", " ".join(c["message"] for c in self.ddl(e)))
            self.assertTrue(e["recent_changes_truncated"])
            self.assertIn("hit its limit of 3 lines", self.coverage(e, "postgresql_ddl_log")["statement"])
            # nothing but lines that are no DDL: the limit, not the absence, is what is said
            STATE["ddl"] = [ddl_row(i, "SELECT 'drop'", line=i) for i in range(10)]
            e = self.event()
            cover = self.coverage(e, "postgresql_ddl_log")
            self.assertFalse(cover["reports"])
            self.assertNotIn("No DDL line", cover["statement"])
            self.assertIn("hit its limit", cover["statement"])
            self.assertTrue(e["recent_changes_truncated"])

    def test_ddl_behind_a_temporary_table_or_insert_is_read(self):
        STATE["ddl"] = [ddl_row(1, "CREATE TEMP TABLE t(a int); DROP TABLE x;")]
        STATE["ddl"] += [ddl_row(2, "INSERT INTO t VALUES (1); DROP TABLE y", line=2)]
        self.assertEqual(len(self.ddl(self.event())), 2)

    def test_ddl_cut_before_a_secret_is_kept_and_never_judged(self):
        cut = "CREATE ROLE r PASSWORD ***[cut]"
        lost = "SELECT set_config('x.password', ***[cut]"  # the DDL was in the part that is gone
        STATE["ddl"] = [ddl_row(1, cut), ddl_row(2, lost, line=3)]
        STATE["ddl_errors"] = [ddl_error(1, cut, 2), ddl_error(2, lost, 4)]
        e = self.event()
        got = [c["message"] for c in self.ddl(e)]
        self.assertEqual(len(got), 2)
        for message in got:  # the second line shows no DDL word: its note says why it is listed
            self.assertIn("[cut by the Collector: the part that is gone may hold DDL", message)
        self.assertTrue(e["recent_changes_truncated"])
        self.assertIn("The Collector cut a statement short", self.coverage(e, "postgresql_ddl_log")["statement"])

    def test_ddl_messages_hold_no_application_name_and_only_plain_names(self):
        row = ddl_row(1, "DROP TABLE a")
        row.update(application_name="statement: 'SEKRET", user="o'brien", dbname="a b")
        STATE["ddl"] = [row]
        got = self.ddl(self.event())[0]
        self.assertEqual(
            got["message"], "on pg-primary, database (name withheld), user (name withheld), statement: DROP TABLE a"
        )
        self.assertEqual(got["author"], "(name withheld)")
        query = next(f["query"] for _, f in QUERIES if "^(statement: |execute )" in f.get("query", ""))
        self.assertNotIn("application_name", query)

    def test_ddl_forms_the_first_version_missed(self):
        STATE["ddl"] = [ddl_row(1, "CREATE TABLE t(a int)", prefix='execute "ns:1"')]
        self.assertEqual(len(self.ddl(self.event())), 1)
        atomic = (
            "CREATE FUNCTION f(x int) RETURNS int LANGUAGE sql BEGIN ATOMIC SELECT CASE WHEN x > 0 THEN "
            "CASE x WHEN 1 THEN 2 END ELSE 0 END; SELECT 'begin atomic'; /* begin atomic */ END; COMMIT"
        )
        self.assertEqual([s[0] for s in build.sqlmask.words(atomic)], ["create", "commit"], build.sqlmask.words(atomic))
        self.assertEqual(len(build.sqlmask.words("SELECT 'BEGIN ATOMIC'; DROP TABLE a; -- begin atomic\n;")), 2)
        for query in (
            "(SELECT 1 AS a INTO p);",
            "((SELECT 1 AS a INTO p))  ;",
            "EXPLAIN (ANALYZE) CREATE TABLE c AS SELECT 1",
            "EXPLAIN (ANALYZE true, VERBOSE) CREATE TABLE c AS SELECT 1",
            "EXPLAIN (ANALYZE off, ANALYZE) CREATE TABLE c AS SELECT 1",
        ):
            self.assertIn("ddl", build.ddl_statements(query)[0], query)
        for query in (
            "EXPLAIN (VERBOSE) CREATE TABLE c AS SELECT 1",
            "EXPLAIN (ANALYZE false) CREATE TABLE c AS SELECT 1",
            "EXPLAIN (ANALYZE 'off', COSTS) CREATE TABLE c AS SELECT 1",
            "EXPLAIN (ANALYZE 0) CREATE TABLE c AS SELECT 1",
            "EXPLAIN VERBOSE CREATE TABLE c AS SELECT 1",
        ):
            self.assertNotIn("ddl", build.ddl_statements(query)[0], query)
        for query in ("CLUSTER", "CLUSTER VERBOSE", "CLUSTER (VERBOSE);", "REPACK (ANALYZE)", "REPACK USING INDEX"):
            self.assertTrue(build.ddl_statements(query)[1], query)
        for query in ("CLUSTER t USING i", "REPACK (VERBOSE) t"):
            self.assertFalse(build.ddl_statements(query)[1], query)

    def test_ddl_noise_filter_stops_at_the_first_colon(self):
        kept = [
            "execute <unnamed>: DROP TABLE orders /* cleanup: insert into x */",
            "statement: COMMENT ON TABLE t IS 'usage: insert into t values'",
            "execute a:b: insert into t values (1)",  # a name with a colon: the line stays in the reads
        ]
        noise = ["execute s1: insert into t values (1)", "statement: CREATE TEMP TABLE t(a int)"]
        for message in kept:
            self.assertIsNone(re.search(build.DDL_NOISE, message), message)
        for message in noise:
            self.assertIsNotNone(re.search(build.DDL_NOISE, message), message)

    def test_ddl_atomic_body_names_called_end_or_case(self):
        for column in ("SELECT t.end FROM t", "SELECT 1 AS end", "SELECT t.case FROM t", "SELECT 1 AS case"):
            sql = f"CREATE FUNCTION f() RETURNS int LANGUAGE sql BEGIN ATOMIC {column}; SELECT 2; END; DROP TABLE x"
            self.assertEqual([s[0] for s in build.sqlmask.words(sql)], ["create", "drop"], sql)

    def test_ddl_select_into_a_temporary_schema_far_in(self):
        for head in ("SELECT a, b, c, d", "WITH q AS (SELECT 1) SELECT a, b, c, d"):
            self.assertEqual(build.ddl_statements(f"{head} INTO pg_temp.tmp FROM q")[0], {"temp"}, head)
            self.assertEqual(build.ddl_statements(f"{head} INTO TABLE pg_temp.tmp FROM q")[0], {"temp"}, head)
            self.assertEqual(build.ddl_statements(f"{head} INTO public.tmp FROM pg_temp.q")[0], {"ddl"}, head)

    def test_ddl_noise_never_takes_a_cut_line(self):
        cut = [  # as the Collector leaves them
            "statement: INSERT INTO accounts(name, password***[cut]",
            "statement: INSERT INTO links(url) VALUES ('http://***[cut]",
            "statement: CREATE TEMP TABLE staging(secret***[cut]",
        ]
        STATE["ddl"] = [ddl_row(i + 1, q.removeprefix("statement: "), line=i + 1) for i, q in enumerate(cut)]
        got = [c["message"] for c in self.ddl(self.event())]
        self.assertEqual(len(got), 3, got)

    def test_ddl_backslash_in_a_plain_string_does_not_hide_ddl(self):
        for sql in (
            "UPDATE t SET sep = '\\' WHERE id = 1; ALTER TABLE t DROP COLUMN c;",
            "INSERT INTO paths VALUES ('C:\\'); DROP TABLE orders;",
        ):
            self.assertEqual(build.ddl_statements(sql)[0], {"ddl"}, sql)
        self.assertEqual(build.ddl_statements("SELECT E'a\\'; DROP TABLE x'")[0], set())
        # the masker still treats it as maybe an escape: nothing after it is shown
        self.assertEqual(build.sqlmask.mask("SELECT 'a\\' , 'PLANTED'")[0], "SELECT ?")

    def test_ddl_message_with_a_user_named_like_a_secret_keeps_the_statement(self):
        names = "app_password my_secret db_token app-password vault-token svc.secret db@token ci-pwd password".split()
        for name in names:
            row = ddl_row(1, "ALTER ROLE r SET work_mem = '1MB'; SELECT 'password=PLANTED'")
            cut = ddl_row(2, "ALTER ROLE r PASSWORD***[cut]", line=2)
            for r in (row, cut):
                r.update(user=name, dbname=name)
            STATE["ddl"] = [row, cut]
            got = sorted(c["message"] for c in self.ddl(self.event()))
            head = f"on pg-primary, database {name}, user {name}"
            self.assertEqual(len(got), 2, got)
            self.assertTrue(any(m.startswith(f"{head}, statement: ALTER ROLE r SET work_mem") for m in got), got)
            self.assertTrue(any(m.startswith(f"{head} [cut by the Collector: ") for m in got), got)
            self.assertTrue(any("statement: ALTER ROLE r PASSWORD" in m for m in got), got)
            self.assertNotIn("PLANTED", " ".join(got))

    def test_ddl_cut_line_without_a_statement_and_a_name_with_a_newline(self):
        lost = "execute a:reset_password***[cut]"
        named = ddl_row(2, "DROP TABLE t", line=2, prefix="execute a\nb")
        STATE["ddl"] = [ddl_row(1, "x", line=1), named]
        STATE["ddl"][0]["_msg"] = lost
        got = [c["message"] for c in self.ddl(self.event())]
        self.assertEqual(len(got), 2, got)
        self.assertTrue(any(m.endswith(", line: " + lost) for m in got), got)
        self.assertTrue(any(m.endswith(", statement: DROP TABLE t") for m in got), got)

    def test_ddl_temporary_only_when_the_object_itself_is(self):
        permanent = [
            "DROP TABLE public.orders, pg_temp.a",
            "DROP TABLE pg_temp.a, public.orders",
            "CREATE TABLE keep AS TABLE pg_temp.staging",
            "CREATE VIEW v AS SELECT a FROM pg_temp.s",
            "ALTER TABLE pg_temp.a SET SCHEMA public",
            "ALTER TABLE public.p ATTACH PARTITION pg_temp.a DEFAULT",
        ]
        temporary = [
            "CREATE TABLE pg_temp.x (a int)",
            "CREATE TABLE IF NOT EXISTS pg_temp.x AS SELECT 1",
            "CREATE UNIQUE INDEX i ON pg_temp.x (a)",
            "CREATE OR REPLACE FUNCTION pg_temp.f() RETURNS int LANGUAGE sql AS 'SELECT 1'",
            "ALTER TABLE pg_temp.x ADD COLUMN b int, DROP COLUMN a",
            "DROP TABLE IF EXISTS pg_temp.x CASCADE",
        ]
        for sql in permanent:
            self.assertEqual(build.ddl_statements(sql)[0], {"ddl"}, sql)
        for sql in temporary:
            self.assertEqual(build.ddl_statements(sql)[0], {"temp"}, sql)

    def test_three_sources_share_the_change_cap(self):
        def some(source, n):
            return [{"source": source, "time": f"{source}{1000 - i:04d}"} for i in range(n)]

        def shares(*counts):
            got, cut = build.merge_changes(*(some(name, n) for name, n in zip("abc", counts, strict=False)))
            return [sum(c["source"] == name for c in got) for name in "abc"], cut

        self.assertEqual(shares(10, 500, 10), ([10, 30, 10], True))
        self.assertEqual(shares(100, 100, 100), ([17, 17, 16], True))
        self.assertEqual(shares(5, 100, 100), ([5, 23, 22], True))
        self.assertEqual(shares(10, 60), ([10, 40, 0], True))
        self.assertEqual(shares(10, 20, 20), ([10, 20, 20], False))

    def test_ddl_secrets_and_literals_are_masked_identifiers_stay(self):
        cases = [
            ("CREATE ROLE app_rw LOGIN PASSWORD 'hunter2secret'", "CREATE ROLE app_rw LOGIN PASSWORD ***"),
            (
                "ALTER USER MAPPING FOR bob SERVER remote_db OPTIONS (SET user 'svc_bob', SET password 'hunter2secret')",
                "ALTER USER MAPPING FOR bob SERVER remote_db OPTIONS (SET user ?, SET password ***",
            ),
            (
                "CREATE USER MAPPING FOR bob SERVER s OPTIONS (user 'svc_bob')",
                "CREATE USER MAPPING FOR bob SERVER s OPTIONS (user ?)",
            ),
            ("COMMENT ON TABLE orders IS 'customer ssn 123'", "COMMENT ON TABLE orders IS ?"),
            ("ALTER TABLE orders ADD note_1 text DEFAULT 'x'", "ALTER TABLE orders ADD note_1 text DEFAULT ?"),
            (RENAME, RENAME),
        ]
        STATE["ddl"] = [ddl_row(i, query, line=i) for i, (query, _) in enumerate(cases)]
        got = [c["message"].split(", statement: ")[1] for c in reversed(self.ddl(self.event()))]
        self.assertEqual(got, [masked for _, masked in cases])

    def test_recent_changes_only_configuration_lines(self):
        e = self.event()
        self.assertEqual(
            [c["message"] for c in e["recent_changes"]],
            [
                'parameter "work_mem" changed to "8MB"',
                "received SIGHUP, reloading configuration files",
                'parameter "port" cannot be changed without restarting the server',
                'configuration file "/x/postgresql.conf" contains errors; no changes were applied',
            ],
        )

    def deployments(self, event):
        return [c for c in event["recent_changes"] if c["source"] == "deployment_records"]

    def coverage(self, event, source):
        return next(s for s in event["recent_changes_coverage"]["sources"] if s["source"] == source)

    def test_change_records_newest_first_structured_without_duplicates_or_old_ones(self):
        new = change_row("2026-12-11T11:20:00Z", previous="1.4")
        old = change_row("2026-12-10T12:00:00Z", "1.4")
        STATE["beats"] = [beat("2026-12-11T11:30:30Z")]
        STATE["deployments"] = [
            old,
            # sent with a wrong previous version before a late commit
            change_row("2026-12-11T11:20:00Z", collected="2026-12-11T11:30:30Z", previous="1.3"),
            new,
            dict(new),  # sent again by a restarted Collector
            # sent before the source knew the previous version
            change_row("2026-12-11T11:20:00Z", collected="2026-12-11T11:30:00Z"),
            change_row("2026-12-10T11:00:00Z", "1.3"),  # over 24 h before the first firing
            change_row("2026-12-11T11:55:00Z", "2.1"),  # after the window
            change_row("2026-12-11T11:25:00Z", "9.9", cluster="pgha"),  # another cluster
        ]
        e = self.event()
        got = self.deployments(e)
        self.assertEqual([c["version"] for c in got], ["2.0", "1.4"])
        self.assertEqual(
            got[0],
            {
                "time": "2026-12-11T11:20:00.000Z",
                "source": "deployment_records",
                "message": "inventory-sync changed to version 2.0 (mira.kaya): one transaction",
                "component": "inventory-sync",
                "version": "2.0",
                "previous_version": "1.4",
                "author": "mira.kaya",
                "link": "changes/inventory-sync-2.0.sql",
            },
        )
        self.assertIsNone(got[1]["previous_version"])
        times = [c["time"] for c in e["recent_changes"]]
        self.assertEqual(times, sorted(times, reverse=True))
        self.assertIn("postgresql_configuration", [c["source"] for c in e["recent_changes"]])
        cover = self.coverage(e, "deployment_records")
        self.assertTrue(cover["reports"])
        self.assertIn("last read at 2026-12-11T11:30:30Z", cover["statement"])
        self.assertEqual(cover["searched_from"], "2026-12-10T11:31:15Z")
        self.assertEqual(cover["searched_to"], e["window"]["end"])
        self.assertFalse(e["recent_changes_truncated"])

    def test_no_change_records_says_deployments_are_not_visible(self):
        e = self.event()
        self.assertEqual(self.deployments(e), [])
        cover = self.coverage(e, "deployment_records")
        self.assertFalse(cover["reports"])
        self.assertIn("NOT visible", cover["statement"])
        self.assertIn("does not mean nothing changed", cover["statement"])
        self.assertIn("does not mean that nothing changed", e["recent_changes_coverage"]["statement"])
        self.assertTrue(self.coverage(e, "postgresql_configuration")["reports"])
        STATE["logged"] = False
        self.assertFalse(self.coverage(self.event(), "postgresql_configuration")["reports"])

    def test_change_records_of_the_cluster_on_an_instance_scoped_alert(self):
        STATE["instance"] = "pgbouncer"
        STATE["deployments"] = [change_row("2026-12-11T11:20:00Z")]
        e = self.event(instance="pgbouncer")
        self.assertEqual([c["version"] for c in self.deployments(e)], ["2.0"])
        query = next(
            f["query"]
            for _, f in QUERIES
            if "obenhub.change.applied_at:*" in f.get("query", "") and "stats by" in f["query"]
        )
        self.assertNotIn("service.instance.id:=", query)

    def test_change_record_secret_cut_and_cap(self):
        STATE["deployments"] = [change_row("2026-12-11T11:20:00Z", summary="rotate password=hunter2 now")]
        e = self.event()
        self.assertNotIn("hunter2", json.dumps(e))
        got = self.deployments(e)[0]
        self.assertEqual((got["version"], got["author"]), ("2.0", "mira.kaya"))
        self.assertGreater(e["redactions"], 0)
        STATE["deployments"] = [change_row("2026-12-11T11:20:00Z", summary="x" * 5000)]
        e = self.event()
        self.assertTrue(self.deployments(e)[0]["message"].endswith("…[cut]"))
        STATE["deployments"] = [change_row(f"2026-12-11T10:{i:02d}:00Z", f"v{i}") for i in range(51)]
        e = self.event()
        self.assertEqual(len(e["recent_changes"]), 50)
        self.assertTrue(e["recent_changes_truncated"])
        self.assertIn("postgresql_configuration", [c["source"] for c in e["recent_changes"]])

    def test_applied_at_forms_resends_and_unreadable_ones(self):
        STATE["deployments"] = [
            change_row("2026-12-11 14:20:00+03", "a"),
            change_row("2026-12-11T06:10:00.25-05:00", "b"),
            change_row("2026-12-11T11:00:00+0000", "c", collected="2026-12-11T23:00:00Z"),  # sent again, late
            change_row("2026-12-11 11:00:00Z", "c"),
            change_row("2026-12-11T10:00:00", "no-offset"),
            change_row("yesterday", "no-time"),
        ]
        e = self.event()
        got = self.deployments(e)
        self.assertEqual([c["version"] for c in got], ["a", "b", "c"])
        self.assertEqual(got[0]["time"], "2026-12-11T11:20:00.000Z")
        self.assertIn("2 change record(s) without a readable obenhub.change.applied_at are left out", e["notes"])

    def test_fetch_limit_is_truncation(self):
        STATE["deployments"] = [change_row("2026-12-01T00:00:00Z", f"v{i}") for i in range(build.MAX_CHANGE_ROWS)]
        self.assertTrue(self.event()["recent_changes_truncated"])

    def test_configuration_changes_go_back_24_hours(self):
        e = self.event()
        query = next(f["query"] for _, f in QUERIES if "received SIGHUP" in f.get("query", ""))
        self.assertIn("_time:[2026-12-10T11:31:15Z,", query)
        self.assertEqual(self.coverage(e, "postgresql_configuration")["searched_from"], "2026-12-10T11:31:15Z")

    def test_heartbeat_decides_whether_deployments_were_visible(self):
        record = change_row("2026-12-11T11:20:00Z", collected="2026-12-11T11:20:05Z")

        def cover(beats, deployments):
            STATE.update(beats=beats, deployments=deployments)
            e = self.event()
            self.assertEqual(len(self.deployments(e)), len(deployments))  # a heartbeat is not a change
            return self.coverage(e, "deployment_records")

        # first firing 11:31:15, window end 11:50:00
        self.assertTrue(cover([beat("2026-12-11T11:29:15Z")], [record])["reports"])
        self.assertTrue(cover([beat("2026-12-11T11:49:00Z")], [])["reports"])
        gone = cover([beat("2026-12-11T11:29:14Z"), beat("2026-12-11T12:00:00Z")], [record])  # 12:00: after it
        self.assertFalse(gone["reports"])
        self.assertIn("last read at 2026-12-11T11:29:14Z", gone["statement"])
        self.assertIn("last change record at 2026-12-11T11:20:05Z", gone["statement"])
        self.assertIn("does not mean nothing changed", gone["statement"])
        silent = cover([], [record])
        self.assertFalse(silent["reports"])
        self.assertIn("last received at 2026-12-11T11:20:05Z, but no heartbeat", silent["statement"])
        self.assertIn("not known whether the source was working", silent["statement"])
        never = cover([beat("2026-12-11T11:30:00Z", cluster="pgha")], [])
        self.assertFalse(never["reports"])
        self.assertIn("ever received", never["statement"])

    def deployed(self, beats, deployments):
        STATE.update(beats=beats, deployments=deployments)
        return self.event()

    def test_completeness_is_not_claimed_when_the_heartbeat_says_otherwise(self):
        read = "2026-12-11T11:30:00.123456789Z"
        record = change_row("2026-12-11T11:20:00Z", collected=read)
        # in the period of the heartbeat, but of another read: it does not stand in for a lost record
        other = change_row("2026-12-11T11:21:00Z", "1.0", collected="2026-12-11T11:29:30Z")

        def statement(**kw):
            e = self.deployed([beat(read, **kw)], [record, other])
            # the flag says it too, for a reader of the flags alone
            self.assertEqual(e["recent_changes_truncated"], kw != {"count": 1})
            cover = self.coverage(e, "deployment_records")
            self.assertTrue(cover["reports"])
            return cover["statement"]

        self.assertNotIn("complete", statement(count=1))
        missing = statement(count=2)
        self.assertIn("saw 2 changes since 2026-12-09T11:31:00Z and only 1 of them were stored", missing)
        self.assertIn("NOT complete", missing)
        self.assertIn("row limit cut them", statement(count=1, truncated="true"))
        self.assertIn("may be incomplete", statement(count=""))
        # the searched period starts 2026-12-10T11:31:15Z
        late = statement(count=1, start="2026-12-10T11:31:16Z")
        self.assertIn("went back to 2026-12-10T11:31:16Z only", late)

    def test_the_newest_heartbeat_is_the_one_read(self):
        beats = [beat("2026-12-11T11:30:00Z", count=5), beat("2026-12-11T11:40:00Z", count=0)]
        got = self.coverage(self.deployed(beats, []), "deployment_records")["statement"]
        self.assertIn("last read at 2026-12-11T11:40:00Z", got)
        whole = beat("2026-12-11T11:30:00Z", start="2026-12-10T11:31:15Z")
        self.assertFalse(self.deployed([whole], [])["recent_changes_truncated"])
        self.assertNotIn("complete", got)

    def test_record_collected_after_the_window_is_found(self):
        e = self.deployed([], [change_row("2026-12-11T11:20:00Z", collected="2026-12-11T13:00:00Z")])
        self.assertEqual(len(self.deployments(e)), 1)

    def test_record_collected_before_its_applied_at_by_clock_difference(self):
        # the period starts 2026-12-10T11:31:15Z
        e = self.deployed([], [change_row("2026-12-10T11:31:16Z", collected="2026-12-10T11:28:00Z")])
        self.assertEqual(len(self.deployments(e)), 1)

    def test_newest_applied_changes_are_the_ones_read(self):
        old = [change_row("2026-12-01T00:00:00Z", f"v{i}") for i in range(build.MAX_CHANGE_ROWS)]
        e = self.deployed([], [*old, change_row("2026-12-11T11:20:00Z", "new")])
        self.assertEqual([c["version"] for c in self.deployments(e)], ["new"])
        self.assertTrue(e["recent_changes_truncated"])

    def test_configuration_is_visible_only_with_a_log_line_near_the_alert(self):
        def cover(logged, beats=()):
            STATE.update(logged=logged, beats=list(beats))
            return self.coverage(self.event(), "postgresql_configuration")

        near = cover("2026-12-11T10:31:15Z")  # first firing 11:31:15
        self.assertTrue(near["reports"])
        self.assertIn("last log line here was at 2026-12-11T10:31:15Z", near["statement"])
        for logged in ("2026-12-11T10:31:14Z", "2026-12-11T11:50:01Z", False):
            got = cover(logged, [beat("2026-12-11T11:30:00Z")])  # a record, but no PostgreSQL log line
            self.assertFalse(got["reports"], logged)
            self.assertIn("may NOT be visible", got["statement"])

    def test_alert_with_no_cluster_and_no_instance_searches_nothing(self):
        STATE["unlabelled"] = True
        e = self.event(instance="")
        self.assertEqual(e["recent_changes"], [])
        for source in ("postgresql_configuration", "deployment_records"):
            cover = self.coverage(e, source)
            self.assertFalse(cover["reports"])
            self.assertIn("nothing was searched", cover["statement"])

    def test_sequence_readings_up_to_a_minute_after_the_first_firing(self):
        STATE["sequences"] = [
            sequence_row("2026-12-11T11:32:15Z", "a_id_seq", 0.8),
            sequence_row("2026-12-11T11:32:16Z", "later_id_seq", 0.9),
        ]
        self.assertEqual([r["sequence"] for r in self.sequences()["readings"]], ["a_id_seq"])

    def test_sequence_readings_of_the_target_only(self):
        row = sequence_row("2026-12-11T11:30:00Z", "a_id_seq", 0.8)
        STATE["sequences"] = [
            row,
            {**row, "service.instance.id": "pg-standby", "postgresql.sequence.name": "other_instance"},
            {**row, "obenhub.cluster.name": "pgha", "postgresql.sequence.name": "other_cluster"},
        ]
        self.assertEqual([r["sequence"] for r in self.sequences()["readings"]], ["a_id_seq"])

    def test_event_without_the_new_parts_still_validates(self):
        e = self.event()
        del e["recent_changes_coverage"]
        e["recent_changes"] = [{"time": c["time"], "message": c["message"]} for c in e["recent_changes"]]
        path = Path(self.tmp.name) / "old.json"
        path.write_text(json.dumps(e))
        self.assertTrue(*validate(path))

    def sequences(self):
        STATE["alertname"] = "PostgresSequenceNearExhaustion"
        return self.event()["sequences"]

    def test_sequence_names_only_for_that_alert(self):
        STATE["sequences"] = [
            sequence_row("2026-12-11T11:30:00Z", "b_id_seq", 0.6),
            sequence_row("2026-12-11T11:30:00Z", "a_id_seq", 0.8),
            sequence_row("2026-12-11T11:25:00Z", "gone_id_seq", 0.99),
        ]
        self.assertNotIn("sequences", self.event())
        got = self.sequences()
        self.assertEqual([r["sequence"] for r in got["readings"]], ["a_id_seq", "b_id_seq"])
        self.assertEqual(got["time"], "2026-12-11T11:30:00.000Z")
        self.assertEqual(got["readings"][0]["utilization"], 0.8)
        self.assertFalse(got["truncated"])

    def test_sequence_readings_of_the_databases_of_every_alert(self):
        STATE["alerts_of_databases"] = ["app", "crm", "empty"]
        STATE["sequences"] = [
            sequence_row("2026-12-11T11:30:00Z", "a_id_seq", 0.8),
            sequence_row("2026-12-11T11:28:00Z", "c_id_seq", 0.9, "crm"),
            sequence_row("2026-12-11T11:30:00Z", "other_id_seq", 0.99, "not_in_an_alert"),
        ]
        got = self.sequences()
        self.assertEqual([r["sequence"] for r in got["readings"]], ["c_id_seq", "a_id_seq"])
        self.assertIn("No sequence record of database empty", got["statement"])

    def test_sequence_readings_up_to_15_minutes_before(self):
        STATE["sequences"] = [sequence_row("2026-12-11T11:16:14Z", "old_id_seq", 0.8)]  # first firing 11:31:15
        got = self.sequences()
        self.assertEqual((got["readings"], got["time"]), ([], None))
        self.assertIn("No sequence record", got["statement"])
        self.assertIn("does not mean that no sequence is above half", got["statement"])
        STATE["sequences"] = [sequence_row("2026-12-11T11:16:15Z", "old_id_seq", 0.8)]
        self.assertEqual(len(self.sequences()["readings"]), 1)

    def test_sequence_truncated_by_the_record_or_the_cap(self):
        row = sequence_row("2026-12-11T11:30:00Z", "a_id_seq", 0.8)
        STATE["sequences"] = [{**row, "postgresql.sequence.truncated": "true"}]
        self.assertTrue(self.sequences()["truncated"])
        STATE["sequences"] = [sequence_row("2026-12-11T11:30:00Z", f"s{i}", 0.8) for i in range(11)]
        got = self.sequences()
        self.assertEqual((len(got["readings"]), got["truncated"]), (10, True))

    def writers(self, *rows):
        STATE.update(alertname="PostgresWalSpike", wal=list(rows))
        return self.event()["wal_writers"]

    def both(self, earlier, later):
        """The entries of two readings, as {query id: (wal_bytes, at_least, calls)}."""
        rows = [wal_row(FROM_READING, *r[:2], **r[2]) for r in earlier]
        rows += [wal_row(UNTIL_READING, *r[:2], **r[2]) for r in later]
        return {e["query_id"]: (e["wal_bytes"], e["at_least"], e["calls"]) for e in self.writers(*rows)["entries"]}

    def test_wal_writers_only_for_that_alert(self):
        rows = [wal_row(FROM_READING, "1", 100), wal_row(UNTIL_READING, "1", 600)]
        STATE["wal"] = rows
        self.assertNotIn("wal_writers", self.event())
        self.assertEqual(self.writers(*rows)["entries"][0]["wal_bytes"], 500)

    def test_wal_difference_of_two_readings(self):
        got = self.writers(
            wal_row(FROM_READING, "1", 100_000, calls=10, images=2),
            wal_row(FROM_READING, "2", 5_000, "UPDATE t SET a = $1"),
            wal_row(UNTIL_READING, "2", 25_000, "UPDATE t SET a = $1", calls=3),
            wal_row(UNTIL_READING, "1", 700_000, calls=310, images=9),
            wal_row(UNTIL_READING, "3", 400, "VACUUM t"),  # older than the period, as much then as now
            wal_row(FROM_READING, "3", 400, "VACUUM t"),
            wal_row("2026-12-11T11:24:00Z", "1", 1),  # not the newest reading up to 11:25:15
        )
        self.assertEqual(
            got["entries"][0],
            {
                "query_id": "1",
                "database": "postgres",
                "statement": JOB,
                "wal_bytes": 600_000,
                "at_least": False,
                "at_most": None,
                "calls": 300,
                "full_page_images": 7,
                "share": 0.6,
            },
        )
        self.assertEqual(
            [(e["query_id"], e["wal_bytes"], e["share"]) for e in got["entries"][1:]], [("2", 20_000, 0.02)]
        )
        self.assertEqual((got["from"], got["until"]), ("2026-12-11T11:25:00.000Z", "2026-12-11T11:31:00.000Z"))
        self.assertEqual((got["server_wal_bytes"], got["truncated"]), (1_000_000, False))
        for part in ("The server wrote 1000000 bytes", "autovacuum", "had not ended", "outside both"):
            self.assertIn(part, got["statement"])
        increase = [f["query"] for p, f in QUERIES if p == "/api/v1/query_range" and "increase(" in f["query"]]
        self.assertEqual(
            increase,
            [
                'sum(increase({"postgresql.wal.written","service.instance.id"="pg-primary",'
                '"obenhub.cluster.name"="slice1"}[360s]))'
            ],
        )

    def test_wal_readings_are_taken_the_rules_for_before_the_first_firing(self):
        rule = {"name": "PostgresWalSpike", "query": "x > 0", "duration": 600, "labels": {"severity": "warning"}}
        STATE.update(alertname="PostgresWalSpike", wal=[wal_row("2026-12-11T11:21:00Z", "1", 100)])
        STATE["wal"] += [wal_row(FROM_READING, "1", 500), wal_row(UNTIL_READING, "1", 600)]
        with mock.patch.dict(GROUPS["/a"][0], rules=[rule]):
            got = self.event()["wal_writers"]
        self.assertEqual((got["from"], got["entries"][0]["wal_bytes"]), ("2026-12-11T11:21:00.000Z", 500))

    def test_wal_statement_that_began_after_the_earlier_reading(self):
        new = {"since": "2026-12-11T11:26:00.000001Z"}
        got = self.both([("1", 9_000, {})], [("2", 7_000, new), ("1", 9_000, {})])
        self.assertEqual(got, {"2": (7_000, False, 1)})

    def test_wal_statement_the_earlier_reading_does_not_have(self):
        earlier = [("1", 9_000, {}), ("2", 3_000, {})]
        later = [("3", 10_000, {"calls": 5})]
        self.assertEqual(self.both(earlier, later), {"3": (10_000, False, 5)})
        cut = {"postgresql.statement.wal.truncated": "true"}
        earlier = [("1", 9_000, cut), ("2", 3_000, cut)]
        self.assertEqual(self.both(earlier, later), {"3": (7_000, True, None)})
        self.assertEqual(self.both(earlier, [("3", 3_000, {})]), {"3": (0, True, None)})  # it may have written 3,000

    def union_reading(self, time_):
        """A truncated reading: 20 old statements of the most WAL (1,000,000 to 1,000,019 bytes) and one of the rate
        group, with less."""
        cut = {"postgresql.statement.wal.truncated": "true"}
        rows = [wal_row(time_, f"old{i:02}", 1_000_000 + i, "UPDATE t SET a = $1", **cut) for i in range(20)]
        return [*rows, wal_row(time_, "recent", 50, "DELETE FROM t", since="2026-12-11T11:00:00.000000Z", **cut)]

    def missing(self, **kw):
        """The entry of a later reading that the truncated earlier one does not have."""
        later = [wal_row(UNTIL_READING, "missing", 1_000_700, **kw)]
        got = self.writers(*self.union_reading(FROM_READING), *later)
        return [(e["query_id"], e["wal_bytes"], e["at_least"], e["at_most"], e["calls"]) for e in got["entries"]]

    def test_wal_bound_of_a_truncated_union_reading_is_its_20th_largest(self):
        """An entry without a start of its own (before pg_stat_statements 1.11): only the cumulative bound."""
        own = {"postgresql.statement.own_stats_since": "false"}
        self.assertEqual(self.missing(**own), [("missing", 700, True, 1_000_700, None)])

    def test_wal_bound_by_the_20th_rate_when_the_entry_has_its_own_start(self):
        # began 5 s before the earlier reading, which counts as 60 s; the 20th rate is 1,000,000 bytes in 5,100 s
        rate = 1_000_000 / 5_100
        got = self.missing(since="2026-12-11T11:24:55.000000Z")
        self.assertEqual(got, [("missing", int(1_000_700 - rate * 60), True, 1_000_700, None)])
        # an entry older than the old ones: the cumulative bound is the smaller one
        got = self.missing(since="2026-12-11T09:00:00.000000Z")
        self.assertEqual(got, [("missing", 700, True, 1_000_700, None)])

    def test_wal_statement_parsed_before_an_untruncated_earlier_reading_is_whole(self):
        later = {"since": "2026-12-11T11:24:55.000000Z"}
        self.assertEqual(self.both([("1", 9_000, {})], [("2", 1_500_000, later)]), {"2": (1_500_000, False, 1)})

    def big_job(self, others, **kw):
        """20 old statements of 5 GB, of which `others` wrote more since, and a job of 2 GB that the truncated earlier
        reading does not have."""
        old = {"since": "2026-12-04T00:00:00.000000Z", "postgresql.statement.wal.truncated": "true", **kw}
        rows = [wal_row(FROM_READING, f"old{i:02}", 5_000_000_000, "UPDATE t SET a = $1", **old) for i in range(20)]
        rows += [
            wal_row(UNTIL_READING, f"old{i:02}", 5_000_000_000 + (1000 + i if i < others else 0), "UPDATE t", **old)
            for i in range(20)
        ]
        job = {"since": "2026-12-11T11:24:00.000000Z", "postgresql.statement.wal.truncated": "true", **kw}
        return self.writers(*rows, wal_row(UNTIL_READING, "job", 2_000_000_000, **job))

    def test_wal_new_job_beside_old_statements_of_more_wal_is_first(self):
        got = self.big_job(1)
        first = got["entries"][0]
        self.assertEqual((first["query_id"], first["at_least"], first["at_most"]), ("job", True, 2_000_000_000))
        self.assertGreater(first["wal_bytes"], 1_999_000_000)
        self.assertNotIn("may have written more", got["statement"])

    def test_wal_job_of_unknown_size_is_listed_and_named(self):
        own = {"postgresql.statement.own_stats_since": "false"}
        got = self.big_job(11, **own)
        self.assertEqual((len(got["entries"]), got["truncated"]), (10, True))
        last = got["entries"][-1]
        self.assertEqual(
            (last["query_id"], last["wal_bytes"], last["at_least"], last["at_most"]),
            ("job", 0, True, 2_000_000_000),
        )
        self.assertIn("query id job of database postgres may have written more than the first one", got["statement"])
        got = self.big_job(0, **own)  # nothing else is known to have written: the job is first, no "none wrote"
        self.assertEqual((got["entries"][0]["query_id"], got["entries"][0]["wal_bytes"]), ("job", 0))
        self.assertNotIn("No statement", got["statement"])

    def compare(self, earlier, later):
        """(wal_bytes, at_least, at_most, calls) of a statement of 1,000 bytes and 8 calls that both readings have, with
        `earlier` and `later` in its records; None when it is not listed."""
        first = {"calls": 8, **earlier}
        second = {"written": 1_500, "calls": 10, **later}
        got = self.writers(wal_row(FROM_READING, "1", 1_000, **first), wal_row(UNTIL_READING, "1", **second))
        return next(((e["wal_bytes"], e["at_least"], e["at_most"], e["calls"]) for e in got["entries"]), None)

    def test_wal_difference_is_exact_only_over_the_same_entries(self):
        self.assertEqual(self.compare({}, {}), (500, False, None, 2))
        for name, value in (
            ("postgresql.statement.entries", "2"),  # added, or one evicted
            ("postgresql.statement.stats_since", "2026-12-11T10:00:00.000001Z"),  # the earliest began again
            ("postgresql.statement.latest_stats_since", "2026-12-11T11:28:00.000000Z"),  # a later one did
        ):
            self.assertEqual(self.compare({}, {name: value}), (500, True, None, 2), name)
        own = {"postgresql.statement.own_stats_since": "false"}
        self.assertEqual(self.compare(own, own), (500, True, None, 2))
        # an entry went away: the sums shrank, and nothing negative comes of it
        fewer = {"postgresql.statement.entries": "1", "written": 400, "calls": 3}
        self.assertEqual(self.compare({"postgresql.statement.entries": "2"}, fewer), (0, True, None, None))
        self.assertIsNone(self.compare({}, {"written": 1_000}))  # the same entries, nothing written

    def test_wal_full_page_images_are_never_negative(self):
        for later, want in ((70, 20), (50, 0), (49, None)):
            got = self.writers(
                wal_row(FROM_READING, "1", 1_000, images=50), wal_row(UNTIL_READING, "1", 1_500, images=later)
            )
            self.assertEqual(got["entries"][0]["full_page_images"], want)

    def test_wal_statement_without_own_starts_that_is_new_is_a_lower_bound(self):
        own = {"postgresql.statement.own_stats_since": "false"}
        got = self.writers(wal_row(FROM_READING, "1", 9_000, **own), wal_row(UNTIL_READING, "2", 700, **own))
        self.assertEqual([(e["wal_bytes"], e["at_least"], e["at_most"]) for e in got["entries"]], [(700, True, None)])

    def test_wal_statement_of_many_roles(self):
        def entries(n, **more):
            return {"postgresql.statement.entries": str(n), **more}

        later = {"postgresql.statement.latest_stats_since": "2026-12-11T11:27:00.000000Z"}
        # one role ran it before, 30 do now: a lower bound, never a part of it or a false exact number
        got = self.both([("job", 500_000, entries(1))], [("job", 15_500_000, entries(30, **later))])
        self.assertEqual(got, {"job": (15_000_000, True, 0)})
        # the same 25 roles in both readings
        got = self.both([("job", 12_000, entries(25, calls=25))], [("job", 24_000, entries(25, calls=50))])
        self.assertEqual(got, {"job": (12_000, False, 25)})
        # new after the earlier reading, truncated, by 30 roles: exact and first
        new = entries(30, since="2026-12-11T11:26:00.000000Z", calls=30, **later)
        olds = [wal_row(UNTIL_READING, f"old{i:02}", 1_000_100 + i, "UPDATE t SET a = $1") for i in range(20)]
        got = self.writers(*self.union_reading(FROM_READING), *olds, wal_row(UNTIL_READING, "job", 900_000, **new))
        first = got["entries"][0]
        self.assertEqual(
            [first[k] for k in ("query_id", "wal_bytes", "at_least", "at_most", "calls")],
            ["job", 900_000, False, None, 30],
        )

    def test_wal_partly_reset_sum_is_not_first(self):
        # two roles, the entry of one was reset and nothing was written
        got = self.writers(
            wal_row(FROM_READING, "1", 30_015_000, calls=9, **{"postgresql.statement.entries": "2"}),
            wal_row(FROM_READING, "2", 100),
            wal_row(UNTIL_READING, "1", 30_000_000, calls=4),
            wal_row(UNTIL_READING, "2", 600),
        )
        self.assertEqual(
            [(e["query_id"], e["wal_bytes"], e["at_least"], e["at_most"], e["calls"]) for e in got["entries"]],
            [("2", 500, False, None, 0), ("1", 0, True, None, None)],
        )
        self.assertIn("far too low when entries of a statement were reset", got["statement"])

    def test_wal_nothing_known_is_listed_only_if_there_is_room(self):
        reset = {"postgresql.statement.latest_stats_since": "2026-12-11T11:28:00.000000Z"}
        for others, listed in ((9, True), (10, False)):
            rows = [wal_row(FROM_READING, "0", 100), wal_row(UNTIL_READING, "0", 100, **reset)]
            for n in range(1, others + 1):
                rows += [wal_row(FROM_READING, str(n), 100), wal_row(UNTIL_READING, str(n), 200)]
            got = self.writers(*rows)["entries"]
            self.assertEqual((len(got), "0" in [e["query_id"] for e in got]), (10, listed))

    def test_wal_statement_of_two_databases(self):
        shop = {"db.namespace": "shop"}
        got = self.writers(
            wal_row(FROM_READING, "1", 1_000),
            wal_row(FROM_READING, "1", 4_000, **shop),
            wal_row(UNTIL_READING, "1", 1_070),
            wal_row(UNTIL_READING, "1", 4_005, **shop),
        )["entries"]
        self.assertEqual([(e["database"], e["wal_bytes"]) for e in got], [("postgres", 70), ("shop", 5)])

    def test_wal_nothing_written_is_said_only_when_nothing_is_unknown(self):
        same = [wal_row(FROM_READING, "1", 100), wal_row(UNTIL_READING, "1", 100)]
        self.assertIn("No statement of the readings wrote WAL", self.writers(*same)["statement"])
        gone = [wal_row(FROM_READING, "2", 100)]
        cut = [same[0], wal_row(UNTIL_READING, "1", 100, **{"postgresql.statement.wal.truncated": "true"})]
        for rows in (same + gone, cut):
            got = self.writers(*rows)["statement"]
            self.assertNotIn("No statement of the readings", got)
            self.assertIn("is not known", got)

    def test_wal_comment_in_a_statement_ends_at_its_line(self):
        update = "UPDATE ww\nSET t = t  -- touch every row\nWHERE i < 2000"
        load = "-- nightly load of the staging table\nINSERT INTO ww (i, t)\nSELECT g, 'CUSTOMER' FROM s"
        rows = [wal_row(FROM_READING, "0", 1)]
        rows += [wal_row(UNTIL_READING, "1", 900, update), wal_row(UNTIL_READING, "2", 800, load)]
        texts = [e["statement"] for e in self.writers(*rows)["entries"]]
        self.assertIn("WHERE i < ?", texts[0])
        self.assertIn("INSERT INTO ww (i, t)", texts[1])
        self.assertNotIn("CUSTOMER", texts[1])

    def test_wal_record_with_a_bad_time_is_an_error(self):
        class Endpoints:
            def vl_rows(self, query, limit=None):
                return [{k: v for k, v in wal_row(FROM_READING, "1", 100).items() if k != "_time"}]

        target = {"service.instance.id": "pg-primary", "obenhub.cluster.name": "slice1"}
        first_firing = build.parse_time(UNTIL_READING)
        with self.assertRaisesRegex(build.BuildError, "WAL record"):
            build.build_wal_writers(Endpoints(), target, first_firing, 360, [])

    def test_wal_new_writer_on_a_server_of_larger_old_statements_is_first(self):
        new = wal_row(UNTIL_READING, "new", 600_000, since="2026-12-11T11:26:00.000000Z")
        later = [wal_row(UNTIL_READING, f"old{i:02}", 1_000_100 + i, "UPDATE t SET a = $1") for i in range(20)]
        got = self.writers(*self.union_reading(FROM_READING), *later, new)
        first = got["entries"][0]
        self.assertEqual((first["query_id"], first["wal_bytes"], first["at_least"]), ("new", 600_000, False))
        self.assertEqual(first["share"], 0.6)
        self.assertEqual({e["wal_bytes"] for e in got["entries"][1:]}, {100})

    def test_wal_no_reading(self):
        for rows in ([], [wal_row("2026-12-11T11:28:14Z", "1", 100)]):  # the second is over 3 minutes old
            got = self.writers(*rows)
            self.assertEqual(
                (got["from"], got["until"], got["entries"], got["server_wal_bytes"]), (None, None, [], None)
            )
            self.assertIn("No WAL record was received", got["statement"])
            self.assertIn("cannot be told from this event", got["statement"])

    def test_wal_one_reading_gives_no_rate(self):
        only = [wal_row(UNTIL_READING, "1", 100)]
        after = [wal_row("2026-12-11T11:31:16Z", "1", 900)]  # after the first firing: not read
        too_old = [wal_row("2026-12-11T11:22:14Z", "1", 1)]
        for rows in (only + after, only + too_old, [wal_row("2026-12-11T11:24:00Z", "1", 100)]):
            got = self.writers(*rows)
            self.assertEqual((got["from"], got["entries"]), (None, []), rows)
        self.assertIn("No WAL record was received", got["statement"])
        got = self.writers(*only)
        self.assertEqual(got["until"], "2026-12-11T11:31:00.000Z")
        self.assertIn("One reading cannot give a rate", got["statement"])

    def test_wal_truncated_by_the_record_or_the_cap(self):
        first = wal_row(FROM_READING, "0", 1)
        got = self.writers(first, wal_row(UNTIL_READING, "1", 100, **{"postgresql.statement.wal.truncated": "true"}))
        self.assertTrue(got["truncated"])
        got = self.writers(first, *(wal_row(UNTIL_READING, str(i), 100 + i) for i in range(11)))
        self.assertEqual((len(got["entries"]), got["truncated"]), (10, True))
        self.assertEqual(got["entries"][0]["query_id"], "10")

    def test_wal_share_unknown_without_the_metric(self):
        STATE["wal_total"] = None
        got = self.writers(wal_row(FROM_READING, "1", 100), wal_row(UNTIL_READING, "1", 600))
        self.assertEqual((got["server_wal_bytes"], got["entries"][0]["share"]), (None, None))
        self.assertIn("there is no share", got["statement"])

    def test_wal_statement_text_is_redacted_and_masked(self):
        secret = "ALTER ROLE r PASSWORD 'PLANTED'"
        literal = "CREATE TABLE t (a text DEFAULT 'CUSTOMER-NAME')"
        rows = [wal_row(FROM_READING, "0", 1)]
        rows += [wal_row(UNTIL_READING, "1", 900, secret), wal_row(UNTIL_READING, "2", 800, literal)]
        rows += [wal_row(UNTIL_READING, "3", 700, "x" * 5000)]
        STATE.update(alertname="PostgresWalSpike", wal=rows)
        event = self.event()
        self.assertNotIn("PLANTED", json.dumps(event))
        self.assertNotIn("CUSTOMER-NAME", json.dumps(event))
        texts = [e["statement"] for e in event["wal_writers"]["entries"]]
        self.assertEqual(texts[:2], ["ALTER ROLE r PASSWORD ***", "CREATE TABLE t (a text DEFAULT ?)"])
        self.assertEqual(texts[2], "x" * build.MAX_TEXT + build.CUT_MARK)
        self.assertEqual(event["redactions"], 2)
        self.assertTrue(any("were cut at" in n for n in event["notes"]))

    def test_wal_rows_of_another_instance_left_out(self):
        other = {"service.instance.id": "pg-standby"}
        got = self.writers(
            wal_row(FROM_READING, "1", 100),
            wal_row(UNTIL_READING, "1", 600),
            wal_row("2026-12-11T11:31:10Z", "9", 10_000_000, **other),
            wal_row(UNTIL_READING, "8", 10_000_000, **{"obenhub.cluster.name": "pgha"}),
        )
        self.assertEqual([e["query_id"] for e in got["entries"]], ["1"])
        self.assertEqual(got["until"], "2026-12-11T11:31:00.000Z")

    def test_wal_malformed_record_is_an_error(self):
        with self.assertRaisesRegex(build.BuildError, "WAL record"):
            self.writers(wal_row(FROM_READING, "1", 100), wal_row(UNTIL_READING, "1", "many"))

    def test_logsql_rule_has_no_series(self):
        STATE["alertname"] = "PostgresAuthenticationFailures"
        e = self.event()
        self.assertEqual((e["series"], e["rule"]["group"]), ([], "postgresql-logs"))
        self.assertIn("No metric was queried: the rule reads logs", e["series_statement"])
        self.assertTrue(any("LogsQL" in n for n in e["notes"]))

    def picked_group(self, *generators):
        STATE.update(alertname=BOTH, generators=list(generators))
        return self.event()["rule"]["group"]

    def test_the_rule_that_fired_is_picked(self):
        self.assertEqual(self.picked_group("222"), "postgresql-logs")
        self.assertEqual(self.picked_group("111"), "postgresql")

    def test_both_rules_fired_keeps_the_metric_rule(self):
        self.assertEqual(self.picked_group("222", "111"), "postgresql")

    def test_no_or_unknown_generator_keeps_the_first_rule(self):
        self.assertEqual(self.picked_group(), "postgresql")
        self.assertEqual(self.picked_group("999"), "postgresql")

    def test_unknown_rule_is_null(self):
        STATE["alertname"] = "NoSuchRule"
        e = self.event()
        self.assertIsNone(e["rule"])
        self.assertEqual(e["series"], [])
        self.assertIn("No metric was queried: the rule of the alert was not found", e["series_statement"])
        self.assertIsNone(e["runbook"])  # the anchor is no heading of the runbook page

    def test_runbook_section(self):
        url = build.packalerts.site_url() + "runbooks/postgresql/#postgresblockedsessions"
        rb = build.build_runbook(url)
        self.assertEqual(rb["source_file"], "docs/runbooks/postgresql.md")
        self.assertTrue(rb["section"].startswith("## PostgresBlockedSessions\n"))
        self.assertNotIn("\n## ", rb["section"])
        self.assertIn("pg_blocking_pids", rb["section"])
        ref = build.build_runbook(
            build.packalerts.site_url() + "reference/postgresql-pack-alerts/#postgresblockedsessions"
        )
        self.assertEqual(ref["source_file"], "docs/reference/postgresql-pack-alerts.md")
        self.assertIsNone(build.build_runbook(build.packalerts.site_url() + "runbooks/postgresql/#nosuchalert"))
        self.assertIsNone(build.build_runbook("https://example.com/runbooks/postgresql/#postgresblockedsessions"))
        self.assertIsNone(build.build_runbook(None))

    def test_section_of_ignores_headings_in_code_fences(self):
        text = "## A\nx\n```\n## not a heading\n```\ny\n## B\nz\n"
        self.assertEqual(build.section_of(text, "A"), "## A\nx\n```\n## not a heading\n```\ny")

    def test_inventory_match_and_no_match(self):
        match = build.build_inventory("slice1", {"service.instance.id": "pg-primary", "obenhub.cluster.name": "slice1"})
        self.assertEqual(match["id"], "pg-primary")
        self.assertEqual(match["collector"], "otelcol-slice1")
        self.assertIsNone(
            build.build_inventory("slice1", {"service.instance.id": "pg-nowhere", "obenhub.cluster.name": "slice1"})
        )
        self.assertIsNone(
            build.build_inventory("slice1", {"service.instance.id": "pg-primary", "obenhub.cluster.name": "other"})
        )
        self.assertIsNone(
            build.build_inventory("slice1", {"service.instance.id": None, "obenhub.cluster.name": "slice1"})
        )
        self.assertIsNone(
            build.build_inventory("nolab", {"service.instance.id": "pg-primary", "obenhub.cluster.name": "slice1"})
        )
        self.assertIsNotNone(self.event()["inventory"])

    # (text, secret that must be gone): every case of the auditor's red.py and red2.py that the rule covers
    MASKED = (
        ("CREATE USER app PASSWORD 'secret1'", "secret1"),
        ("CREATE USER app WITH ENCRYPTED PASSWORD 'secret2'", "secret2"),
        ("alter role x password 'it''s secret3'", "secret3"),
        ("ALTER ROLE x PASSWORD E'it\\'s secret4'", "secret4"),
        ("ALTER ROLE x PASSWORD $$secret5$$", "secret5"),
        ("ALTER ROLE x PASSWORD $tag$secret6$tag$", "secret6"),
        ("ALTER ROLE x PASSWORD\n'secret7'", "secret7"),
        ("ALTER ROLE x PASSWORD /*c*/ 'secret8'", "secret8"),
        ("ALTER ROLE x PASSWORD U&'secret9'", "secret9"),
        ("host=h user=u password='sec ret10' dbname=d", "ret10"),
        ("host=h user=u password=secret11 dbname=d", "secret11"),
        ('host=h password = "sec ret12"', "ret12"),
        ("host=h password='it\\'s secret13'", "secret13"),
        ("PGPASSWORD=secret14 psql", "secret14"),
        ("sslpassword=secret15", "secret15"),
        ("db_password=secret15b", "secret15b"),
        ("postgresql://user:pa@ss16@host/db", "ss16"),
        ("postgres://user:p%40ss18@host:5432/db", "ss18"),
        ("postgresql://user:secret19@host/db?password=secret20&sslmode=require", "secret19"),
        ("postgresql://user:secret19@host/db?password=secret20&sslmode=require", "secret20"),
        ("postgresql://host/db?user=u&password=secret21", "secret21"),
        ("POSTGRESQL://U:secret22@h/d", "secret22"),
        ("jdbc:postgresql://h/d?user=u&password=secret23", "secret23"),
        ("password: secret24", "secret24"),
        ('"password":"secret25"', "secret25"),
        ("password=pa,secret25b", "secret25b"),
        ("ALTER USER a PASSWORD 'md5abcdef0123456789abcdef0123456789'", "md5abcdef"),
        ("statement: CREATE ROLE r LOGIN PASSWORD 'sec;ret26'; SELECT 1", "ret26"),
        ("ALTER USER a PASSWORD 'unterminated27", "unterminated27"),
        ("PASSWORD 'a' PASSWORD 'b'", "'b'"),
        ("pwd=secret30", "secret30"),
        ("token=secret32", "secret32"),
        ("client_secret: secret32b", "secret32b"),
        ("Authorization: Bearer secret33", "secret33"),
        ("CREATE SUBSCRIPTION s CONNECTION 'host=h password=secret34 dbname=d'", "secret34"),
        ("CREATE SERVER s OPTIONS (password 'secret35')", "secret35"),
        ("CREATE USER MAPPING FOR x SERVER s OPTIONS (user 'u', password 'secret36')", "secret36"),
        ("ALTER USER a PASSWORD\t'secret37'", "secret37"),
        ("password=secret38\u00a0x", "secret38"),
        ("PASSWORD  'x'' ' ", "x''"),
        ("ALTER ROLE x PASSWORD 'abc\nSECRETLINE2'", "SECRETLINE2"),
        ("host=h password='abc\nSECRETLINE2' dbname=d", "SECRETLINE2"),
        ("ALTER ROLE x PASSWORD /* c1\n c2 */ 'SECRETLINE3'", "SECRETLINE3"),
        ("ALTER ROLE x PASSWORD -- c\n'SECRETLINE4'", "SECRETLINE4"),
        ("ALTER ROLE x PASSWORD -- c\n-- d\n'SECRETLINE5'", "SECRETLINE5"),
        ("ALTER ROLE x PASSWORD /* c */ 'SECRETLINE5c'", "SECRETLINE5c"),
        ("Key (password)=(S3CRET) already exists", "S3CRET"),
        ("DETAIL:  Key (token)=(abc123) already exists.", "abc123"),
        ("Key (a, secret)=(1, S3CRETB) already exists", "S3CRETB"),
        ('{"password" : "SECRETJSON"}', "SECRETJSON"),
        ('{"db_token":"SECRETJSON2"}', "SECRETJSON2"),
        ("secret=secret31 token=secret32c", "secret32c"),
        ("password=$PGPASSWORD", "PGPASSWORD"),
        ("FATAL:  no pg_hba.conf entry; password: required", "required"),
        ("the password: is rotated by the operator; see runbook", "rotated"),
        ('rotate the password "regularly" per policy', "regularly"),
        ("PASSWORD ''", "''"),
        ("ALTER ROLE x PASSWORD $$abc\nSECRETLINE6$$", "SECRETLINE6"),
        ("ALTER ROLE x PASSWORD \r\n 'SECRETLINE7'", "SECRETLINE7"),
        ("statement: ALTER ROLE x\n PASSWORD 'SECRETLINE8'\n; select 1", "SECRETLINE8"),
        ("statement: ALTER ROLE x\n PASSWORD 'SECRETLINE8'\n; select 1", "select 1"),  # to the end of the string
        ("PASSWORD\u00a0'SECRETNBSP'", "SECRETNBSP"),
        ("PASSWORD\u2028'SECRETLS'", "SECRETLS"),
        ("PASSWORD 'SECRET9' \\g", "SECRET9"),
        ("postgres://u:SEC%40RETURL4@h/d", "RETURL4"),
        ("postgres://:SECRETURL5@h/d", "SECRETURL5"),
        ("http://u:SECRETURL7@h and mail a@b", "SECRETURL7"),
        ("mongodb+srv://u:SECRETURL8@h", "SECRETURL8"),
        ('"dsn":"postgres://u:SECRETURL9@h/d","x":"a@b"', "SECRETURL9"),
        ("postgres://app:S21@db:5432/x", "S21"),
    )
    INTACT = (
        "ALTER ROLE x PASSWORD NULL",
        "ALTER ROLE app PASSWORD NULL; -- reset",
        'password authentication failed for user "app"',
        'FATAL:  password authentication failed for user "app"',
        "password_encryption = scram",
        "user=app password_encryption=md5",
        'parameter "password_encryption" changed to "scram-sha-256"',
        "no password supplied",
        "PASSWORD '***'",
        "password=***",
        'column "db_password" does not exist',
        'ERROR:  column "client_secret" of relation "t" does not exist',
        'ERROR:  syntax error at or near "auth_token"',
        'SELECT "password" "alias" FROM t',
        'ERROR:  invalid value for parameter "password_encryption": "x"',
        "ALTER ROLE x PASSWORD /* reset */ NULL",
        "SELECT password /* col */ FROM users",
        "SELECT password $1 FROM users",
        "SELECT token $5",
        "host=h user=u passfile=/x password_file=/y",
        'ERROR: column "password" does not exist at character 8',
        'ERROR:  permission denied for column "password" of relation "users"',
        "LOG:  statement: SELECT password, name FROM users WHERE id = 3",
        "Password authentication failures high on pg-primary: 5",
        "DETAIL:  Process holding the lock: 99. Wait queue: 123. password reset blocked",
        "process 123 still waiting for ShareLock on transaction 5 after 1000.121 ms",
        "process 7 acquired ShareLock on transaction 745 after 2500.001 ms",
        # token and secret in ordinary PostgreSQL messages
        'ERROR:  syntax error at or near "token" at character 15',
        'ERROR:  syntax error at or near "secret"',
        'ERROR:  column "secret" does not exist',
        'ERROR:  invalid input syntax for type integer: "token"',
        'ERROR:  unterminated quoted identifier at or near "token',
        "LOG:  tokens issued: 5",
        "checkpoint starting: time",
        "https://example.com:8080/profile/@alice",
        "http://host:8080/q?email=a@b.com",
        "postgres://app@db:5432/x and host:port",
        "postgresql://user:pa/ss17@host/db",  # a raw `/` is not user-info (RFC 3986 3.2.1): not a valid URL, not masked
    )

    def test_redaction_masks_every_secret_of_the_audit_cases(self):
        for text, secret in self.MASKED:
            r = build.Redactor()
            out = r.text(text)
            self.assertNotIn(secret, out, text)
            self.assertGreater(r.count, 0, text)
            self.assertEqual(build.Redactor().text(out), out, f"not idempotent: {text}")

    def test_redaction_leaves_plain_text_alone(self):
        for text in self.INTACT:
            r = build.Redactor()
            self.assertEqual(r.text(text), text)
            self.assertEqual(r.count, 0, text)

    def test_redaction_forms(self):
        red = lambda t: build.Redactor().text(t)  # noqa: E731
        self.assertEqual(red("host=h password=S dbname=d"), "host=h password=***")
        self.assertEqual(red("PASSWORD 'S26'\nand password=S27"), "PASSWORD ***")  # to the end of the string
        self.assertEqual(red("postgres://app:S@db/x"), "postgres://app:***@db/x")
        self.assertEqual(red("postgresql://user:pa@ss@host/db"), "postgresql://user:***@host/db")
        self.assertEqual(red('{"password": "S", "user": "u"}'), '{"password":***')
        self.assertEqual(red("password:"), "password:")  # nothing after the colon

    def test_redaction_is_linear_on_long_tokens(self):
        for text in (
            "a" * 40000,
            "x://" * 10000,
            "x://u:" * 8000,
            "password/*" * 5000,
            "password " * 5000,
            "a.a." * 10000 + "://",
            "http://" + "u:" * 20000 + "@",
            "password --" * 4000,
            "-- password " * 4000,
            "password -- " * 4000,
            "password /* " * 4000,
            "password ENCRYPTED " * 2000,
            "x password=" * 4000,
        ):
            # CPU time of this process: wall time also counts waiting on a loaded machine
            t = time.process_time()
            build.Redactor().text(text)
            self.assertLess(time.process_time() - t, 1.0, text[:20])

    def test_redaction_tree_scope_and_keys(self):
        r = build.Redactor()
        tree = {
            "schema_version": "obenhub.diagnosis/v1",
            "alerts": [
                {"starts_at": "2026-12-11T11:31:15Z", "labels": {"password=S1": "v", "starts_at": "password=S2"}}
            ],
            "rule": {"expr": "x # password=repo", "file": "password: repo"},
            "runbook": {"section": "stale password: fix the client"},
            "inventory": {"note": "token=repo"},
            "logs": {"query": 'x password="q"', "lines": [{"time": "t", "message": "password=S3"}]},
            "notes": ["password=S4"],
            "n": 3,
        }
        out = r.tree(tree)
        self.assertEqual(out["alerts"][0]["starts_at"], "2026-12-11T11:31:15Z")
        self.assertEqual(out["alerts"][0]["labels"], {"password=***": "***", "starts_at": "password=***"})
        self.assertEqual(out["rule"], tree["rule"])
        self.assertEqual(out["runbook"], tree["runbook"])
        self.assertEqual(out["inventory"], tree["inventory"])
        self.assertEqual(out["logs"]["query"], "x password=***")  # logs.query interpolates labels: scanned
        self.assertEqual(out["logs"]["lines"][0], {"time": "t", "message": "password=***"})
        self.assertEqual(out["notes"], ["password=***"])
        self.assertEqual((out["n"], r.count), (3, 6))

    # documented gaps: not masked today; asserted so that a later change is noticed
    GAPS = (
        'password("S")',
        "secret_key=S",
        "password_hash=S",
        "pass=S",
        "passwd=S",
        "pw=S",
        "apikey=S",
        "api_key: S",
        "password\u200b= 'S'",
        "PASSWORD\x00'S'",
        "PASSWORD /* unterminated\n'S'",
        'x \\"password\\":\\"S\\"',
        'x "password"="S"',
        "\"password\" 'S'",
        "user:S@host:5432/db",
        "//user:S@host/db",
        "postgres://user:S @host",
        "postgres://u:S\n@h/d",
    )
    # accepted over-masking: the trigger matches ordinary text
    OVERMASKED = (
        ('Token "abc" is invalid', "Token ***"),
        ("SET SESSION AUTHORIZATION 'app'", "SET SESSION AUTHORIZATION ***"),
        ("SELECT * FROM users WHERE token = 'abc'", "SELECT * FROM users WHERE token =***"),
        ("the password: is rotated by the operator", "the password:***"),
    )

    def test_documented_gaps_are_not_masked(self):
        for text in self.GAPS:
            r = build.Redactor()
            self.assertEqual(r.text(text), text, text)
            self.assertEqual(r.count, 0, text)

    def test_accepted_over_masking(self):
        for text, want in self.OVERMASKED:
            self.assertEqual(build.Redactor().text(text), want, text)

    def test_exact_outputs(self):
        red = lambda t: build.Redactor().text(t)  # noqa: E731
        self.assertEqual(red("PASSWORD ''"), "PASSWORD ***")
        self.assertEqual(red("secret=secret31 token=x"), "secret=***")
        self.assertEqual(red("password=$PGPASSWORD"), "password=***")
        self.assertEqual(
            red("FATAL:  no pg_hba.conf entry; password: required"), "FATAL:  no pg_hba.conf entry; password:***"
        )
        self.assertEqual(red("Key (password)=(S3CRET) already exists"), "Key (password)=(***")
        self.assertEqual(red("PASSWORD /* c1\n c2 */ 'S'"), "PASSWORD /* c1\n c2 */ ***")
        self.assertEqual(red('"password":"S"'), '"password":***')

    def test_value_of_a_key_that_names_a_secret_is_masked_whole(self):
        r = build.Redactor()
        out = r.tree(
            {
                "alerts": [
                    {
                        "labels": {"db_password": "hunter2", "TOKEN_ID": "abc def", "x": "y"},
                        "annotations": {"nested": {"client_secret": ["a", {"b": "c"}]}},
                    }
                ]
            }
        )
        self.assertEqual(out["alerts"][0]["labels"], {"db_password": "***", "TOKEN_ID": "***", "x": "y"})
        self.assertEqual(out["alerts"][0]["annotations"], {"nested": {"client_secret": ["***", {"b": "***"}]}})
        self.assertEqual(r.count, 3)

    def test_long_outside_text_is_cut_before_redaction(self):
        STATE["extra_rows"] = [
            {
                "_time": "2026-12-11T11:36:00Z",
                "error_severity": "ERROR",
                "state_code": "",
                "_msg": "x" * 10000 + " password=S",
            }
        ]
        e = self.event()
        msg = e["logs"]["lines"][0]["message"]
        self.assertEqual(len(msg), 4096 + len(build.CUT_MARK))
        self.assertTrue(msg.endswith(build.CUT_MARK))
        self.assertTrue(any("cut at 4096" in n for n in e["notes"]))

    def test_secret_in_the_instance_label_is_not_in_the_query(self):
        secret = "SeCr3tVal"
        STATE["instance"] = f"db-password={secret}"
        ep = build.Endpoints(self.env)
        e = build.build_event(ep, "slice1", STATE["alertname"], STATE["instance"], AT, NOW)
        self.assertNotIn(secret, json.dumps(e))
        self.assertIsNotNone(e["logs"]["query"])
        self.assertIn("***", e["logs"]["query"])

    def test_runbook_text_stays_intact_in_an_event(self):
        STATE["alertname"] = "PostgresAuthenticationFailures"
        e = self.event()
        want = build.build_runbook(e["alerts"][0]["annotations"]["runbook_url"])
        self.assertIsNotNone(want)
        self.assertIn("stale password: fix the client", e["runbook"]["section"])
        self.assertEqual(e["runbook"], want)

    def test_secret_in_every_outside_field_source_is_gone(self):
        secret = "SeCr3tVal"
        STATE["secret"] = secret
        STATE["extra_rows"] = [
            {
                "_time": "2026-12-11T11:36:00Z",
                "error_severity": "ERROR",
                "state_code": "28P01",
                "_msg": f"statement: ALTER ROLE x PASSWORD '{secret}'",
            }
        ]
        e = self.event()  # also validates against the schema
        text = json.dumps(e)
        self.assertNotIn(secret, text)
        self.assertGreaterEqual(e["redactions"], 7)
        # the secret really went through every source: the fake put it in each (a leak shows as the keyword kept)
        self.assertIn("password=***", e["alerts"][0]["labels"]["evil"])
        self.assertIn("***", e["alerts"][0]["annotations"]["summary"])
        self.assertIn("PASSWORD ***", e["logs"]["lines"][0]["message"])
        self.assertTrue(any("password=***" in c["message"] for c in e["recent_changes"]))
        self.assertTrue(any(r["alertname"].startswith("Related password=***") for r in e["related_alerts"]))
        self.assertIn("password=***", " ".join(e["logs"]["counts"]["error_severity"]))
        self.assertTrue(any("password" in n and "***" in n for n in e["notes"]))  # the runbook_url note
        self.assertTrue(
            any("password: ***" in s["labels"]["evil"] or "***" in s["labels"]["evil"] for s in e["series"])
        )

    def test_whole_event_is_redacted_once_at_the_end(self):
        # the tree call is what removes the secrets: build_event must call Redactor.tree
        STATE["secret"] = "SeCr3tVal"
        original = build.Redactor.tree
        build.Redactor.tree = lambda self, value, parent=None: value  # noqa: ARG005
        try:
            ep = build.Endpoints(self.env)
            e = build.build_event(ep, "slice1", STATE["alertname"], "pg-primary", AT, NOW)
        finally:
            build.Redactor.tree = original
        self.assertIn("SeCr3tVal", json.dumps(e))

    def test_changes_cap_and_exact_filter(self):
        STATE["changes"] = 80
        e = self.event()
        self.assertEqual(len(e["recent_changes"]), 50)
        self.assertTrue(e["recent_changes_truncated"])
        # the server runs the same pattern as the Python filter, and is asked for one row more than it keeps
        form = next(f for p, f in QUERIES if "received SIGHUP" in f.get("query", ""))
        self.assertIn(json.dumps(build.CHANGE.pattern), form["query"])
        self.assertEqual(form["limit"], "51")
        STATE["changes"] = 0
        self.assertFalse(self.event()["recent_changes_truncated"])

    def test_subsecond_now_keeps_the_last_notification(self):
        now = build.parse_time("2026-12-11T11:31:22.800Z")
        STATE["resolved"] = False
        ep = build.Endpoints(self.env)
        e = build.build_event(ep, "slice1", STATE["alertname"], "pg-primary", AT, now)
        self.assertGreaterEqual(build.parse_time(e["window"]["end"]), now)
        self.assertEqual(e["window"]["end"], "2026-12-11T11:31:23Z")
        notifications_query = next(f["query"] for p, f in QUERIES if "| fields _time, alerts" in f.get("query", ""))
        self.assertIn("2026-12-11T11:31:23Z]", notifications_query)  # a notification at :22.519 is inside
        self.assertEqual(
            build.ceil_second(build.parse_time("2026-12-11T11:31:23Z")), build.parse_time("2026-12-11T11:31:23Z")
        )

    def test_dotted_names_are_read_from_the_rule_files(self):
        got = build.dotted_labels(
            {"postgresql_replication_slot_name": "s", "service_instance_id": "i", "alertgroup": "g", "severity": "w"}
        )
        self.assertEqual(
            got,
            {"postgresql.replication_slot.name": "s", "service.instance.id": "i", "alertgroup": "g", "severity": "w"},
        )

    def run_cli(self, *args, env=None):
        full = {"PATH": os.environ["PATH"], **(env if env is not None else self.env)}
        return subprocess.run(
            [sys.executable, "-I", str(HERE / "build.py"), *args], capture_output=True, text=True, env=full, check=False
        )

    def test_unreachable_endpoint_fails(self):
        dead = {**self.env, "VL": "http://127.0.0.1:1"}
        out = Path(self.tmp.name) / "never.json"
        done = self.run_cli(
            "--lab",
            "slice1",
            "--alertname",
            "PostgresBlockedSessions",
            "--instance",
            "pg-primary",
            "--at",
            FIRED,
            "--out",
            str(out),
            env=dead,
        )
        self.assertEqual(done.returncode, 2)
        self.assertIn("endpoint http://127.0.0.1:1/select/logsql/query failed", done.stderr)
        self.assertFalse(out.exists())
        self.assertEqual(done.stdout, "")
        dead = {**self.env, "VMALERT": "http://127.0.0.1:1"}
        done = self.run_cli(
            "--lab",
            "slice1",
            "--alertname",
            "PostgresBlockedSessions",
            "--instance",
            "pg-primary",
            "--at",
            FIRED,
            env=dead,
        )
        self.assertEqual((done.returncode, done.stdout), (2, ""))

    def test_single_mode_cli(self):
        done = self.run_cli(
            "--lab", "slice1", "--alertname", "PostgresBlockedSessions", "--instance", "pg-primary", "--at", FIRED
        )
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(json.loads(done.stdout)["alerts"][0]["alertname"], "PostgresBlockedSessions")

    def test_the_alert_of_another_cluster_is_not_in_the_event(self):
        # cluster a fired first: without the cluster it is the target of an event meant for cluster b
        STATE["clusters"] = [("a", "2026-12-11T11:31:00Z"), ("b", "2026-12-11T11:31:10Z")]
        ep = build.Endpoints(self.env)
        for instance in ("pg-primary", ""):
            QUERIES.clear()
            e = build.build_event(ep, "slice1", STATE["alertname"], instance, AT, NOW, cluster="b")
            self.assertEqual([a["labels"]["obenhub.cluster.name"] for a in e["alerts"]], ["b"])
            self.assertEqual(e["target"]["obenhub.cluster.name"], "b")
            query = next(f["query"] for p, f in QUERIES if "| fields _time, alerts" in f.get("query", ""))
            # a notification that holds both clusters has no common cluster label: a filter on it would find none
            self.assertNotIn("obenhub_cluster_name", query)
        e = build.build_event(ep, "slice1", STATE["alertname"], "pg-primary", AT, NOW)  # as before: any cluster
        self.assertEqual([a["labels"]["obenhub.cluster.name"] for a in e["alerts"]], ["a", "b"])
        with self.assertRaisesRegex(build.NotFound, "of cluster c firing"):
            build.build_event(ep, "slice1", STATE["alertname"], "pg-primary", AT, NOW, cluster="c")
        args = ["--lab", "slice1", "--alertname", STATE["alertname"], "--at", FIRED]
        done = self.run_cli(*args, "--cluster", "b")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(json.loads(done.stdout)["target"]["obenhub.cluster.name"], "b")

    def test_retrospective_mode(self):
        runs = Path(self.tmp.name) / "runs.jsonl"
        rows = [
            {
                "suite": "S1",
                "scenario": "lock-blocked",
                "expected_alert": ["PostgresBlockedSessions:pg-primary"],
                "detected_at": {"PostgresBlockedSessions:pg-primary": FIRED},
                "detected": FIRED,
            },
            {"suite": "S1", "scenario": "control", "expected_alert": [], "detected_at": {}, "detected": None},
            {
                "suite": "S1",
                "scenario": "never",
                "expected_alert": ["PostgresBlockedSessions:pg-primary"],
                "detected_at": {},
                "detected": None,
            },
            {
                "suite": "S2",
                "scenario": "other-suite",
                "expected_alert": ["PostgresBlockedSessions:pg-primary"],
                "detected_at": {},
                "detected": FIRED,
            },
        ]
        runs.write_text("\n".join(json.dumps(r) for r in rows) + "\n", encoding="utf-8")
        out = Path(self.tmp.name) / "retro"
        done = self.run_cli("--lab", "slice1", "--runs", str(runs), "--suite", "S1", "--out", str(out))
        lines = [json.loads(line) for line in done.stdout.splitlines()]
        self.assertEqual([(s["scenario"], s["built"]) for s in lines], [("lock-blocked", True), ("never", False)])
        self.assertEqual(done.returncode, 1)  # one event could not be built
        good = lines[0]
        self.assertEqual(
            (good["series"], good["log_lines"], good["runbook_found"], good["schema_valid"]), (1, 3, True, True)
        )
        self.assertEqual(good["bytes"], (out / "lock-blocked-PostgresBlockedSessions-pg-primary.json").stat().st_size)
        self.assertEqual(
            sorted(p.name for p in out.iterdir()), ["lock-blocked-PostgresBlockedSessions-pg-primary.json"]
        )
        # a suite of other rows only, and an empty alert is read as "no instance"
        self.assertEqual(
            build.suite_alerts(runs, "S2"), [("other-suite", "PostgresBlockedSessions", "pg-primary", FIRED)]
        )
        self.assertEqual(
            self.run_cli("--lab", "slice1", "--runs", str(runs), "--suite", "none", "--out", str(out)).returncode, 2
        )

    def test_retrospective_same_alertname_on_two_instances_and_stale_output(self):
        runs = Path(self.tmp.name) / "runs-two.jsonl"
        entries = ["PostgresBlockedSessions:pg-primary", "PostgresBlockedSessions:pg-standby"]
        row = {
            "suite": "S3",
            "scenario": "two",
            "expected_alert": entries,
            "detected_at": {entries[0]: FIRED},
            "detected": FIRED,
        }
        runs.write_text(json.dumps(row) + "\n", encoding="utf-8")
        out = Path(self.tmp.name) / "retro-two"
        done = self.run_cli("--lab", "slice1", "--runs", str(runs), "--suite", "S3", "--out", str(out))
        built = [json.loads(line) for line in done.stdout.splitlines()]
        self.assertEqual([b["built"] for b in built], [True, False])  # the standby has no notification in the fake
        self.assertEqual([p.name for p in out.iterdir()], ["two-PostgresBlockedSessions-pg-primary.json"])
        # a second run into the now non-empty directory is refused before anything is written
        done = self.run_cli("--lab", "slice1", "--runs", str(runs), "--suite", "S3", "--out", str(out))
        self.assertEqual((done.returncode, done.stdout), (2, ""))
        self.assertIn("not an empty directory", done.stderr)
        # a suite without rows does not create the directory
        new = Path(self.tmp.name) / "never-created"
        done = self.run_cli("--lab", "slice1", "--runs", str(runs), "--suite", "none", "--out", str(new))
        self.assertEqual(done.returncode, 2)
        self.assertFalse(new.exists())
        self.assertEqual(build.re.sub(r"[^A-Za-z0-9._-]", "_", "a/b c:d"), "a_b_c_d")
        # the directory is created with the first event: a suite whose alerts all fail leaves none
        only_bad = Path(self.tmp.name) / "only-bad.jsonl"
        only_bad.write_text(
            json.dumps({"suite": "S4", "scenario": "x", "expected_alert": ["A:i"], "detected_at": {}, "detected": None})
            + "\n",
            encoding="utf-8",
        )
        lazy = Path(self.tmp.name) / "lazy"
        done = self.run_cli("--lab", "slice1", "--runs", str(only_bad), "--suite", "S4", "--out", str(lazy))
        self.assertEqual(done.returncode, 1)
        self.assertFalse(lazy.exists())

    def test_unreadable_rule_file_is_a_build_error(self):
        root = Path(self.tmp.name) / "fakeroot"
        (root / "packs/x/rules.yml").mkdir(
            parents=True
        )  # a directory where a rule file should be: unreadable as a file
        saved = (build.ROOT, build.packalerts.ROOT)
        build.ROOT = build.packalerts.ROOT = root
        build.underscored_names.cache_clear()
        try:
            with self.assertRaises(build.BuildError) as ctx:
                build.dotted_labels({"service_name": "x"})
            self.assertIn("cannot read the rule file", str(ctx.exception))
        finally:
            build.ROOT, build.packalerts.ROOT = saved
            build.underscored_names.cache_clear()
        self.assertEqual(build.dotted_labels({"service_name": "x"}), {"service.name": "x"})

    def test_bad_runs_file_is_exit_2_without_a_traceback(self):
        tmp = Path(self.tmp.name)
        (tmp / "bad.jsonl").write_text('{"suite": "S1", "scenario"\n', encoding="utf-8")
        (tmp / "notdict.jsonl").write_text("[1, 2]\n", encoding="utf-8")
        (tmp / "noscenario.jsonl").write_text('{"suite": "S1", "expected_alert": ["A:i"]}\n', encoding="utf-8")
        for name in ("missing.jsonl", "bad.jsonl", "notdict.jsonl", "noscenario.jsonl"):
            out = tmp / f"out-{name}"
            done = self.run_cli("--lab", "slice1", "--runs", str(tmp / name), "--suite", "S1", "--out", str(out))
            self.assertEqual(done.returncode, 2, name)
            self.assertNotIn("Traceback", done.stderr, name)
            self.assertIn("build.py:", done.stderr, name)
            self.assertFalse(out.exists(), name)

    def test_lab_must_be_a_lab_directory(self):
        for lab in ("nolab", "../lab/slice1", "Slice1", "slice1/"):
            done = self.run_cli("--lab", lab, "--alertname", "A", "--at", FIRED)
            self.assertEqual(done.returncode, 2, lab)
            self.assertIn("--lab", done.stderr)

    def test_usage_errors(self):
        self.assertEqual(self.run_cli("--lab", "slice1", "--alertname", "A").returncode, 2)
        self.assertEqual(self.run_cli("--lab", "slice1", "--suite", "S1").returncode, 2)

    def test_schema_rejects_a_broken_event(self):
        e = self.event()
        for mutate in (
            lambda d: d.update(schema_version="obenhub.diagnosis/v2"),
            lambda d: d.update(extra=1),
            lambda d: d["target"].pop("service.name"),
            lambda d: d.pop("lab"),
        ):
            bad = json.loads(json.dumps(e))
            mutate(bad)
            path = Path(self.tmp.name) / "bad.json"
            path.write_text(json.dumps(bad), encoding="utf-8")
            self.assertFalse(validate(path)[0])


if __name__ == "__main__":
    unittest.main()
