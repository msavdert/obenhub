#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Build the obenhub.diagnosis/v1 event of one alert group (ADR 0012, decision 4).

Single mode:        build.py --lab slice1 --alertname A --instance I --at TS [--out FILE]
Retrospective mode: build.py --lab slice1 --runs lab/slice1/results/runs.jsonl --suite ID --out DIR

Read-only: VictoriaMetrics (query_range), VictoriaLogs (logsql) and the vmalert rules API are only read.
Endpoints come from the environment with the defaults of lab/slice1/scenarios/lib.sh: VM, VL, VMALERT,
VMALERT_LOGS. Alertmanager is not read: the notifications it sent are stored in VictoriaLogs.
Standard library only; the schema check of the summary line uses check-jsonschema when it is on PATH.
"""

import argparse
import datetime as dt
import functools
import json
import math
import os
import re
import shutil
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
SCHEMA = Path(__file__).resolve().parent / "schema-v1.json"
sys.path.insert(0, str(ROOT / "scripts"))
import packalerts  # noqa: E402  (scripts/packalerts.py: the runbook_url and anchor rules of lint:alert-docs)

SCHEMA_VERSION = "obenhub.diagnosis/v1"
MAX_SERIES, MAX_POINTS, MAX_LINES, MAX_CHANGES = 20, 240, 50, 50
MAX_SESSIONS = 20  # of the event; one run of packs/postgresql/queries-locks.yaml has at most as many
# the lock records are searched from this long before the first firing to this long after it
BLOCK_BEFORE, BLOCK_AFTER = 5 * 60, 60
BLOCK_SPREAD = 60  # a run of another instance this much older than the newest one is left out
STATEMENT_CUT = 200  # characters: left(query, 200) of queries-locks.yaml
MIN_PAD, EXTRA_PAD, END_PAD = 30 * 60, 15 * 60, 10 * 60
LOOKBACK = 7 * 24 * 3600  # VictoriaLogs keeps about 7 days
SEVERITIES = ("WARNING", "ERROR", "FATAL", "PANIC")
# LOG-severity messages that are kept next to WARNING and above: the lock wait messages of log_lock_waits
# (and of a deadlock). Each is an ereport(LOG, ...) errmsg of ProcSleep() in src/backend/storage/lmgr/proc.c at tag
# REL_18_0 (read 2026-12-21, lines 1591-1639): "process %d still waiting for %s on %s after %ld.%03d ms",
# "process %d acquired %s on %s after ...", "process %d failed to acquire %s on %s after ...",
# "process %d avoided deadlock for %s on %s by rearranging queue order after ...",
# "process %d detected deadlock while waiting for %s on %s after ...". Seen verbatim in the slice1
# VictoriaLogs: only "still waiting for" (2026-12-21 01:08:00Z, lock-blocked pre-test). The same regex is the
# LogsQL filter (RE2 syntax) and a check in Python.
DIAGNOSTIC_LOG = re.compile(
    r"^process [0-9]+ (still waiting for|acquired|failed to acquire|avoided deadlock for|detected deadlock while waiting for) "
)
DOTTED_NAME = re.compile(r"(?<![\w.])[a-z][a-z0-9_]*(?:\.[a-z][a-z0-9_]*)+(?![\w.(])")
TARGET_KEYS = ("service.namespace", "service.name", "service.instance.id", "obenhub.cluster.name")
# PostgreSQL configuration-change log messages, all read in the REL_18_0 source on 2026-12-21:
# postmaster.c:2004 "received SIGHUP, reloading configuration files"; src/backend/utils/misc/guc.c (ProcessConfigFileInternal)
# 'parameter "%s" changed to "%s"' (569), 'parameter "%s" removed from configuration file, reset to default' (504),
# 'parameter "%s" cannot be changed without restarting the server' (468), 'configuration file "%s" contains errors'
# with the suffixes "; unaffected changes were applied" and "; no changes were applied" (611-621). The first three
# were also seen verbatim in the slice1 VictoriaLogs (pg-standby, 2026-12-17).
CHANGE = re.compile(
    r"^(received SIGHUP, reloading configuration files"
    r'|parameter ".+" (changed to .+|removed from configuration file.*|cannot be changed without restarting the server)'
    r'|configuration file ".+" contains errors.*)$'
)


class BuildError(Exception):
    """A failure the caller must see: an endpoint that does not answer, or no such alert."""


class NotFound(BuildError):
    pass


# ---- time -----------------------------------------------------------------------------------------------------


def parse_time(text):
    m = re.fullmatch(r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(\.\d+)?(Z|[+-]\d\d:\d\d)", text.strip())
    if not m:
        raise BuildError(f"not an RFC 3339 time: {text!r}")
    frac = (m.group(2) or "")[:7]
    zone = "+00:00" if m.group(3) == "Z" else m.group(3)
    return dt.datetime.fromisoformat(m.group(1) + frac + zone).astimezone(dt.UTC)


def fmt_time(t):
    return t.astimezone(dt.UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def ceil_second(t):
    """The next whole second (a bound that is a whole second past `t` still contains `t`)."""
    return t if t.microsecond == 0 else t.replace(microsecond=0) + dt.timedelta(seconds=1)


def fmt_precise(t):
    """Millisecond precision for log lines (VictoriaLogs _time has nanoseconds)."""
    return t.astimezone(dt.UTC).strftime("%Y-%m-%dT%H:%M:%S.") + f"{t.microsecond // 1000:03d}Z"


def fmt_duration(seconds):
    seconds = int(seconds)
    if seconds and seconds % 3600 == 0:
        return f"{seconds // 3600}h"
    if seconds and seconds % 60 == 0:
        return f"{seconds // 60}m"
    return f"{seconds}s"


# ---- redaction (ADR 0012, decision 9) -------------------------------------------------------------------------


MAX_TEXT = 4096  # an outside log message or change line is cut here before redaction
CUT_MARK = "\u2026[cut]"


def cut_text(text, cuts):
    """`text` limited to MAX_TEXT characters; every cut is counted in `cuts` (a list) for a note."""
    if len(text) <= MAX_TEXT:
        return text
    cuts.append(len(text))
    return text[:MAX_TEXT] + CUT_MARK


class Redactor:
    """Mask secrets in text that comes from outside the repository; `count` is the number of masked spans.

    Keyword rule (fail-safe, no parser of SQL quoting). The keywords are password, pwd, secret, token and
    authorization, in any case, as a whole word or the end of one (PGPASSWORD, sslpassword, db_password; not
    secret_key or password_hash). A keyword is followed by a gap (spaces, `/* */` and `--` comments, the words
    ENCRYPTED and UNENCRYPTED) and then a value start: `=`, `:`, `'`, `"`, `E'`, `U&'`, `$$` or `$tag$`. From the
    value start to the END OF THE WHOLE STRING is replaced by `***`. Exceptions: a word that contains a keyword and
    sits in double quotes is an identifier ("password", "client_secret"): it has no value, except as a JSON key
    ending in the keyword (`"password":`, `"db_token":`; not `"password_encryption":`); and in `Key (password)=(value)` the value after `)=(` is masked.
    URL rule: in `scheme://user:password@host` the password is masked up to the last `@` before the first `/`, `?`,
    `#` or whitespace.
    All patterns are linear: possessive and bounded gaps."""

    WORD = re.compile(r"\w+")
    KEYWORD = re.compile(r"(?i)password|pwd|secret|token|authorization")
    # a gap never consumes more than 2000 characters of comment: the cost of one keyword is bounded
    TRIGGER = re.compile(
        r"(?i)(?:\s++|/\*(?s:(?:(?!\*/).){0,2000}+)\*/|--[^\n]{0,2000}+\n?+|\b(?:UN)?ENCRYPTED\b)*+"
        r"(?P<trig>=|:|'|\"|[eu]&?'|\$\$|\$[a-z_][a-z0-9_]*\$)"
    )
    JSON_KEY = re.compile(r"\s*:")
    # the lookbehind anchors the scheme start (no restart inside a long token: linear time); user-info has no
    # whitespace, `/`, `?` or `#` (RFC 3986, 3.2.1)
    URL = re.compile(r"(?i)(?<![a-z0-9+.-])([a-z][a-z0-9+.-]*://[^\s/?#@:]*:)([^\s/?#]*)@")
    MASKED = re.compile(r"'?\*\*\*'?\s*")
    # the end of a cut statement: a URL whose user-info lost its `@` to the cut
    CUT_URL = re.compile(r"(?i)(?<![a-z0-9+.-])([a-z][a-z0-9+.-]*://[^\s/?#@:]*:)[^\s/?#]+\Z")

    def __init__(self):
        self.count = 0

    def _value_start(self, text, word):
        """Index where the value starts for a word that contains a keyword, or None."""
        ws, we = word.span()
        quoted = ws > 0 and text[ws - 1] == '"' and text[we : we + 1] == '"'
        if quoted:
            # a JSON key names the secret when the word ends with the keyword ("password", "db_token"); the name
            # of a parameter such as "password_encryption" does not
            if not any(k.end() == len(word.group()) for k in self.KEYWORD.finditer(word.group())):
                return None
            m = self.JSON_KEY.match(text, we + 1)
            return m.end() if m else None
        if text.startswith(")=(", we):
            return we + 3
        for k in self.KEYWORD.finditer(word.group()):
            m = self.TRIGGER.match(text, ws + k.end())
            if m:
                return m.end("trig") if m.group("trig") in ("=", ":") else m.start("trig")
        return None

    def text(self, text):
        def url(m):
            if m.group(2) == "***":
                return m.group(0)
            self.count += 1
            return f"{m.group(1)}***@"

        text = self.URL.sub(url, text)
        for word in self.WORD.finditer(text):
            if not self.KEYWORD.search(word.group()):
                continue
            value = self._value_start(text, word)
            if value is None:
                continue
            rest = text[value:]
            if not rest.strip() or self.MASKED.fullmatch(rest):
                continue  # nothing there, or masked already
            self.count += 1
            return text[:value] + "***"
        return text

    def has_keyword(self, name):
        return bool(self.KEYWORD.search(name))

    def blank(self, value):
        """`value` with every string replaced by `***` (the value of a key that names a secret)."""
        if isinstance(value, str):
            return "***"
        if isinstance(value, list):
            return [self.blank(v) for v in value]
        if isinstance(value, dict):
            return {k: self.blank(v) for k, v in value.items()}
        return value

    def tree(self, value, path=()):
        """A copy of a JSON value with every string and every object key redacted, except the paths in
        UNREDACTED (repository text and times). A path is the dotted object keys; lists add nothing. The value of a
        key that contains a keyword (password, token, ...) is masked whole."""
        if ".".join(path) in UNREDACTED:
            return value
        if isinstance(value, str):
            if ".".join(path) == "blocking_sessions.sessions.statement" and len(value) == STATEMENT_CUT:
                value, n = self.CUT_URL.subn(r"\1***", value)
                self.count += n
            return self.text(value)
        if isinstance(value, list):
            return [self.tree(v, path) for v in value]
        if isinstance(value, dict):
            out = {}
            for k, v in value.items():
                if self.has_keyword(k) and v not in ("***", "", None) and self.blank(v) != v:
                    self.count += 1
                    v = self.blank(v)
                else:
                    v = self.tree(v, (*path, k))
                out[self.text(k)] = v
            return out
        return value


# Not redacted: repository text (rule from the pack rule files via vmalert, runbook from docs/, inventory from
# lab/<lab>/targets.json), times and the schema version. Everything else is scanned, including logs.query, which
# interpolates alert labels.
UNREDACTED = frozenset(
    {
        "schema_version",
        "built_at",
        "window",
        "lab",
        "rule",
        "runbook",
        "inventory",
        "alerts.starts_at",
        "alerts.ends_at",
        "logs.lines.time",
        "blocking_sessions.sessions.time",
        "recent_changes.time",
        "related_alerts.first_seen",
    }
)


# ---- endpoints ------------------------------------------------------------------------------------------------


class Endpoints:
    def __init__(self, env=None):
        env = os.environ if env is None else env
        self.vm = env.get("VM", "http://127.0.0.1:18428")
        self.vl = env.get("VL", "http://127.0.0.1:19428")
        self.vmalert = env.get("VMALERT", "http://127.0.0.1:18880")
        self.vmalert_logs = env.get("VMALERT_LOGS", "http://127.0.0.1:18881")

    def _call(self, base, path, params=None):
        url = base.rstrip("/") + path
        data = urllib.parse.urlencode(params).encode() if params is not None else None
        try:
            with urllib.request.urlopen(urllib.request.Request(url, data=data), timeout=60) as r:  # noqa: S310
                return r.read().decode("utf-8")
        except (urllib.error.URLError, OSError) as e:
            raise BuildError(f"endpoint {url} failed: {e}") from e

    def vl_rows(self, query, limit=None):
        params = {"query": query}
        if limit:
            params["limit"] = str(limit)
        out = self._call(self.vl, "/select/logsql/query", params)
        try:
            return [json.loads(line) for line in out.splitlines() if line.strip()]
        except json.JSONDecodeError as e:
            raise BuildError(f"VictoriaLogs {self.vl}: answer is not JSON lines: {e}") from e

    def rules(self, base):
        try:
            data = json.loads(self._call(base, "/api/v1/rules"))
            return data["data"]["groups"]
        except (json.JSONDecodeError, KeyError, TypeError) as e:
            raise BuildError(f"vmalert {base}: unexpected /api/v1/rules answer: {e}") from e

    def query_range(self, expr, start, end, step):
        out = self._call(
            self.vm,
            "/api/v1/query_range",
            {"query": expr, "start": str(int(start.timestamp())), "end": str(int(end.timestamp())), "step": str(step)},
        )
        try:
            data = json.loads(out)
            if data.get("status") != "success":
                raise BuildError(f"VictoriaMetrics {self.vm}: query_range failed: {data.get('error', out[:200])}")
            return data["data"]["result"]
        except (json.JSONDecodeError, KeyError, TypeError) as e:
            raise BuildError(f"VictoriaMetrics {self.vm}: unexpected query_range answer: {e}") from e


def q(value):
    """A LogsQL string literal."""
    return json.dumps(value)


# ---- alerts from the stored notifications ---------------------------------------------------------------------


@functools.cache
def underscored_names():
    """{label with `_`: dotted name}. Alertmanager has no dot in a label name; the dotted names (ADR 0006) are read
    from the rule files the way the lab evaluates them: packs/*/rules.yml, packs/*/log-rules.yml and the lab's own
    vmalert rule files and the packs' Collector fragments (every dotted identifier in them), plus the four target keys."""
    names = set(TARGET_KEYS)
    files = [ROOT / "packs" / p / n for p in packalerts.packs_with_rules() for n in packalerts.RULE_FILES]
    files += list(
        (ROOT / "packs").glob("*/otelcol.y*ml")
    )  # the resource attributes the packs set (db.system.name, ...)
    files += [f for f in (ROOT / "lab").glob("**/vmalert/*.y*ml") if "tests" not in f.parts]
    for f in files:
        try:
            if f.exists():
                names.update(DOTTED_NAME.findall(f.read_text(encoding="utf-8")))
        except (OSError, UnicodeDecodeError) as e:
            raise BuildError(f"cannot read the rule file {f}: {e}") from e
    return {n.replace(".", "_"): n for n in sorted(names)}


def dotted_labels(labels):
    table = underscored_names()
    return {table.get(k, k): v for k, v in labels.items()}


def episodes(ep, alertname, instance, at, now):
    """The alerts of `alertname` (on `instance` when given) that were active at `at`, from the Alertmanager
    notifications stored in VictoriaLogs (fields: lab/scenarios/lib-core.sh window_alerts)."""
    lo, hi = at - dt.timedelta(seconds=LOOKBACK), ceil_second(min(now, at + dt.timedelta(seconds=LOOKBACK)))
    query = f"_time:[{fmt_time(lo)}, {fmt_time(hi)}] status:* commonLabels.alertname:={q(alertname)}"
    if instance:
        query += f" commonLabels.service_instance_id:={q(instance)}"
    rows = sorted(ep.vl_rows(query + " | fields _time, alerts"), key=lambda r: r["_time"])
    found = {}
    for row in rows:
        seen = parse_time(row["_time"])
        try:
            alerts = json.loads(row["alerts"])
        except (KeyError, json.JSONDecodeError) as e:
            raise BuildError(f"notification at {row.get('_time')} has no readable alerts field: {e}") from e
        for a in alerts:
            labels = a.get("labels", {})
            if labels.get("alertname") != alertname or (instance and labels.get("service_instance_id") != instance):
                continue
            key = (a.get("fingerprint"), a["startsAt"])
            item = found.setdefault(
                key, {"a": a, "starts": parse_time(a["startsAt"]), "resolved_seen": None, "ends": None}
            )
            if a.get("status") == "resolved":
                item["resolved_seen"], item["ends"] = seen, parse_time(a["endsAt"])
    active = [
        i for i in found.values() if i["starts"] <= at and (i["resolved_seen"] is None or i["resolved_seen"] > at)
    ]
    if not active:
        raise NotFound(f"no {alertname} alert{f' on {instance}' if instance else ''} firing at {fmt_time(at)}")
    return sorted(active, key=lambda i: i["starts"])


def alert_record(item):
    a = item["a"]
    return {
        "alertname": a["labels"]["alertname"],
        "labels": dotted_labels(a.get("labels", {})),
        "annotations": a.get("annotations", {}),
        "starts_at": fmt_time(item["starts"]),
        "ends_at": fmt_time(item["ends"]) if item["ends"] else None,
        "status": "resolved" if item["ends"] else "firing",
    }


# ---- rule -----------------------------------------------------------------------------------------------------


def fired_groups(items):
    """The vmalert group ids in the generatorURL of the delivered alerts (.../vmalert/alert?group_id=G&alert_id=A)."""
    urls = (i["a"].get("generatorURL", "") for i in items)
    return {g for u in urls for g in urllib.parse.parse_qs(urllib.parse.urlsplit(u).query).get("group_id", [])}


def find_rule(ep, alertname, severity, groups=frozenset()):
    """(rule dict for the event, vmalert group type, `for` in seconds) or (None, None, 0). One name can have several
    rules: those of a group that really fired (`groups`, see fired_groups) are preferred, then the severity decides
    (two tiers). Either filter is skipped when no rule passes it; the metric vmalert comes first."""
    candidates = []
    for base in (ep.vmalert, ep.vmalert_logs):
        for group in ep.rules(base):
            for rule in group.get("rules", []):
                if rule.get("name") == alertname:
                    candidates.append((group, rule))
    if not candidates:
        return None, None, 0
    candidates = [c for c in candidates if c[0].get("id") in groups] or candidates
    pick = [c for c in candidates if c[1].get("labels", {}).get("severity") == severity] or candidates
    group, rule = pick[0]
    event_rule = {
        "name": rule["name"],
        "expr": rule.get("query", "").strip(),
        "for": fmt_duration(rule.get("duration", 0)),
        "group": group.get("name", ""),
        "file": group.get("file") or rule.get("file", ""),
    }
    return event_rule, group.get("type", "prometheus"), rule.get("duration", 0)


# ---- series ---------------------------------------------------------------------------------------------------


def build_series(ep, expr, start, end, target):
    span = max(1, int((end - start).total_seconds()))
    step = max(15, math.ceil(span / (MAX_POINTS - 1)))
    result = ep.query_range(expr, start, end, step)
    keep = []
    for r in result:
        metric = r.get("metric", {})
        # the rule is evaluated for every target; the event keeps the series of this one (a series without the
        # label, such as a global limit, is kept)
        if all(
            metric.get(k) in (None, target[k]) for k in ("service.instance.id", "obenhub.cluster.name") if target[k]
        ):
            keep.append(r)
    keep.sort(key=lambda r: json.dumps(r.get("metric", {}), sort_keys=True))
    truncated = len(keep) > MAX_SERIES
    out = []
    for r in keep[:MAX_SERIES]:
        values = [[v[0], str(v[1])] for v in r.get("values", [])]
        if len(values) > MAX_POINTS:
            values, truncated = values[-MAX_POINTS:], True
        out.append({"labels": r.get("metric", {}), "values": values})
    return out, truncated


# ---- logs -----------------------------------------------------------------------------------------------------


def target_filter(target):
    parts = []
    if target["service.instance.id"]:
        parts.append(f"service.instance.id:={q(target['service.instance.id'])}")
    if target["obenhub.cluster.name"]:
        parts.append(f"obenhub.cluster.name:={q(target['obenhub.cluster.name'])}")
    return " ".join(parts)


def counts(rows, field):
    return {(r.get(field) or "none"): int(r["n"]) for r in rows}


def build_logs(ep, target, start, end, cuts):
    empty = {"query": None, "lines": [], "counts": {"error_severity": {}, "state_code": {}}, "truncated": False}
    tf = target_filter(target)
    if not tf:
        return empty, "the alert carries no service.instance.id or obenhub.cluster.name: no log query"
    keep = f"(error_severity:in({', '.join(SEVERITIES)}) or (error_severity:=LOG _msg:~{q(DIAGNOSTIC_LOG.pattern)}))"
    base = f"_time:[{fmt_time(start)}, {fmt_time(end)}] {tf} {keep}"
    query = f"{base} | sort by (_time desc)"
    rows = ep.vl_rows(query + " | fields _time, error_severity, state_code, _msg", limit=MAX_LINES + 1)
    lines = [
        {
            "time": fmt_precise(parse_time(r["_time"])),
            "severity": r.get("error_severity") or None,
            "state_code": r.get("state_code") or None,
            "message": cut_text(r.get("_msg", ""), cuts),
        }
        for r in rows[:MAX_LINES]
        if r.get("error_severity") != "LOG" or DIAGNOSTIC_LOG.match(r.get("_msg", ""))
    ]
    by_sev = ep.vl_rows(f"{base} | stats by (error_severity) count() n")
    by_state = ep.vl_rows(f"{base} | stats by (state_code) count() n")
    logs = {
        "query": query,
        "lines": lines,
        "counts": {"error_severity": counts(by_sev, "error_severity"), "state_code": counts(by_state, "state_code")},
        "truncated": len(rows) > MAX_LINES,
    }
    return logs, None


def build_changes(ep, target, start, end, cuts):
    tf = target_filter(target)
    if not tf:
        return [], False
    query = f"_time:[{fmt_time(start)}, {fmt_time(end)}] {tf} _msg:~{q(CHANGE.pattern)} | sort by (_time desc)"
    rows = ep.vl_rows(query + " | fields _time, _msg", limit=MAX_CHANGES + 1)
    changes = [
        {"time": fmt_precise(parse_time(r["_time"])), "message": cut_text(r["_msg"], cuts)}
        for r in rows
        if CHANGE.match(r.get("_msg", ""))
    ]
    return changes[:MAX_CHANGES], len(changes) > MAX_CHANGES


def build_related(ep, own, start, end):
    query = (
        f"_time:[{fmt_time(start)}, {fmt_time(end)}] status:* -commonLabels.alertname:=Watchdog "
        "| stats by (commonLabels.alertname, commonLabels.service_instance_id, status) min(_time) first, max(_time) last"
    )
    merged = {}
    for r in ep.vl_rows(query):
        key = (r["commonLabels.alertname"], r.get("commonLabels.service_instance_id") or None)
        if key == own:
            continue
        first, last = parse_time(r["first"]), parse_time(r["last"])
        m = merged.setdefault(key, {"first": first, "last": last, "status": r["status"]})
        m["first"] = min(m["first"], first)
        if last >= m["last"]:
            m["last"], m["status"] = last, r["status"]
    return [
        {"alertname": k[0], "instance": k[1], "status": v["status"], "first_seen": fmt_time(v["first"])}
        for k, v in sorted(merged.items(), key=lambda kv: (kv[1]["first"], kv[0][0], kv[0][1] or ""))
    ]


# ---- blocking sessions ----------------------------------------------------------------------------------------


def number(text):
    """The number a lock record holds as a string; None when empty."""
    if not text:
        return None
    try:
        return int(text)
    except ValueError as e:
        raise BuildError(f"lock record: not a number: {text!r}") from e


def session_of(row, cuts):
    def text(key):
        value = row.get(key)
        return cut_text(value, cuts) if value else None

    pids = row.get("postgresql.blocking.pids")
    return {
        "time": fmt_precise(parse_time(row["_time"])),
        "instance": text("service.instance.id"),
        "role": row.get("postgresql.lock.role"),
        "pid": number(row.get("postgresql.pid")),
        "blocks": number(row.get("postgresql.lock.blocked_session.count")),
        # empty: the blockers of this waiter were not looked up, which is not the same as none
        "blocked_by": [number(p) for p in pids.strip("{}").split(",") if p] if pids else None,
        "wait_age": number(row.get("postgresql.blocking.wait_duration")),
        "transaction_age": number(row.get("postgresql.lock.transaction_age")),
        "database": text("db.namespace"),
        "user": text("user.name"),
        "application": text("postgresql.application_name"),
        "state": text("postgresql.state"),
        "statement": text("db.query.text"),
    }


def build_blocking(ep, target, first_firing, end, cuts):
    """The sessions of the newest lock-record run of every instance (queries-locks.yaml): of the whole cluster,
    because an alert on PgBouncer can have its blocker in PostgreSQL; of the instance when the alert has no cluster.
    A run more than BLOCK_SPREAD seconds older than the newest of them is over and left out, but never the run of the
    alert's own instance, whose sessions also come first, so the cap cuts those of other instances."""
    cluster, instance = target["obenhub.cluster.name"], target["service.instance.id"]
    if cluster:
        tf = f"obenhub.cluster.name:={q(cluster)}"
    elif instance:
        tf = f"service.instance.id:={q(instance)}"
    else:
        return {"query": None, "sessions": [], "truncated": False}
    lo = first_firing - dt.timedelta(seconds=BLOCK_BEFORE)
    hi = min(ceil_second(first_firing + dt.timedelta(seconds=BLOCK_AFTER)), end)
    query = f"_time:[{fmt_time(lo)}, {fmt_time(hi)}] {tf} postgresql.lock.role:* | sort by (_time desc)"
    newest = {}  # instance -> rows of its newest run; all rows of one run share _time
    for r in ep.vl_rows(query):
        run = newest.setdefault(r.get("service.instance.id", ""), [r])
        if run[0] is not r and run[0]["_time"] == r["_time"]:
            run.append(r)
    runs = list(newest.values())
    if runs:
        oldest = max(parse_time(run[0]["_time"]) for run in runs) - dt.timedelta(seconds=BLOCK_SPREAD)
        runs = [
            run
            for run in runs
            if parse_time(run[0]["_time"]) >= oldest or (instance and run[0].get("service.instance.id") == instance)
        ]
    truncated = any(r.get("postgresql.lock.truncated") == "true" for run in runs for r in run)
    sessions = [session_of(r, cuts) for run in runs for r in run]
    sessions.sort(
        key=lambda s: (
            bool(instance) and s["instance"] != instance,
            s["role"] != "blocker",
            -(s["blocks"] or 0),
            -(s["wait_age"] or 0),
            -(s["transaction_age"] or 0),
            s["instance"] or "",
            s["pid"] or 0,
        )
    )
    return {
        "query": query,
        "sessions": sessions[:MAX_SESSIONS],
        "truncated": truncated or len(sessions) > MAX_SESSIONS,
    }


# ---- runbook and inventory ------------------------------------------------------------------------------------


def section_of(text, name):
    """The Markdown from `## <name>` to the next `## ` heading (code fences respected)."""
    out, inside, fence = [], False, False
    for line in text.split("\n"):
        if line.lstrip().startswith("```"):
            fence = not fence
        if not fence and line.startswith("## "):
            if inside:
                break
            inside = line[3:].strip() == name
        if inside:
            out.append(line)
    return "\n".join(out).strip("\n") if out else None


def build_runbook(url):
    """Resolve a runbook_url like lint:alert-docs builds it (packalerts.site_url, packalerts.anchor)."""
    if not url:
        return None
    try:
        site = packalerts.site_url()
    except (SystemExit, OSError) as e:
        raise BuildError(f"cannot read the site_url of zensical.toml: {e}") from e
    if not url.startswith(site):
        return None
    page, _, fragment = url[len(site) :].partition("#")
    parts = [p for p in page.split("/") if p]
    if len(parts) != 2 or parts[0] not in ("runbooks", "reference"):
        return None
    path = ROOT / "docs" / parts[0] / f"{parts[1]}.md"
    if not path.exists():
        return None
    try:
        text = path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as e:
        raise BuildError(f"cannot read the runbook {path}: {e}") from e
    for line in text.split("\n"):
        if line.startswith("## ") and packalerts.anchor(line[3:].strip()) == fragment:
            return {
                "url": url,
                "source_file": str(path.relative_to(ROOT)),
                "section": section_of(text, line[3:].strip()),
            }
    return None


def build_inventory(lab, target):
    path = ROOT / "lab" / lab / "targets.json"
    if not path.exists() or not target["service.instance.id"]:
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return next(
            (
                t
                for group in data.get("groups", [])
                for record in group.get("records", [])
                for t in record.get("targets", [])
                if t.get("id") == target["service.instance.id"]
                and t.get("cluster") in (None, target["obenhub.cluster.name"])
            ),
            None,
        )
    except (OSError, ValueError, AttributeError, TypeError) as e:
        raise BuildError(f"cannot read the inventory {path}: {e}") from e


# ---- the event ------------------------------------------------------------------------------------------------


def window_of(first_firing, resolved, rule_for_seconds, now):
    pad = max(MIN_PAD, rule_for_seconds + EXTRA_PAD)
    start = first_firing - dt.timedelta(seconds=pad)
    end = min(resolved + dt.timedelta(seconds=END_PAD), now) if resolved else now
    return start, ceil_second(end)


def build_event(ep, lab, alertname, instance, at, now):
    items = episodes(ep, alertname, instance, at, now)
    alerts = [alert_record(i) for i in items]
    first = items[0]["a"]
    raw = dotted_labels(first.get("labels", {}))
    target = {k: raw.get(k) for k in TARGET_KEYS}
    notes = []

    rule, rule_type, rule_for = find_rule(ep, alertname, first.get("labels", {}).get("severity"), fired_groups(items))
    if not rule:
        notes.append(f"no vmalert knows a rule named {alertname}: no rule, no series")

    resolved = max(i["ends"] for i in items) if all(i["ends"] for i in items) else None
    first_firing = min(i["starts"] for i in items)
    start, end = window_of(first_firing, resolved, rule_for, now)

    series, series_truncated = [], False
    if rule and rule_type == "vlogs":
        notes.append("the rule is a LogsQL rule (vmalert-logs): no metric series for its expression")
    elif rule:
        series, series_truncated = build_series(ep, rule["expr"], start, end, target)
    cuts = []
    logs, note = build_logs(ep, target, start, end, cuts)
    if note:
        notes.append(note)
    changes, changes_truncated = build_changes(ep, target, start, end, cuts)
    blocking = build_blocking(ep, target, first_firing, end, cuts)
    related = build_related(ep, (alertname, instance or target["service.instance.id"]), start, end)
    if cuts:
        notes.append(f"{len(cuts)} log message(s), change line(s) or statement(s) were cut at {MAX_TEXT} characters")
    url = first.get("annotations", {}).get("runbook_url")
    runbook = build_runbook(url)
    if url and not runbook:
        notes.append(f"runbook_url {url} does not resolve to a section of docs/")
    inventory = build_inventory(lab, target)

    event = {
        "schema_version": SCHEMA_VERSION,
        "built_at": fmt_time(now),
        "lab": lab,
        "window": {"start": fmt_time(start), "end": fmt_time(end)},
        "alerts": alerts,
        "target": target,
        "rule": rule,
        "series": series,
        "series_truncated": series_truncated,
        "logs": logs,
        "recent_changes": changes,
        "recent_changes_truncated": changes_truncated,
        "blocking_sessions": blocking,
        "related_alerts": related,
        "runbook": runbook,
        "inventory": inventory,
        "redactions": 0,
        "notes": notes,
    }
    # redaction, once, over the whole finished tree (every string and key; times and the schema version excepted)
    redactor = Redactor()
    event = redactor.tree(event)
    event["redactions"] = redactor.count
    return event


def schema_valid(path):
    """True/False from check-jsonschema, None when it is not installed."""
    tool = shutil.which("check-jsonschema")
    if not tool:
        return None
    done = subprocess.run([tool, "--schemafile", str(SCHEMA), str(path)], capture_output=True, text=True, check=False)
    return done.returncode == 0


# ---- retrospective mode ---------------------------------------------------------------------------------------


def suite_alerts(runs, suite):
    """(scenario, alertname, instance, detected time text) for every expected alert of the suite's rows.

    Fields read from runs.jsonl (lab/scenarios/lib-core.sh): suite, scenario, expected_alert ("Name:instance",
    the instance may be empty), detected_at (entry -> first firing notification time), detected (fallback)."""
    out = []
    try:
        lines = Path(runs).read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeDecodeError) as e:
        raise BuildError(f"cannot read --runs {runs}: {e}") from e
    for n, line in enumerate(lines, 1):
        if not line.strip():
            continue
        try:
            row = json.loads(line)
            if row.get("suite") != suite:
                continue
            for entry in row.get("expected_alert") or []:
                name, _, instance = entry.partition(":")
                when = (row.get("detected_at") or {}).get(entry) or row.get("detected")
                out.append((row["scenario"], name, instance, when))
        except (ValueError, AttributeError, KeyError, TypeError) as e:
            raise BuildError(f"{runs}:{n}: not a runs.jsonl row ({type(e).__name__}: {e})") from e
    return out


def run_suite(ep, args, now):
    out = Path(args.out)
    todo = suite_alerts(args.runs, args.suite)
    if not todo:
        raise BuildError(f"suite {args.suite}: no row with expected alerts in {args.runs}")
    if out.exists() and (not out.is_dir() or any(out.iterdir())):
        raise BuildError(f"{out} exists and is not an empty directory; stale files must not mix with the new events")
    failed = 0
    for scenario, name, instance, when in todo:
        summary = {
            "scenario": scenario,
            "alertname": name,
            "built": False,
            "bytes": 0,
            "series": 0,
            "log_lines": 0,
            "runbook_found": False,
            "schema_valid": None,
        }
        try:
            if not when:
                raise NotFound(f"{scenario}: {name} was never detected")
            event = build_event(ep, args.lab, name, instance, parse_time(when), now)
        except NotFound as e:
            summary["error"] = str(e)
            failed += 1
        else:
            out.mkdir(parents=True, exist_ok=True)  # only once an event is written
            part = re.sub(r"[^A-Za-z0-9._-]", "_", instance)
            path = out / (f"{scenario}-{name}-{part}.json" if part else f"{scenario}-{name}.json")
            text = json.dumps(event, indent=2, sort_keys=False) + "\n"
            path.write_text(text, encoding="utf-8")
            summary.update(
                built=True,
                bytes=len(text.encode()),
                series=len(event["series"]),
                log_lines=len(event["logs"]["lines"]),
                runbook_found=event["runbook"] is not None,
                schema_valid=schema_valid(path),
            )
        print(json.dumps(summary), flush=True)
    return 1 if failed else 0


def main(argv=None, now=None):
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("--lab", required=True, help="lab name (lab/<lab>/targets.json), e.g. slice1")
    p.add_argument("--alertname")
    p.add_argument("--instance", default="", help="service.instance.id of the alert; empty = any")
    p.add_argument("--at", help="RFC 3339 time at which the alert group was firing")
    p.add_argument("--runs", help="runs.jsonl of the lab (retrospective mode)")
    p.add_argument("--suite", help="suite id (retrospective mode)")
    p.add_argument(
        "--out", help="single mode: output file (default stdout); retrospective: an empty or new output directory"
    )
    args = p.parse_args(argv)
    if not re.fullmatch(r"[a-z0-9]+", args.lab) or not (ROOT / "lab" / args.lab).is_dir():
        p.error(f"--lab {args.lab!r} is not a directory under lab/ ([a-z0-9]+)")
    retro = bool(args.suite or args.runs)
    if retro and not (args.suite and args.runs and args.out):
        p.error("retrospective mode needs --runs, --suite and --out")
    if not retro and not (args.alertname and args.at):
        p.error("single mode needs --alertname and --at")
    now = now or dt.datetime.now(dt.UTC)
    ep = Endpoints()
    try:
        if retro:
            return run_suite(ep, args, now)
        event = build_event(ep, args.lab, args.alertname, args.instance, parse_time(args.at), now)
    except BuildError as e:
        print(f"build.py: {e}", file=sys.stderr)
        return 2
    text = json.dumps(event, indent=2) + "\n"
    if args.out:
        Path(args.out).write_text(text, encoding="utf-8")
    else:
        sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
