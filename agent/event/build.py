#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Build the obenhub.diagnosis/v1 event of one alert group (ADR 0012, decision 4).

Single mode:        build.py --lab slice1 --alertname A --instance I [--cluster C] --at TS [--out FILE]
--history-from TIME starts the search for recent_changes at TIME when that is later than 24 hours before the first
firing; a TIME after the first firing is an error.
Retrospective mode: build.py --lab slice1 --runs lab/slice1/results/runs.jsonl --suite ID --out DIR

Read-only: VictoriaMetrics (query_range), VictoriaLogs (logsql) and the vmalert rules API are only read.
Endpoints come from the environment with the defaults of lab/slice1/scenarios/lib.sh: VM, VL, VMALERT,
VMALERT_LOGS. Alertmanager is not read: the notifications it sent are stored in VictoriaLogs.
Standard library only; the schema check of the summary line uses check-jsonschema when it is on PATH.
"""

import argparse
import bisect
import collections
import datetime as dt
import functools
import itertools
import json
import math
import os
import re
import shutil
import statistics
import subprocess
import sys
import typing
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
SCHEMA = Path(__file__).resolve().parent / "schema-v1.json"
sys.path.insert(0, str(Path(__file__).resolve().parent))  # -I leaves the script's directory out
sys.path.insert(0, str(ROOT / "scripts"))
import packalerts  # noqa: E402  (scripts/packalerts.py: the runbook_url and anchor rules of lint:alert-docs)
import sqlmask  # noqa: E402

SCHEMA_VERSION = "obenhub.diagnosis/v1"
MAX_SERIES, MAX_POINTS, MAX_LINES, MAX_CHANGES = 20, 240, 50, 50
MAX_SESSIONS = 20  # of the event; one run of a pack's queries-locks.yaml has at most as many
# the lock records are searched from this long before the first firing to this long after it
BLOCK_BEFORE, BLOCK_AFTER = 5 * 60, 60
# a run of another instance this much older than the newest one is left out; so is, for first_symptom only, any run this
# much older than the first firing
BLOCK_SPREAD = 60
SYMPTOM_MARGIN = 10  # seconds; wait ages are rounded and a change record is timed by another clock
# changes of both sources: logged or applied up to this long before the first firing
CHANGE_BEFORE = 24 * 3600
APPLIED = "obenhub.change.applied_at"  # every change record has it: ISO 8601 with an offset or Z
PREVIOUS = "obenhub.change.previous_version"
HEARTBEAT = "obenhub.change.heartbeat"  # a record that says the change source was read; it is not a change
HEARTBEAT_BEFORE = 2 * 60  # a heartbeat this long before the first firing or later: the source was working
LOGGED_BEFORE = 60 * 60  # a PostgreSQL log line this long before the first firing or later: configuration is logged
MAX_CHANGE_ROWS = 1000  # distinct change records fetched, older than the period included
CHANGE_FIELDS = ("component", "version", "previous_version", "author", "link")
CONFIGURATION, DEPLOYMENT, DDL = "postgresql_configuration", "deployment_records", "postgresql_ddl_log"
SEQUENCE_ALERT = "PostgresSequenceNearExhaustion"
SEQUENCE_BEFORE = 15 * 60  # three 5-minute readings of queries-sequences.yaml
MAX_SEQUENCES = 10  # one reading of queries-sequences.yaml has at most as many
WAL_ALERT = "PostgresWalSpike"
WAL_PERIOD = 6 * 60  # the rule's `for:`, when vmalert does not give it
WAL_AGE = 3 * 60  # a reading this much older than the time it is taken for is not used: three of queries-wal.yaml
MAX_WAL_WRITERS = 10
WAL_TOP = 20  # the size of each group of queries-wal.yaml: (a) most cumulative WAL, (b) most per second
WAL_FLOOR = 60  # seconds: the least age in the rate of group (b), as in its SQL
# `application`: the windows of the request rate, in seconds
APP_LAST, APP_BEFORE = 2 * 60, 5 * 60
APP_USUAL_SPAN, APP_USUAL_STEP = 60 * 60, 5 * 60
APP_USUAL_MIN = 3  # fewer of the 5-minute rates of the hour do not make a usual one
# the usual rate is that of the window of before_firing on these days; the hour above only where neither counts
APP_SAME_TIME = (("yesterday", 24 * 3600), ("week_ago", 7 * 24 * 3600))
APP_SAME_COVER = 0.9  # of such a window the reports cover at least this share, or it is not read
APP_DAY_WORDS = {"yesterday": "yesterday", "week_ago": "a week ago"}
APP_STALE = 90  # SDKs export every 60 s by default (OTEL_METRIC_EXPORT_INTERVAL, specification v1.50.0)
APP_GAP = 5 * 60  # two samples further apart are not a series that went on
APP_EDGE = 10  # seconds a report may be late and still hold its instance's rate to the edge of a window
# requests expected and none seen: by chance under 1 % (e^-5) for requests that arrive independently
APP_EXPECTED = 5
# the least rate that day is usual with: APP_EXPECTED requests in its window, to the 4 places the event gives a rate
APP_SAME_FLOOR = round(APP_EXPECTED / APP_BEFORE, 4)
MAX_APP_SERVICES, MAX_APP_ROUTES = 5, 10
APPLICATION_UNKNOWN = "No application reports requests for this cluster: what users notice is not known."
APPLICATION_COVERAGE = (
    "Requests as the applications of this cluster report them (http.server.request.duration, cumulative): all of "
    "them, not only those that use a database. A request with error.type is an error. A request is counted when it "
    "ends, so one that hangs is in no number here. The last 2 minutes can still hold requests from before they "
    "stopped (no_request_since). null: not reported or not enough to tell, not zero. usual_requests_per_second: the "
    "rate in the window of before_firing one day earlier (usual_yesterday), a week earlier (usual_week_ago) where "
    "yesterday has none, and in the hour before the alert only where neither has one; usual_from says which. A day "
    "with fewer than 5 requests in that window is not taken. Either day may itself have been unusual."
)
COVERAGE = (
    "recent_changes holds only what the sources listed here recorded, in the period each was searched. Nothing else "
    "is visible: not {}, data loads, host, network or manual changes that no source records. "
    "An empty list does not mean that nothing changed."
)
POSTGRESQL_UNSEEN = (
    "schema changes (DDL) that the DDL log does not show (the statement of postgresql_ddl_log says which)"
)
# A statement line of log_statement: exec_simple_query logs "statement: <query string>", exec_execute_message
# "execute <name>[/<portal>]: <query>" or "execute fetch from ..." (src/backend/tcop/postgres.c, REL_19_0). A line of
# log_min_duration_statement begins with "duration:" and is not one.
STATEMENT_LINE = re.compile(r"(?s)^(?:statement|execute(?: fetch from)? .*?): (.*)$")
# what narrows the search before ddl_statements() decides: a word every DDL command has
DDL_WORDS = (
    r"(?i)\b(create|alter|drop|grant|revoke|comment|security|import|cluster|repack|refresh|reassign|into)\b"
    r"|\*\*\*\[cut\]"
)
# Lines left out of the reads so that they do not fill the limit: a temporary object or a plain INSERT, and nothing
# after it (no `;` but at the end). A line that the Collector cut is never noise: what is gone may hold anything.
DDL_NOISE = (
    r"(?is)^(statement|execute [^:\n]*): \s*(create\s+(or\s+replace\s+)?((global|local)\s+)?(temp|temporary)\s"
    r"|insert\s+into\s)[^;]*;?\s*$"
)
CUT_SECRETS = "***[cut]"  # the Collector's cut of secrets (packs/postgresql/otelcol.yaml) cut the rest of the text here
PLAIN_NAME = re.compile(r"[A-Za-z0-9_.@-]+")  # a database or user name that may stand in a message
# The first words of the commands for which GetCommandLogLevel returns LOGSTMT_DDL (src/backend/tcop/utility.c,
# REL_19_0; log_statement = ddl in the PostgreSQL 19 documentation, runtime-config-logging). Also from it: SELECT INTO,
# and what EXPLAIN ANALYZE contains. TRUNCATE is LOGSTMT_MOD; VACUUM, ANALYZE, REINDEX and DO are LOGSTMT_ALL.
DDL_COMMANDS = frozenset("create alter drop grant revoke comment security cluster repack reassign".split())
DDL_UNSEEN = (
    "Not visible: DDL inside functions and DO blocks, DDL on a server without the setting, the creation of temporary "
    "tables (ALTER or DROP of one reads like any other), and statements that change data, TRUNCATE among them. "
    "PostgreSQL logs a statement before it runs, so one still running or waiting for a lock is listed already; "
    "one that failed is left out when its ERROR line is stored "
    "(log_min_error_statement), also one refused because its transaction was aborted; a transaction rolled back "
    "later is not detected. A log line longer than 1 MiB may be stored without its text."
)
STATEMENT_CUT = 200  # characters: left(query, 200) of queries-locks.yaml, SUBSTR of the Oracle one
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


# Oracle (service.name oracledb) reads the text alert log (packs/oracledb-dg/otelcol.yaml): no error_severity, but
# severity_text (ERROR or WARN when the entry has an ORA- code, else INFO) and db.response.status_code, the first ORA-
# code of the entry padded to five digits. One record is one entry and can have several lines.
ORACLE_SERVICE = "oracledb"
# services of the packs for which this builder searches no log. host, patroni and cnpg-instance-manager are not listed:
# their instance can be that of a PostgreSQL server (lab/pgha, a host alert), whose log is the one to search
NO_LOG_SOURCE = frozenset({"etcd"})
# the records of packs/pgbouncer/otelcol-log.yaml: warnings, errors and the LOG lines of start and shutdown. Their LOG
# lines are kept as they are stored, and they are no evidence that a PostgreSQL log arrives
PGBOUNCER_SERVICE = "pgbouncer"
PGBOUNCER_KEPT_LOG = 10  # places of the newest lines of a start or a stop among the MAX_LINES
# those lines (packs/pgbouncer/otelcol-log.yaml keeps them); the other LOG lines compete with the warnings
PGBOUNCER_RUN = r"^(process up: |got SIG(INT|TERM|QUIT)|SHUTDOWN |(server|client) connections dropped, exiting)"
NOT_PGBOUNCER = f'-service.name:="{PGBOUNCER_SERVICE}"'
# the records of packs/pgbackrest/otelcol-log.yaml, next to what archive_command (archive-push) writes to
# PostgreSQL's standard error file (lab/slice1/otelcol/config.yaml, file_log/primary-stderr)
PGBACKREST_SERVICE = "pgbackrest"
# The backup that failed is as old as the alert's age limit (26 h by default, and a weekly full is waited for up
# to 30 h): pgBackRest's own entries are searched this far before the first firing, whatever the window is
PGBACKREST_LOOKBACK = 3 * 24 * 3600
# what follows the stanza in the name of a pgBackRest log file (cfgLoadLogFileName, src/config/load.c at 2.60.2);
# a command without a stanza writes all-<command>.log
PGBACKREST_LOG_FILE = (
    "-(?:annotate|archive-get|archive-push|backup|check|expire|info|manifest|repo-[a-z]+|restore|server|server-ping|"
    "stanza-create|stanza-delete|stanza-upgrade|start|stop|verify)(?:-async)?(?:-(?:local|remote)-[0-9]+)?[.]log$"
)
BACKUP_AGE = "pgbackrest_backup_since_last_completion_seconds"
ORACLE_ALERT_LOG = 'service.name:=oracledb scope.name:~"/filelogreceiver$" -event_name:*'
ORACLE_SEVERITIES = ("WARN", "ERROR")
# INFO entries that are kept next to WARN and ERROR, searched anywhere in the entry. The same regex is the LogsQL
# filter (RE2 syntax) and a check in Python. The numbers are the INFO entries of the Oracle lab's alert logs that
# matched, counted on 2026-12-24 in VictoriaLogs (6459 entries of all severities, 2026-12-17T00:01Z to
# 2026-12-24T23:37Z); "none" was not in them. An entry that only records an archived log, a log sequence advance,
# ALTER SYSTEM ARCHIVE LOG or a Media Recovery Log matches none.
ORACLE_DIAGNOSTIC = re.compile(
    "(?m)(?:"
    + "|".join(
        (
            # redo and space: 35, 35 (both also in transport-cut 2026-12-23), 330, 27
            "cannot allocate new log",
            "Checkpoint not complete",
            "long redo log write elapsed times",
            "db_recovery_file_dest_size of [0-9]+ MB is",
            # none; in the lab's archiver-stuck entry of 2026-12-01 (packs/oracledb-dg/log-rules.yml)
            "Cannot allocate log, archival required",
            "All online logs need archiving",
            # protection mode and roles: 192 (also in transport-cut 2026-12-23), 64, 14, 4, 13
            "RT_PMODE:",
            "DBROLE:",
            "Switchover complete",
            "Failover succeeded",
            "Fast-Start Failover",
            # media recovery: 36, 23, 23, 23, 24, 3, and a wait for redo that is not in transit 22
            "Media Recovery (?:Start|Complete|Continuing)",
            "Media Recovery process shutdown",
            "Background Media Recovery cancelled",
            "Recovery process started",
            "Managed Standby Recovery starting",
            "Recovery interrupted",
            r"Media Recovery Waiting for T-[0-9]+\.S-[0-9]+$",
            # redo transport: 46, 34, 1, 3, 1
            "Error [0-9]+ received logging on to the standby",
            "Possible network disconnect",
            "network reconnect",
            "Unable to find connect string",
            "Errors with log",
            # instance start and stop: 28, 14, 14, 19, 19, 14, 1, 3
            "Starting ORACLE instance",
            "Shutting down ORACLE instance",
            "Instance shutdown complete",
            "Instance terminated by",
            "terminating the instance",
            "Shutdown is initiated by",
            "implicit shutdown abort",
            "[Cc]rash recovery",
            # what Oracle marks itself, and a block dump: 6, 2
            r"^(?:\S+\([0-9]+\):)?WARNING:",
            r"Hex dump of \(file [0-9]+, block [0-9]+\)",
        )
    )
    + ")"
)
# Statements the alert log records that change configuration or the state of the database, at the start of any line
# of an entry ("PDB19(3):" prefix for a PDB; "Completed: ..." lines do not match). Entries with such a line in the lab,
# same count and period as above: ALTER SYSTEM SET 208 (also SCOPE=MEMORY, parameter-drift 2026-12-17;
# log_archive_dest_state_2, transport-cut 2026-12-23), ALTER DATABASE 174 and ALTER PLUGGABLE DATABASE 26 (both also
# in lower case), ALTER TABLESPACE 8, CREATE TABLESPACE 2, DROP TABLESPACE 2, FLASHBACK DATABASE 4. None: ALTER SYSTEM
# RESET, CREATE or DROP PLUGGABLE DATABASE, ADMINISTER KEY MANAGEMENT.
ORACLE_CHANGE = re.compile(
    r"(?im)^(?:\S+\([0-9]+\):)?(?:ALTER +SYSTEM +(?:SET|RESET)|ALTER +(?:PLUGGABLE +)?DATABASE|ALTER +TABLESPACE"
    r"|(?:CREATE|DROP) +(?:BIGFILE +)?(?:TABLESPACE|PLUGGABLE +DATABASE)|FLASHBACK +DATABASE"
    r"|ADMINISTER +KEY +MANAGEMENT)\b"
)
ORACLE_CHANGES = "oracle_alert_log"
MAX_ORACLE_ROWS = 1000  # alert log entries with a statement that are fetched
MAX_STATEMENT_LINES = 10
# The alert log does not mark where a statement ends. A line that ends with a semicolon ends it (what the broker and
# ALTER SYSTEM write), and so does a line that is one of these messages. Any other line is kept with the statement: a
# message too much is noise, a clause too few hides what was done. The first two rows are the lines that followed a
# statement in the lab's 442 entries of 8 days (read 2026-12-25); the others are from memory, not seen there.
ORACLE_MESSAGE = re.compile(
    r"^\s*(?:\S+\([0-9]+\):)?\s*(?:Completed: |Starting |Stopping |Shutting down |Maximum wait |Clearing |Archivelog |TMI: |SUPLOG: "
    r"|Offline data file |Pluggable database |Deleted file |Data Guard Broker |[A-Za-z0-9]+ \(PID:"
    r"|Resize operation |Using default |Online log |Read of |Current log# |Errors in |ORA-[0-9])"
)
ORACLE_PID = re.compile(r"\[Process Id: [0-9]+\]")  # of a switchover statement: another one in every run
# Lines ORACLE_CHANGE matches that nobody ran: the standby redo logs a role change advises to add ("Use the following SQL
# commands on the standby database to create standby redo logfiles ...") and a remark on a statement that goes on.
# Seen in the lab, 2026-12-25 (planned-switchover, primary-no-force-logging).
ORACLE_ADVICE = "Use the following SQL commands on the standby database"
ORACLE_ADVISED = re.compile(r"(?i)^(?:\S+\([0-9]+\):)?ALTER +DATABASE +ADD +STANDBY +LOGFILE\b")
ORACLE_REMARK = re.compile(r"^(?:\S+\([0-9]+\):)?ALTER DATABASE FORCE LOGGING command is waiting\b")
ORACLE_COVERAGE = COVERAGE.format("changes of tables, indexes and other objects (DDL)")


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
    """Mask secrets in text that comes from outside the repository; `count` is the number of masked spans. In the
    fields that carry SQL statement text, `tree` also replaces literals and comments (sqlmask.py says which stay).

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
    # forms the rules above do not see: IDENTIFIED BY in every event, the rest in Oracle events. A gap is whitespace or a comment (bounded, possessive).
    GAP = r"(?:\s|/\*(?s:(?:(?!\*/).){0,2000}+)\*/|--[^\n]{0,2000}+\n)"
    # IDENTIFIED BY [VALUES] value, and [WITH|ADD|UPDATE] SECRET value: masked to the end
    IDENTIFIED = re.compile(rf"(?i)\bIDENTIFIED{GAP}++BY(?![\w$#]){GAP}*+(?:VALUES(?![\w$#]){GAP}*+)?")
    ORACLE_SECRET = re.compile(rf"(?i)\b(?:WITH|ADD|UPDATE){GAP}++SECRET(?![\w$#]){GAP}*+")
    # a connect string user/password@target (the user and the target stay). The user does not follow a path character,
    # so /dir/name/x@y is not one; the password is quoted, or runs to the last `@` before a space or quote
    CONNECT = re.compile(
        r"""(?<![\w$#/\\.+-])((?:"[^"\n]{1,128}"|[A-Za-z][\w$#]{0,127})/)"""
        r"""("[^"\n]{0,1024}"|[^\s"'/@][^\s"']{0,1023})(?=@[\w/(\["])"""
    )

    def __init__(self, oracle=False):
        self.count = 0
        self.oracle = oracle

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
        if self.oracle:
            text = self._connect(text)
        text = self._to_end(text, self.IDENTIFIED)
        if self.oracle:
            text = self._to_end(text, self.ORACLE_SECRET)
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

    def _connect(self, text):
        def connect(m):
            if m.group(2) == "***":
                return m.group(0)
            self.count += 1
            return f"{m.group(1)}***"

        return self.CONNECT.sub(connect, text)

    def _to_end(self, text, rule):
        m = rule.search(text)
        if m and text[m.end() :] and not self.MASKED.fullmatch(text[m.end() :]):
            self.count += 1
            text = text[: m.end()] + "***"
        return text

    def literals(self, text, mask):
        """`text` through `mask` (of sqlmask); the mark of a cut text stays at its end."""
        mark = CUT_MARK if text.endswith(CUT_MARK) else ""
        text, n = mask(text[: len(text) - len(mark)], self.oracle)
        self.count += n
        return text + mark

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
            value = self.text(value)
            if ".".join(path) in STATEMENTS:
                return self.literals(value, sqlmask.mask)
            if ".".join(path) in MESSAGES:
                return self.literals(value, sqlmask.mask_message)
            if ".".join(path) == RECORD_MESSAGE:
                return self.literals(value, functools.partial(sqlmask.mask_message, prose=True))
            return value
        if isinstance(value, list):
            return [self.tree(v, path) for v in value]
        if isinstance(value, dict):
            out = {}
            for k, v in value.items():
                if self.has_keyword(k) and v not in ("***", "", None) and self.blank(v) != v:
                    self.count += 1
                    v = self.blank(v)
                else:
                    # the message of a change record is a sentence, not a log line
                    record = k == "message" and path == ("recent_changes",) and value.get("source") == DEPLOYMENT
                    v = self.tree(v, tuple(RECORD_MESSAGE.split(".")) if record else (*path, k))
                out[self.text(k)] = v
            return out
        return value


# the fields that are statement text
STATEMENTS = frozenset({"blocking_sessions.sessions.statement", "wal_writers.entries.statement"})
# the fields that can carry statement text among other text
MESSAGES = frozenset({"logs.lines.message", "recent_changes.message"})
RECORD_MESSAGE = "recent_changes.record_message"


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
        "first_symptom.time",
        "recent_changes.time",
        "recent_changes.first_time",
        "recent_changes_coverage.sources.searched_from",
        "recent_changes_coverage.sources.searched_to",
        "sequences.time",
        "sequences.readings.time",
        "wal_writers.from",
        "wal_writers.until",
        "application.windows",
        "application.services.last_report",
        "application.services.no_request_since",
        "application.services.routes.no_request_since",
        "related_alerts.first_seen",
        "related_alerts.last_seen",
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

    def export(self, selector, start, end):
        """The raw samples of the series of `selector`."""
        out = self._call(
            self.vm,
            "/api/v1/export",
            {"match[]": selector, "start": str(int(start.timestamp())), "end": str(int(end.timestamp()))},
        )
        try:
            return [json.loads(line) for line in out.splitlines() if line.strip()]
        except json.JSONDecodeError as e:
            raise BuildError(f"VictoriaMetrics {self.vm}: export is not JSON lines: {e}") from e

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


def episodes(ep, alertname, instance, at, now, cluster=""):
    """The alerts of `alertname` (on `instance` and of `cluster` when given) that were active at `at`, from the
    Alertmanager notifications stored in VictoriaLogs (fields: lab/scenarios/lib-core.sh window_alerts). The cluster
    is compared per alert: commonLabels has none when a notification holds the alerts of two clusters."""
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
            if cluster and labels.get("obenhub_cluster_name") != cluster:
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
        where = f"{f' on {instance}' if instance else ''}{f' of cluster {cluster}' if cluster else ''}"
        raise NotFound(f"no {alertname} alert{where} firing at {fmt_time(at)}")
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


NO_SERIES = "No metric was queried: {}. The empty list says nothing about the metrics."


def series_statement(step, found, kept):
    """What `series` covers: `found` series were returned, `kept` of them are of this target."""
    listed = f"{found} series were returned, {kept} of them of this target or without a target label"
    if kept > MAX_SERIES:
        listed += f"; only the first {MAX_SERIES} of these are listed"
    return (
        f"Only the rule's expression was queried, once every {step} s of the window. {listed}. Where the expression "
        "returned no value, its condition did not hold, or there was no data or none visible yet: these look the same "
        "here. What happened between two points may not be seen."
    )


def filesystem_note(ep, target, start, end):
    """A note when no filesystem metric of a PostgreSQL target's cluster is stored in the window: a report would
    else list the space left as data to look for, or read its absence as room enough."""
    cluster = target["obenhub.cluster.name"]
    if target["service.name"] != "postgresql" or not cluster:
        return None
    window = max(1, int((end - start).total_seconds()))
    named = f"obenhub.cluster.name={q(cluster)}"
    # pgdata is CloudNativePG's name of the data volume (pkg/specs/volumes.go at v1.31.0); the other volumes of a
    # pod (scratch space, shared memory) say nothing of it
    expr = (
        f"count(last_over_time(system.filesystem.usage{{{named}}}[{window}s])) or "
        f'count(last_over_time(k8s.volume.available{{{named}, k8s.volume.name="pgdata"}}[{window}s]))'
    )
    if ep.query_range(expr, end, end, 60):
        return None
    return (
        f"No filesystem metric (system.filesystem.usage) and no kubelet metric of a data volume (k8s.volume.available "
        f"of the volume pgdata) with obenhub.cluster.name {cluster} is stored for the window (host metrics need not "
        "carry that name). That neither is stored does not mean that there is room."
    )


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
    return out, truncated, series_statement(step, len(result), len(keep))


# ---- logs -----------------------------------------------------------------------------------------------------


def target_filter(target):
    parts = []
    if target["service.instance.id"]:
        parts.append(f"service.instance.id:={q(target['service.instance.id'])}")
    if target["obenhub.cluster.name"]:
        parts.append(f"obenhub.cluster.name:={q(target['obenhub.cluster.name'])}")
    return " ".join(parts)


def is_oracle(target):
    return target["service.name"] == ORACLE_SERVICE


def counts(rows, field):
    return {(r.get(field) or "none"): int(r["n"]) for r in rows}


def logs_coverage(ep, target, first_firing, end):
    """(reports, statement) of the log search: an empty list says something only while the target's log arrives."""
    tf = target_filter(target)
    since = first_firing - dt.timedelta(seconds=LOGGED_BEFORE)
    oracle = is_oracle(target)
    kind = "Oracle alert log" if oracle else "PostgreSQL server log"
    only = ORACLE_ALERT_LOG if oracle else f"{NOT_PGBOUNCER} error_severity:*"
    query = f"_time:[{fmt_time(since)}, {fmt_time(end)}] {tf} {only} | stats max(_time) v"
    if oracle:
        query = query.replace("| stats", "| stats by (service.instance.id)")
    last = max((r["v"] for r in ep.vl_rows(query) if r.get("v")), default=None)
    if last:
        return True, (
            f"The {kind} of this target was searched; only the entries an alert can need are listed. Its last line "
            f"here was at {fmt_time(parse_time(last))}: what was logged after that may be missing."
        )
    return False, (
        f"No {kind} line of this target is stored from {fmt_time(since)} to {fmt_time(end)}: it is not known that "
        "its errors would be seen (an idle server also reads so). An empty list does not mean that nothing was logged."
    )


def pgbackrest_sources(target, stanzas):
    """The LogsQL filters of the two sources of a pgBackRest target's logs: pgBackRest's own files (those of the
    alert's stanzas and those whose name gives no stanza), and what archive_command wrote to the standard error of the
    cluster's servers (None when the alert names no cluster)."""
    instance, cluster = target["service.instance.id"], target["obenhub.cluster.name"]
    own = f"service.name:={q(PGBACKREST_SERVICE)}"
    if instance:
        own += f" service.instance.id:={q(instance)}"
    if stanzas:
        theirs = q(f"^(?:{'|'.join(map(re.escape, stanzas))}){PGBACKREST_LOG_FILE}")
        named_one, nobody = q(f"^.+{PGBACKREST_LOG_FILE}"), q(f"^all{PGBACKREST_LOG_FILE}")
        own += f" (log.file.name:~{theirs} or !log.file.name:~{named_one} or log.file.name:~{nobody})"
    if not cluster:
        return own, None
    named = f"obenhub.cluster.name:={q(cluster)}"
    return f"{named} {own}", f"{named} backend_type:=archive_command"


def source_statement(ep, what, scope, rows, lo, end):
    """What one source of the pgBackRest search says. A search is claimed only where something shows that the source
    is collected: an entry found, or one stored in the 7 days of logs before the window's end."""
    searched = f"searched from {fmt_time(lo)} to {fmt_time(end)}"
    if rows:
        newest = max(parse_time(r["_time"]) for r in rows)
        return True, f"{what}: {searched}; the newest entry found is of {fmt_time(newest)}."
    last = last_received(ep, f"{scope} error_severity:*", end)
    if last:
        return True, (
            f"{what}: {searched}, no entry is stored in that time; one of {fmt_time(last)} is stored, so it has been "
            "collected."
        )
    return False, (
        f"{what}: no entry of it is stored in the 7 days before {fmt_time(end)}: it is not known whether it is "
        "collected, and nothing is known from it here."
    )


def last_completed(series, stanzas):
    """The time of the last completed backup of each stanza, where the event's series hold the age of it (the
    stale-backup rule's expression); a sentence each, or nothing."""
    newest = {}
    for s in series:
        stanza = s["labels"].get("stanza")
        if s["labels"].get("__name__") == BACKUP_AGE and s["values"] and (not stanzas or stanza in stanzas):
            at, age = s["values"][-1]
            newest[stanza] = max(newest.get(stanza, 0), int(float(at) - float(age)))
    return "".join(
        f" The last completed backup of stanza {stanza} was at about {fmt_time(dt.datetime.fromtimestamp(at, dt.UTC))}."
        for stanza, at in sorted(newest.items(), key=str)
    )


def build_pgbackrest_logs(ep, target, stanzas, series, first_firing, start, end, cuts):
    """The WARN and ERROR entries of a pgBackRest target: its own files since PGBACKREST_LOOKBACK, archive_command
    in the window, newest first. The newest ERROR of a backup and the newest WARNING of pgBackRest have a place each;
    archive_command, which repeats once a second while the repository is away, has at most half of the places when
    pgBackRest has entries to fill the rest."""
    own, archive = pgbackrest_sources(target, stanzas)
    since = first_firing - dt.timedelta(seconds=PGBACKREST_LOOKBACK)
    severity = f"error_severity:in({', '.join(SEVERITIES)})"
    fields = " | fields _time, error_severity, _msg, service.instance.id, host.name, log.file.name"
    own_base = f"_time:[{fmt_time(since)}, {fmt_time(end)}] {own}"

    def read(base, limit):
        return ep.vl_rows(f"{base} | sort by (_time desc){fields}", limit=limit)

    backup = read(f'{own_base} error_severity:=ERROR log.file.name:~"-backup[.]log$"', 1)
    errors = read(f"{own_base} error_severity:in(ERROR, FATAL, PANIC)", MAX_LINES + 1)
    warnings = read(f"{own_base} error_severity:=WARNING", MAX_LINES + 1)
    kept = backup + warnings[:1]
    rest = [r for r in errors + warnings if r not in kept]
    owned = kept + sorted(rest, key=lambda r: parse_time(r["_time"]), reverse=True)
    clauses, archived = [f"({own_base})"], []
    if archive:
        archive_base = f"_time:[{fmt_time(start)}, {fmt_time(end)}] {archive}"
        clauses.append(f"({archive_base})")
        archived = read(f"{archive_base} {severity}", MAX_LINES + 1)
    taken = owned[: MAX_LINES - min(len(archived), MAX_LINES // 2)]
    taken += archived[: MAX_LINES - len(taken)]
    taken.sort(key=lambda r: parse_time(r["_time"]), reverse=True)

    base = f"({' or '.join(clauses)}) {severity}"
    by_sev = ep.vl_rows(f"{base} | stats by (error_severity) count() n")
    by_state = ep.vl_rows(f"{base} | stats by (state_code) count() n")
    what = "pgBackRest's own log files"
    if stanzas:
        what += f" of stanza {', '.join(stanzas)} (and those whose name gives no stanza)"
    reports, said = source_statement(ep, what, own, owned, since, end)
    statements = [
        said + (f" Entries before {fmt_time(since)} are not listed." if reports else ""),
        "A backup that succeeds without a warning leaves no entry here, so an older ERROR may be resolved since."
        + last_completed(series, stanzas),
    ]
    theirs = re.compile(f"(?:{'|'.join(map(re.escape, stanzas))}){PGBACKREST_LOG_FILE}")
    unmatched = {id(r) for r in owned if stanzas and not theirs.match(r.get("log.file.name", ""))}
    if archive:
        statements.append(
            source_statement(ep, "archive_command in the PostgreSQL servers", archive, archived, start, end)[1]
        )
    else:
        statements.append("archive_command was not searched: the alert names no cluster.")
    return {
        "query": f"{base} | sort by (_time desc)",
        "lines": [
            {
                "time": fmt_precise(parse_time(r["_time"])),
                "severity": r.get("error_severity") or None,
                "state_code": None,
                "message": cut_text(r.get("_msg", ""), cuts),
                "instance": r.get("service.instance.id") or None,
                **({"host": r["host.name"]} if r.get("host.name") else {}),
                **({"file": r["log.file.name"]} if r.get("log.file.name") else {}),
                **({"stanza_unmatched": True} if id(r) in unmatched else {}),
            }
            for r in taken
        ],
        "counts": {"error_severity": counts(by_sev, "error_severity"), "state_code": counts(by_state, "state_code")},
        "truncated": len(owned) + len(archived) > len(taken),
        "reports": reports,
        "statement": "Only WARN and ERROR entries of these sources are collected. " + " ".join(statements),
    }


def build_logs(ep, target, first_firing, start, end, cuts):
    """PostgreSQL log records by error_severity; for Oracle the alert log by severity_text, with the first ORA- code
    as state_code. The counts keep the key error_severity for both."""
    empty = {"query": None, "lines": [], "counts": {"error_severity": {}, "state_code": {}}, "truncated": False}
    tf = target_filter(target)
    if not tf:
        note = "the alert carries no service.instance.id or obenhub.cluster.name: no log query"
        return {**empty, "reports": False, "statement": f"Nothing was searched: {note}."}, note
    service = target["service.name"]
    if service in NO_LOG_SOURCE:
        statement = (
            f"This builder searches no log for service {service}. An empty list does not mean that nothing was logged."
        )
        return {**empty, "reports": False, "statement": statement}, None
    if is_oracle(target):
        severity, state, diagnostic, info = "severity_text", "db.response.status_code", ORACLE_DIAGNOSTIC, "INFO"
        keep = f"(severity_text:in({', '.join(ORACLE_SEVERITIES)}) or _msg:~{q(diagnostic.pattern)})"
        keep = f"{ORACLE_ALERT_LOG} {keep}"
    elif service == PGBOUNCER_SERVICE:
        severity, state, diagnostic, info = "error_severity", "state_code", re.compile(""), "LOG"
        keep = f"service.name:={q(service)} error_severity:in(LOG, {', '.join(SEVERITIES)})"
    else:
        severity, state, diagnostic, info = "error_severity", "state_code", DIAGNOSTIC_LOG, "LOG"
        keep = f"(error_severity:in({', '.join(SEVERITIES)}) or (error_severity:=LOG _msg:~{q(diagnostic.pattern)}))"
        # a cluster's PgBouncer is no PostgreSQL server
        if not target["service.instance.id"]:
            keep += f" {NOT_PGBOUNCER}"
    base = f"_time:[{fmt_time(start)}, {fmt_time(end)}] {tf} {keep}"
    query = f"{base} | sort by (_time desc)"
    oracle = is_oracle(target)
    fields = f" | fields _time, {severity}, {state}, _msg" + (", service.instance.id" if oracle else "")
    rows = ep.vl_rows(query + fields, limit=MAX_LINES + 1)
    truncated = len(rows) > MAX_LINES
    if truncated and oracle:
        # repeated INFO entries must not push a WARN or ERROR entry out: those come first, INFO fills the rest
        errors = f"{base} severity_text:in({', '.join(ORACLE_SEVERITIES)}) | sort by (_time desc)"
        first = ep.vl_rows(errors + fields, limit=MAX_LINES)
        rest = [r for r in rows if r.get(severity) == info][: MAX_LINES - len(first)]
        rows = sorted(first + rest, key=lambda r: parse_time(r["_time"]), reverse=True)
    if truncated and service == PGBOUNCER_SERVICE:
        # later warnings must not push out the line that says why it stopped or started
        told = f"{base} error_severity:=LOG _msg:~{q(PGBOUNCER_RUN)} | sort by (_time desc)"
        first = ep.vl_rows(told + fields, limit=PGBOUNCER_KEPT_LOG)
        rest = [r for r in rows if r not in first][: MAX_LINES - len(first)]
        rows = sorted(first + rest, key=lambda r: parse_time(r["_time"]), reverse=True)
    lines = [
        {
            "time": fmt_precise(parse_time(r["_time"])),
            "severity": r.get(severity) or None,
            "state_code": r.get(state) or None,
            "message": cut_text(r.get("_msg", ""), cuts),
            **({"instance": r.get("service.instance.id") or None} if oracle else {}),
        }
        for r in rows[:MAX_LINES]
        if r.get(severity) != info or diagnostic.search(r.get("_msg", ""))
    ]
    by_sev = ep.vl_rows(f"{base} | stats by ({severity}) count() n")
    by_state = ep.vl_rows(f"{base} | stats by ({state}) count() n")
    logs = {
        "query": query,
        "lines": lines,
        "counts": {"error_severity": counts(by_sev, severity), "state_code": counts(by_state, state)},
        "truncated": truncated,
    }
    if service == PGBOUNCER_SERVICE:
        scope = f"{tf} service.name:={q(service)}"
        logs["reports"], said = source_statement(ep, "PgBouncer's own log", scope, rows, start, end)
        logs["statement"] = (
            f"{said} Only warnings, errors and the lines of start and shutdown are collected, so a quiet PgBouncer "
            "stores nothing; a SIGKILL or an out-of-memory kill leaves no line."
        )
    else:
        logs["reports"], logs["statement"] = logs_coverage(ep, target, first_firing, end)
    return logs, None


def oracle_statements(text):
    """The statements of one alert log entry, each with the lines that continue it. An entry in which the redaction
    finds a secret stays whole: it masks to the end of the text, which a part of it could escape."""
    lines, found = text.splitlines(), []
    for n, line in enumerate(lines):
        if not ORACLE_CHANGE.search(line) or ORACLE_REMARK.search(line):
            continue
        if ORACLE_ADVICE in text and ORACLE_ADVISED.search(line):
            continue
        statement = [line.strip()]
        for more in lines[n + 1 :]:
            if statement[-1].rstrip().endswith(";") or ORACLE_CHANGE.search(more) or ORACLE_MESSAGE.search(more):
                break
            statement.append(more)
        found.append("\n".join(statement))
    return [text] if found and Redactor(oracle=True).text(text) != text else found


def first_lines(statement):
    lines = statement.split("\n")
    return "\n".join(lines[:MAX_STATEMENT_LINES] + ["…[cut]"] * (len(lines) > MAX_STATEMENT_LINES))


def oracle_changes(rows, first_firing, room, cuts):
    """(entries, truncated) from alert log rows, newest first, at most `room` entries. The same statement in the same
    alert log is one entry with the number of its `occurrences`, the time of the last one and, of the first one that was
    read, `first_time`, separately up to the first firing and after it. When there are more, the newest half of `room` up to the first firing stays, then come the
    other statements up to it, those that occurred least often first (the broker repeats its own at every role change)
    and the newer of two, and last the ones after it, which cannot be the cause."""
    seen = {}
    for r in rows:
        at = parse_time(r["_time"])
        instance = r.get("service.instance.id") or None
        for text in oracle_statements(r.get("_msg", "")):
            # rows come newest first: the first one seen has the time
            key = (instance, ORACLE_PID.sub("", text), at <= first_firing)
            item = seen.setdefault(key, {"at": at, "before": key[2], "instance": instance, "text": text, "n": 0})
            item["n"] += 1
            item["first"] = at
    found = sorted(seen.values(), key=lambda f: f["at"], reverse=True)
    near = [f for f in found if f["before"]][: room // 2]
    rest = [f for f in found if not any(f is n for n in near)]
    rest.sort(key=lambda f: (not f["before"], f["n"], abs(f["at"] - first_firing)))
    entries = [
        {
            "time": fmt_precise(f["at"]),
            "source": ORACLE_CHANGES,
            "message": cut_text(first_lines(f["text"]), cuts),
            **dict.fromkeys(CHANGE_FIELDS),
            "instance": f["instance"],
            "occurrences": f["n"],
            **({"first_time": fmt_precise(f["first"])} if f["n"] > 1 else {}),
        }
        for f in sorted(near + rest[: room - len(near)], key=lambda f: f["at"], reverse=True)
    ]
    return entries, len(found) > room


def build_changes(ep, target, first_firing, since, end, cuts, others=0):
    """(entries, truncated) of the configuration changes in the log. PostgreSQL: of the alert's instance. Oracle: of
    every database of the cluster, because an alert of a standby often has its cause in a statement on the primary;
    the list leaves room for the `others`, the change records, as merge_changes shares it."""
    oracle = is_oracle(target)
    tf = cluster_filter(target) if oracle else target_filter(target)
    if not tf:
        return [], False
    pattern, source = (ORACLE_CHANGE, ORACLE_CHANGES) if oracle else (CHANGE, CONFIGURATION)
    if oracle:
        tf = f"{tf} {ORACLE_ALERT_LOG}"
    query = f"_time:[{fmt_time(since)}, {fmt_time(end)}] {tf} _msg:~{q(pattern.pattern)} | sort by (_time desc)"
    if oracle:
        rows = ep.vl_rows(query + " | fields _time, _msg, service.instance.id", limit=MAX_ORACLE_ROWS + 1)
        room = max(MAX_CHANGES // 2, MAX_CHANGES - others)
        changes, cut = oracle_changes(rows[:MAX_ORACLE_ROWS], first_firing, room, cuts)
        return changes, cut or len(rows) > MAX_ORACLE_ROWS
    rows = ep.vl_rows(query + " | fields _time, _msg", limit=MAX_CHANGES + 1)
    changes = [
        {
            "time": fmt_precise(parse_time(r["_time"])),
            "source": source,
            "message": cut_text(r["_msg"], cuts),
            **dict.fromkeys(CHANGE_FIELDS),
        }
        for r in rows
        if pattern.search(r.get("_msg", ""))
    ]
    return changes[:MAX_CHANGES], len(changes) > MAX_CHANGES


# the words that can stand between a command and the name of its object
BEFORE_NAME = frozenset(
    "or replace global local unlogged foreign materialized recursive table view index sequence function procedure "
    "routine type domain aggregate unique concurrently if not exists only on column".split()
)


def ddl_kind(words):
    """ "ddl" for a statement that log_statement = ddl logs, "temp" when it creates or names a temporary object,
    None otherwise. `words`: the lower-case words and punctuation of one statement, without what parentheses hold."""
    if words[:1] == ["explain"]:
        # EXPLAIN [ANALYZE] [VERBOSE] | EXPLAIN (options): only ANALYZE runs the statement; the last value counts
        rest, analyze = words[1:], False
        if rest[:1] == ["("] and ")" in rest:
            close = rest.index(")")
            option = []
            for w in [*rest[1:close], ","]:
                if w != ",":
                    option.append(w)
                    continue
                if option[:1] in (["analyze"], ["analyse"]):
                    analyze = option[1:2] not in (["false"], ["off"], ["0"])
                option = []
            rest = rest[close + 1 :]
        while rest and rest[0] in ("analyze", "analyse", "verbose"):
            analyze = analyze or rest[0] != "verbose"
            rest = rest[1:]
        return ddl_kind(rest) if analyze else None
    if not words:
        return None
    into = (
        next((i for i, w in enumerate(words) if w == "into" and words[i - 1] not in ("insert", "merge")), None)
        if words[0] in ("select", "with")
        else None
    )
    if not (
        words[0] in DDL_COMMANDS
        or words[:2] == ["refresh", "materialized"]
        or words[:2] == ["import", "foreign"]
        or into
    ):
        return None
    after = words[into + 1 :] if into else words[1:]
    if into or words[0] == "create":
        while after[:1] in (["or"], ["replace"], ["global"], ["local"]):
            after = after[1:]
        if after[:1] in (["temp"], ["temporary"]):
            return "temp"
    return "temp" if temp_target(words, into) else "ddl"


def temp_target(words, into):
    """Whether what the command creates, alters or drops is in pg_temp and it names no other object there. In doubt
    no: a temporary object listed is one entry too many, a permanent one left out is a change that is lost."""
    i = into + 1 if into else 1
    if words[0] == "create" and "index" in words[1:3] and "on" in words:
        i = words.index("on") + 1
    while i < len(words) and words[i] in BEFORE_NAME:
        i += 1
    if words[i : i + 2] != ["pg_temp", "."]:
        return False
    rest = set(words[i + 3 :])
    if words[0] == "drop":
        return rest <= {"()", "cascade", "restrict"}
    if words[0] == "alter":  # what moves it away or ties it to another object
        return not rest & {"schema", "attach", "detach", "inherit", "references"}
    return True


def ddl_statements(query):
    """(the kinds of ddl_kind() in `query`, whether a failure can leave a part of it applied). A query string
    of the simple protocol can hold several statements and is logged whole when any of them is DDL."""
    statements = sqlmask.words(query)
    kinds = {ddl_kind(s) for s in statements} - {None}
    partly = any(
        s[:1] in (["commit"], ["end"])
        or "concurrently" in s
        # CLUSTER and REPACK of every table commit one table at a time
        or (s[0] in ("cluster", "repack") and set(s[1:]) <= {"()", "verbose", "analyze", "using", "index"})
        for s in statements
    )
    return kinds, partly


def plain_name(value):
    """A database or user name as the message may carry it: any other one could hold what the masks must see."""
    return value if PLAIN_NAME.fullmatch(value) else "(name withheld)"


def build_ddl(ep, target, first_firing, since, end, cuts, now):
    """(entries, truncated, seen, gaps) of the DDL that the servers of the cluster logged (log_statement), those up
    to the first firing first. `seen`: {instance: time of its newest DDL line}. `gaps`: what is known to be missing
    or unsure, as sentences for the coverage. A statement is logged before it runs: an ERROR line of the same session
    with the same query string says that the newest such line before it failed. Such an entry is left out; one that
    may be partly applied, or whose text the Collector cut before a secret, is kept. The same message again (a job that
    runs it every hour) is one entry with the time of the last one, its `occurrences` and the `first_time`, separately
    up to the first firing and after it: repeats must not push out the one statement that matters. When a read hit
    its limit, both speak of the lines read."""
    tf = cluster_filter(target)
    if not tf:
        return [], False, {}, []
    rows, limited = [], False
    # two reads, so that what was logged after the first firing cannot push out what was logged before it
    for lo, hi in ((since, first_firing), (first_firing, end)):
        part = ep.vl_rows(
            f"_time:[{fmt_precise(lo)}, {fmt_precise(hi)}] {tf} error_severity:=LOG "
            f"_msg:~{q('^(statement: |execute )')} _msg:~{q(DDL_WORDS)} "
            f"(-_msg:~{q(DDL_NOISE)} or _msg:~{q(re.escape(CUT_SECRETS))}) | sort by (_time desc) "
            "| fields _time, _msg, service.instance.id, user, dbname, session_id, line_num",
            limit=MAX_CHANGE_ROWS + 1,
        )
        limited = limited or len(part) > MAX_CHANGE_ROWS
        rows += part[:MAX_CHANGE_ROWS]
    found, seen = {}, {}
    for r in rows:
        message = r.get("_msg", "")
        m, masked = STATEMENT_LINE.match(message), CUT_SECRETS in message
        if not m and not masked:
            continue
        # a cut line without a recognisable statement is shown as it is
        query, label = (m.group(1), "statement") if m else (message, "line")
        kinds, partly = ddl_statements(query)
        if not kinds and not masked:
            continue
        instance = r.get("service.instance.id", "")
        seen[instance] = max(seen.get(instance, ""), r["_time"])
        if "ddl" in kinds or masked:  # a temporary table alone shows the setting, and is no change
            line = int(r.get("line_num") or 0)
            found[(instance, r.get("session_id", ""), line)] = (r, query, partly, masked, label)
    failed = {}
    sessions = sorted({session for _, session, _ in found if session})
    if sessions:
        errors = ep.vl_rows(
            f"_time:[{fmt_time(since)}, {fmt_time(ceil_second(now))}] {tf} error_severity:in(ERROR, FATAL, PANIC) "
            f"session_id:in({', '.join(q(s) for s in sessions)}) statement:* "
            "| fields statement, session_id, line_num, state_code, service.instance.id"
        )
        for e in errors:
            line = int(e.get("line_num") or 0)
            earlier = [
                key
                for key, (_, query, _, _, _) in found.items()
                if key[:2] == (e.get("service.instance.id", ""), e.get("session_id", ""))
                and key[2] < line
                and query == e.get("statement")
            ]
            if not earlier:
                continue
            latest, code = max(earlier, key=lambda k: k[2]), e.get("state_code", "")
            # 25P02 (the transaction was aborted already): the simple protocol logs the statement and refuses it on the
            # next line. The extended one refuses at parse and logs none; the error that aborted the transaction then
            # stands between an earlier success and this line, and says nothing about that success
            if code != "25P02" or latest[2] == line - 1:
                failed[latest] = code
    entries, unsure = [], False
    for key, (r, query, partly, masked, label) in found.items():
        note = ""
        if masked:
            unsure = True
            note = " [cut by the Collector: the part that is gone may hold DDL, and whether it failed is not known]"
        elif key in failed:
            if not partly or failed[key] == "25P02":  # refused whole: nothing of it ran
                continue
            note = f" [ended in ERROR {failed[key]}: what it had committed before may remain]"
        when = parse_time(r["_time"])
        user = r.get("user", "")
        # names without quotes and without a colon after them: the redactor would take "app-password" or
        # "app_password": for a key and blank the rest
        message = (
            f"on {key[0]}, database {plain_name(r.get('dbname', ''))}, user {plain_name(user)}{note}, {label}: {query}"
        )
        entries.append(
            (
                when > first_firing,
                -when.timestamp(),
                # the names that plain_name() withholds, the text before cut_text(), and for a line that the Collector cut
                # the line itself: what is gone can differ
                (r.get("dbname"), user, message, key if masked else None),
                {
                    "time": fmt_precise(when),
                    "source": DDL,
                    "message": message,
                    **dict.fromkeys(CHANGE_FIELDS),
                    "author": (user if PLAIN_NAME.fullmatch(user) else "(name withheld)") if user else None,
                },
            )
        )
    kept, count = {}, collections.Counter()
    for after, _, text, e in sorted(entries, key=lambda v: v[:2]):  # newest first on each side
        same = (after, text)
        count[same] += 1
        if count[same] == 1:
            kept[same] = e | {"message": cut_text(e["message"], cuts)}
        else:
            kept[same] |= {"occurrences": count[same], "first_time": e["time"]}
    entries = list(kept.values())
    gaps = []
    if limited:
        gaps.append(
            f"A read of the log hit its limit of {MAX_CHANGE_ROWS} lines: DDL may be missing, and a statement may have run more often than its occurrences say."
        )
    if unsure:
        gaps.append("The Collector cut a statement short: what followed in it is not visible.")
    return entries[:MAX_CHANGES], bool(gaps) or len(entries) > MAX_CHANGES, seen, gaps


def ddl_coverage(seen, since, end, gaps=()):
    """(reports, statement) of the DDL log. log_statement is not collected, so only a DDL line in the searched period
    shows that the setting was on; `seen` as build_ddl returns it."""
    what = "DDL statements that the servers of this cluster logged (log_statement = ddl or more). "
    missing = "".join(f"{gap} " for gap in gaps)
    if seen:
        last = ", ".join(f"{name} at {fmt_time(parse_time(t))}" for name, t in sorted(seen.items()))
        return True, (
            f"{what}The last DDL line: {last}. Whether the setting stayed on since then, and whether other servers of "
            f"the cluster have it, is not known. {missing}{DDL_UNSEEN}"
        )
    searched = fmt_time(since)
    if gaps:
        return False, f"{what}It is not known whether log_statement is on. {missing}{DDL_UNSEEN}"
    return False, (
        f"{what}No DDL line of the cluster is stored from {searched} to {fmt_time(end)}: it is not known whether "
        f"log_statement is on, so DDL may NOT be visible here. An empty list does not mean nothing changed. {DDL_UNSEEN}"
    )


def cluster_filter(target):
    """The whole cluster (an alert on PgBouncer or a standby must see it too); the instance when there is none."""
    if target["obenhub.cluster.name"]:
        return f"obenhub.cluster.name:={q(target['obenhub.cluster.name'])}"
    if target["service.instance.id"]:
        return f"service.instance.id:={q(target['service.instance.id'])}"
    return ""


def last_received(ep, filters, end):
    """The time of the newest record `filters` selects in the 7 days of logs before the window's end, or None."""
    lo = end - dt.timedelta(seconds=LOOKBACK)
    rows = ep.vl_rows(f"_time:[{fmt_time(lo)}, {fmt_time(end)}] {filters} | stats max(_time) v")
    value = rows[0].get("v") if rows else None
    return parse_time(value) if value else None


def applied_time(text):
    """ISO 8601 with an offset or Z (also a space for T, fractions, +hh); None when it is not that."""
    try:
        t = dt.datetime.fromisoformat(text.strip())
    except ValueError:
        return None
    return t.astimezone(dt.UTC) if t.tzinfo else None


def build_deployments(ep, target, since, end, cuts, notes, now):
    """(entries, truncated): the change records (agent/README.md) applied from `since`, the start of the search,
    to the window's end, newest first. A record's _time is the time it was collected, at or after applied_at and
    possibly long after it (a source sends a period again at every poll); the same change sent again is one entry."""
    tf = cluster_filter(target)
    if not tf:
        return [], False
    lo, hi = since, end
    fields = ["_msg", "deployment.id", APPLIED, *(f"obenhub.change.{f}" for f in CHANGE_FIELDS)]
    # collected after applied (5 minutes of clock difference allowed); applied_at is compared here, not in LogsQL,
    # because its text can differ in offset and form
    query = (
        f"_time:[{fmt_time(lo - dt.timedelta(minutes=5))}, {fmt_time(ceil_second(now))}] {tf} {APPLIED}:* "
        f"| stats by ({', '.join(fields)}) max(_time) collected | sort by ({APPLIED} desc) | limit {MAX_CHANGE_ROWS}"
    )
    rows = ep.vl_rows(query)
    limited = len(rows) >= MAX_CHANGE_ROWS
    if limited:
        notes.append(f"only {MAX_CHANGE_ROWS} change records were read: changes may be missing")
    found, unreadable = {}, set()
    for r in rows:
        key = tuple(r.get(f, "") for f in fields)
        applied = applied_time(r.get(APPLIED, ""))
        if applied is None:
            unreadable.add(key)
            continue
        if lo <= applied <= hi:
            # one entry per change: the key leaves out the text of applied_at and the previous version, which a source
            # may send later than the record or correct after a late commit; the record collected last decides
            same = (applied, *(r.get(f, "") for f in fields if f not in (APPLIED, PREVIOUS)))
            collected = parse_time(r["collected"])
            if same not in found or collected > found[same][2]:
                found[same] = (applied, r, collected)
    if unreadable:
        notes.append(f"{len(unreadable)} change record(s) without a readable {APPLIED} are left out")
    entries = [
        {
            "time": fmt_precise(applied),
            "source": DEPLOYMENT,
            "message": cut_text(r.get("_msg", ""), cuts),
            **{
                f: cut_text(r[f"obenhub.change.{f}"], cuts) if r.get(f"obenhub.change.{f}") else None
                for f in CHANGE_FIELDS
            },
        }
        for applied, r, _ in sorted(found.values(), key=lambda v: v[0], reverse=True)
    ]
    return entries[:MAX_CHANGES], limited or len(entries) > MAX_CHANGES


def merge_changes(*sources):
    """One list, newest first, of at most MAX_CHANGES. The places go to the sources in turn, one entry each in the
    order of the source's list, so a burst of one leaves every other its share."""
    taken, free = [0] * len(sources), MAX_CHANGES
    while free and any(n < len(s) for n, s in zip(taken, sources, strict=True)):
        for i, source in enumerate(sources):
            if free and taken[i] < len(source):
                taken[i] += 1
                free -= 1
    kept = [c for n, s in zip(taken, sources, strict=True) for c in s[:n]]
    return sorted(kept, key=lambda c: c["time"], reverse=True), sum(map(len, sources)) > MAX_CHANGES


def incompleteness(ep, cf, beat, searched_from):
    """What is missing from the change records by the newest heartbeat; "" when nothing. The records of its own read
    share its _time, so its count is compared with those: a record of another read cannot stand in for a lost one."""
    start = applied_time(beat.get("obenhub.change.period_start", ""))
    count = beat.get("obenhub.change.period_count", "")
    if start is None or not count.isdigit():
        return " The heartbeat does not say how many changes its period has: the list may be incomplete."
    if beat.get("obenhub.change.period_truncated") == "true":
        return (
            f" The source had {count} changes since {fmt_time(start)} and its row limit cut them: the list is "
            "NOT complete."
        )
    rows = ep.vl_rows(f"_time:[{beat['_time']}, {beat['_time']}] {cf} {APPLIED}:* | stats count() n")
    stored = int(rows[0]["n"]) if rows else 0
    if int(count) > stored:
        return (
            f" The source saw {count} changes since {fmt_time(start)} and only {stored} of them were stored with that "
            "heartbeat: the list is NOT complete."
        )
    if start > searched_from:
        return (
            f" That read went back to {fmt_time(start)} only: whether every change before that was collected was not "
            "checked, and the list may be incomplete."
        )
    return ""


def deployment_coverage(ep, cf, first_firing, searched_from, end):
    """(reports, statement, incomplete) of the change records, judged by what was stored up to the window's end. Only
    a heartbeat near the alert shows that the source was working: records alone do not. `incomplete` sets
    recent_changes_truncated, so that a reader of the flags alone is not misled."""
    empty = "An empty list does not mean nothing changed."
    heard_since = first_firing - dt.timedelta(seconds=HEARTBEAT_BEFORE)
    query = f"_time:[{fmt_time(heard_since)}, {fmt_time(end)}] {cf} {HEARTBEAT}:* | sort by (_time desc)"
    beats = ep.vl_rows(query, limit=1)
    if beats:
        missing = incompleteness(ep, cf, beats[0], searched_from)
        statement = (
            "Application deployments that the team's change log recorded for this cluster. The change log was last "
            f"read at {fmt_time(parse_time(beats[0]['_time']))} (heartbeat): changes recorded after that may be "
            "missing, and a deployment the change log does not record is not visible."
            f"{missing}"
        )
        return True, statement, bool(missing)
    beat = last_received(ep, f"{cf} {HEARTBEAT}:*", end)
    record = last_received(ep, f"{cf} {APPLIED}:*", end)
    if beat:
        last = f"; the last change record at {fmt_time(record)}" if record else ""
        return (
            False,
            (
                f"The change log of this cluster was last read at {fmt_time(beat)} (heartbeat){last}. Deployments since "
                f"then are NOT visible here. {empty}"
            ),
            False,
        )
    if record:
        return (
            False,
            (
                f"Change records of this cluster exist, the last received at {fmt_time(record)}, but no heartbeat: it is "
                f"not known whether the source was working. Deployments since then may not be visible. {empty}"
            ),
            False,
        )
    return (
        False,
        (
            "No change record or heartbeat of this cluster was ever received in the 7 days of logs before the window's "
            f"end: application deployments are NOT visible here. {empty}"
        ),
        False,
    )


def configuration_coverage(ep, tf, first_firing, searched_from, end):
    """(reports, statement) of the configuration changes: they are seen only while the target's log arrives."""
    since = max(first_firing - dt.timedelta(seconds=LOGGED_BEFORE), searched_from)
    query = f"_time:[{fmt_time(since)}, {fmt_time(end)}] {tf} {NOT_PGBOUNCER} error_severity:* | stats max(_time) v"
    rows = ep.vl_rows(query)
    last = rows[0].get("v") if rows else None
    if last:
        return True, (
            "PostgreSQL configuration reloads and parameter changes that this target logged. Its last log line here "
            f"was at {fmt_time(parse_time(last))}: a change logged after that may be missing."
        )
    return False, (
        f"No PostgreSQL log line of this target is stored from {fmt_time(since)} to {fmt_time(end)}: it is not known "
        "that configuration changes would be seen, so they may NOT be visible here (an idle server also reads so). "
        "An empty list does not mean nothing changed."
    )


def oracle_coverage(ep, cf, instance, first_firing, searched_from, end):
    """(reports, statement) of the alert log: its statements are seen only while the log arrives."""
    since = max(first_firing - dt.timedelta(seconds=LOGGED_BEFORE), searched_from)
    query = (
        f"_time:[{fmt_time(since)}, {fmt_time(end)}] {cf} {ORACLE_ALERT_LOG} "
        "| stats by (service.instance.id) max(_time) v"
    )
    last = {r.get("service.instance.id", ""): r["v"] for r in ep.vl_rows(query) if r.get("v")}
    what = (
        "Statements that the Oracle alert logs of this cluster's databases recorded (ALTER SYSTEM SET or RESET, "
        "ALTER, CREATE or DROP of a database, pluggable database or tablespace, FLASHBACK DATABASE, ADMINISTER KEY "
        "MANAGEMENT). Only these are read: do not expect ALTER SESSION, "
        "grants, changes of tables and other objects, Data Guard broker settings that run no statement, resource plan "
        "contents, host or network changes."
    )
    heard = ", ".join(f"{name} at {fmt_time(parse_time(t))}" for name, t in sorted(last.items()))
    if last and (not instance or instance in last):
        return True, (
            f"{what} Last alert log line: {heard}. A change logged after that, or on a database not named here, may "
            "be missing."
        )
    others = f" Only these sent lines: {heard}." if last else ""
    return False, (
        f"{what} No alert log line of {instance or 'this cluster'} is stored from {fmt_time(since)} to "
        f"{fmt_time(end)}: it is not known that its changes would be seen, so they may NOT be visible here.{others} "
        "An empty list does not mean nothing changed."
    )


def build_coverage(ep, target, first_firing, since, end, ddl_seen=None, ddl_gaps=()):
    """(recent_changes_coverage, whether deployment records are known to be, or may be, missing from the list)"""
    tf, cf = target_filter(target), cluster_filter(target)
    nothing = (False, "The alert names no cluster and no instance: nothing was searched. An empty list says nothing.")
    oracle = is_oracle(target)
    if not tf:
        logged = nothing
    elif oracle:
        logged = oracle_coverage(ep, cf, target["service.instance.id"], first_firing, since, end)
    else:
        logged = configuration_coverage(ep, tf, first_firing, since, end)
    *deployed, incomplete = deployment_coverage(ep, cf, first_firing, since, end) if cf else (*nothing, False)
    searched_from = fmt_time(since)
    sources = [(ORACLE_CHANGES if oracle else CONFIGURATION, logged)]
    if not oracle:
        sources.append((DDL, ddl_coverage(ddl_seen or {}, since, end, ddl_gaps) if cf else nothing))
    sources.append((DEPLOYMENT, deployed))
    return {
        "statement": ORACLE_COVERAGE if oracle else COVERAGE.format(POSTGRESQL_UNSEEN),
        "sources": [
            {
                "source": source,
                "searched_from": searched_from,
                "searched_to": fmt_time(end),
                "reports": reports,
                "statement": statement,
            }
            for source, (reports, statement) in sources
        ],
    }, incomplete


# ---- sequences ------------------------------------------------------------------------------------------------


def build_sequences(ep, target, databases, first_firing, end, cuts):
    """The newest reading of queries-sequences.yaml up to the first firing, of the alert's instance and of each
    database the alerts name (one receiver, and so one reading time, per database)."""
    tf = target_filter(target)
    if not tf:
        statement = "The alert names no instance or cluster: no sequence record was searched."
        return {"query": None, "statement": statement, "time": None, "readings": [], "truncated": False}
    lo = first_firing - dt.timedelta(seconds=SEQUENCE_BEFORE)
    hi = min(ceil_second(first_firing + dt.timedelta(seconds=BLOCK_AFTER)), end)
    query = f"_time:[{fmt_time(lo)}, {fmt_time(hi)}] {tf} postgresql.sequence.name:* "
    if databases:
        query += f"db.namespace:in({', '.join(q(d) for d in databases)}) "
    query += "| sort by (_time desc)"
    newest = {}  # database -> rows of its newest reading
    for r in ep.vl_rows(query):
        run = newest.setdefault(r.get("db.namespace", ""), [r])
        if run[0] is not r and run[0]["_time"] == r["_time"]:
            run.append(r)
    rows = [r for run in newest.values() for r in run]
    try:
        readings = [
            {
                "time": fmt_precise(parse_time(r["_time"])),
                "database": cut_text(r.get("db.namespace", ""), cuts),
                "schema": cut_text(r.get("postgresql.sequence.schema", ""), cuts),
                "sequence": cut_text(r["postgresql.sequence.name"], cuts),
                "column": cut_text(r["postgresql.sequence.column"], cuts)
                if r.get("postgresql.sequence.column")
                else None,
                "utilization": float(r["postgresql.sequence.utilization"]),
            }
            for r in rows
        ]
    except (KeyError, ValueError) as e:
        raise BuildError(f"sequence record: {e!r}") from e
    readings.sort(key=lambda r: (-r["utilization"], r["database"], r["schema"], r["sequence"]))
    period = f"between {fmt_time(lo)} and {fmt_time(hi)}"
    missing = [d for d in databases if d not in newest]
    if not readings:
        of = f" of database {', '.join(databases)}" if databases else ""
        statement = (
            f"No sequence record{of} was received {period}: which sequence the alert means cannot be told from "
            "this event. It does not mean that no sequence is above half of its range."
        )
    else:
        statement = f"The newest reading of each database {period}: its sequences above half of their usable range."
        if missing:
            statement += f" No sequence record of database {', '.join(missing)}: its sequences are not known here."
    return {
        "query": query,
        "statement": statement,
        "time": max((r["time"] for r in readings), default=None),
        "readings": readings[:MAX_SEQUENCES],
        "truncated": len(readings) > MAX_SEQUENCES
        or any(r.get("postgresql.sequence.truncated") == "true" for r in rows),
    }


# ---- WAL writers ----------------------------------------------------------------------------------------------


def wal_total(ep, target, since, until):
    """The bytes of WAL the server wrote from `since` to `until`, by the metric postgresql.wal.written; None when the
    metric has no value."""
    selector = "".join(f',"{k}"={q(target[k])}' for k in ("service.instance.id", "obenhub.cluster.name") if target[k])
    seconds = max(1, round((until - since).total_seconds()))
    result = ep.query_range(f'sum(increase({{"postgresql.wal.written"{selector}}}[{seconds}s]))', until, until, 15)
    try:
        value = float(result[0]["values"][-1][1])
    except (IndexError, KeyError, ValueError):
        return None
    return round(value) if math.isfinite(value) and value > 0 else None


def wal_row(row, cuts):
    """One record of queries-wal.yaml: one statement, summed over its entries of pg_stat_statements."""
    try:
        since = row.get("postgresql.statement.stats_since")
        text = row.get("db.query.text")
        return {
            "query_id": row["postgresql.queryid"],
            "database": row.get("db.namespace", ""),
            "statement": cut_text(text, cuts) if text else None,
            "written": int(row["postgresql.statement.wal.written"]),
            "calls": int(row["postgresql.statement.calls"]),
            "full_page_images": int(row["postgresql.statement.wal.full_page_images"]),
            "entries": int(row["postgresql.statement.entries"]),
            "since": parse_time(since) if since else None,  # the earliest of the entries
            "latest": row.get("postgresql.statement.latest_stats_since"),
            "own_since": row.get("postgresql.statement.own_stats_since") == "true",  # else the view's reset time
            "truncated": row.get("postgresql.statement.wal.truncated") == "true",
        }
    except (KeyError, ValueError) as e:
        raise BuildError(f"WAL record: {e!r}") from e


def wal_age(row, at):
    """The age the entry's rate has at `at`."""
    return max((at - row["since"]).total_seconds(), WAL_FLOOR)


def wal_bounds(earlier, start):
    """(WAL_TOP-th largest cumulative value, WAL_TOP-th highest rate in bytes per second or None) of the reading
    `earlier`, taken at `start`. Both groups of a truncated reading are in it, so what it does not list had at most
    that much, and at most that rate."""
    largest = sorted((r["written"] for r in earlier), reverse=True)[:WAL_TOP][-1]
    rates = sorted((r["written"] / wal_age(r, start) for r in earlier if r["own_since"] and r["since"]), reverse=True)
    return largest, rates[WAL_TOP - 1] if len(rates) >= WAL_TOP else None


def wal_part(row, old, cut, bounds, start):
    """(wal_bytes, at_least, at_most, calls, full_page_images) of one statement from the reading taken at `start`,
    which has it as `old` or not at all (None) and was `cut` or not, to the reading that holds `row`."""
    written, calls, images = row["written"], row["calls"], row["full_page_images"]
    if old:
        # over the same entries only when their number and their earliest and latest start are unchanged; else an
        # entry that went away made the later sum smaller, so the difference is a lower bound
        same = row["own_since"] and all(row[k] == old[k] for k in ("own_since", "entries", "since", "latest"))
        calls, images = (
            new - before if new >= before else None
            for new, before in ((calls, old["calls"]), (images, old["full_page_images"]))
        )
        return max(written - old["written"], 0), not same, None, calls, images
    if not cut or (row["since"] and row["since"] > start):  # it had written nothing by then
        return written, not row["own_since"], None, calls, images
    # what it had written by `start` is at most this; the rate can be too tight when its earliest entry went away
    # since: the later reading does not show that, and without the rate a new writer has a lower bound of 0
    bound, rate = bounds
    if rate is not None and row["own_since"] and row["since"]:
        bound = min(bound, rate * wal_age(row, start))
    return max(math.floor(written - bound), 0), True, written, None, None


def wal_written_between(earlier, later, start):
    """What each statement of the reading `later` wrote since the reading `earlier`, taken at `start`: those that wrote,
    and those of which that is not known. Sorted by the bytes, then by the upper bound."""
    before = {(r["database"], r["query_id"]): r for r in earlier}
    cut = any(r["truncated"] for r in earlier)
    bounds = wal_bounds(earlier, start)
    entries = []
    for r in later:
        written, at_least, at_most, calls, images = wal_part(
            r, before.get((r["database"], r["query_id"])), cut, bounds, start
        )
        if written or at_least:
            entries.append(
                {
                    "query_id": r["query_id"],
                    "database": r["database"],
                    "statement": r["statement"],
                    "wal_bytes": written,
                    "at_least": at_least,
                    "at_most": at_most,
                    "calls": calls,
                    "full_page_images": images,
                }
            )
    return sorted(
        entries, key=lambda e: (-e["wal_bytes"], -(e["at_most"] or e["wal_bytes"]), e["database"], e["query_id"])
    )


def build_wal_writers(ep, target, first_firing, period, cuts):
    """Which statements wrote the WAL: the difference of two readings of queries-wal.yaml of the alert's instance, the
    newest up to the first firing and the newest up to `period` seconds before it."""
    section = {
        "query": None,
        "statement": "The alert names no instance: no WAL record was searched.",
        "from": None,
        "until": None,
        "server_wal_bytes": None,
        "entries": [],
        "truncated": False,
    }
    if not target["service.instance.id"]:
        return section
    then = first_firing - dt.timedelta(seconds=period)
    lo = then - dt.timedelta(seconds=WAL_AGE)
    section["query"] = (
        f"_time:[{fmt_time(lo)}, {fmt_time(ceil_second(first_firing))}] {target_filter(target)} "
        "postgresql.statement.wal.written:* | sort by (_time desc)"
    )
    readings = {}  # time -> rows; all rows of one reading share _time
    try:
        for row in ep.vl_rows(section["query"]):
            readings.setdefault(parse_time(row["_time"]), []).append(row)
    except (KeyError, ValueError) as e:
        raise BuildError(f"WAL record: {e!r}") from e

    def newest(at):
        oldest = at - dt.timedelta(seconds=WAL_AGE)
        return max((t for t in readings if oldest <= t <= at), default=None)

    until, start = newest(first_firing), newest(then)
    unknown = "which statement wrote the WAL cannot be told from this event."
    if until is None:
        section["statement"] = (
            f"No WAL record was received in the {fmt_duration(WAL_AGE)} up to the first firing "
            f"({fmt_time(first_firing)}): {unknown} It does not mean that no statement wrote WAL."
        )
        return section
    section["until"] = fmt_precise(until)
    if start is None or start == until:
        section["statement"] = (
            f"A reading of the WAL records was found at {fmt_time(until)}, but none for {fmt_time(then)}, "
            f"{fmt_duration(period)} before the first firing. One reading cannot give a rate: {unknown}"
        )
        return section
    earlier = [wal_row(r, cuts) for r in readings[start]]
    later = [wal_row(r, cuts) for r in readings[until]]
    entries = wal_written_between(earlier, later, start)
    total = wal_total(ep, target, start, until)
    statement = (
        f"What statements wrote between the readings of {fmt_time(start)} and {fmt_time(until)}, from the counters of "
        "pg_stat_statements, summed per database and query id. A reading holds the 20 statements with the most WAL "
        "since their counting began and, with pg_stat_statements 1.11 or later (PostgreSQL 17), the 20 with the most "
        "per second since their earliest entry began: one outside both, with an old entry that seldom writes, is not "
        "seen, and without 1.11 a new one can be missed. Not in it either: autovacuum, checkpoints, replication, and "
        "a statement that had not ended. A statement's WAL is counted when it ends, so a number can hold WAL written "
        "before the first of the two readings and share can be above 1. at_least marks a lower bound, which can be "
        "far too low when entries of a statement were reset or evicted (its calls and full_page_images too). at_most, "
        "given for a statement that a truncated earlier reading does not have, is the most it can have written; both "
        "bounds of such a statement can be wrong when one of its entries was reset or evicted between the readings. "
    )
    statement += (
        f"The server wrote {total} bytes of WAL in that time (postgresql.wal.written); share is of that."
        if total
        else "How much WAL the server wrote in that time is not known, so there is no share."
    )
    listed = entries[:MAX_WAL_WRITERS]
    # the statement after the first whose upper bound is highest: it stays listed when that is above the first's bytes
    bounded = [e for e in entries[1:] if e["at_most"] is not None]
    other = max(bounded, key=lambda e: e["at_most"], default=None)
    if other and other["at_most"] > entries[0]["wal_bytes"]:
        if other not in listed:
            listed[-1] = other
        statement += (
            f" The statement with query id {other['query_id']} of database {other['database']} may have written more "
            "than the first one."
        )
    if not entries:
        known = {(r["database"], r["query_id"]) for r in later}
        if any(r["truncated"] for r in earlier + later) or any(
            (r["database"], r["query_id"]) not in known for r in earlier
        ):
            statement += " What the statements that are not in both readings wrote is not known."
        else:
            statement += " No statement of the readings wrote WAL in that time."
    section.update(
        {
            "statement": statement,
            "from": fmt_precise(start),
            "server_wal_bytes": total,
            "entries": [{**e, "share": round(e["wal_bytes"] / total, 3) if total else None} for e in listed],
            "truncated": len(entries) > MAX_WAL_WRITERS or any(r["truncated"] for r in later),
        }
    )
    return section


RELATED = (
    "The alerts Alertmanager notified inside the window, of every target in the log store and not only of this one. Left "
    "out are Watchdog and every alert with the name and the instance of this one (or its name and no instance, when it "
    "has none), also on another cluster. first_seen is the first notification inside the window, not the start of the "
    "alert, last_seen the last one, firing or resolved. An alert that has fired since before the window is listed only when it was notified again inside it. An "
    "empty list means that no other alert than these was notified, not that nothing else was wrong."
)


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
        {
            "alertname": k[0],
            "instance": k[1],
            "status": v["status"],
            "first_seen": fmt_time(v["first"]),
            "last_seen": fmt_time(v["last"]),
        }
        for k, v in sorted(merged.items(), key=lambda kv: (kv[1]["first"], kv[0][0], kv[0][1] or ""))
    ]


# ---- application ----------------------------------------------------------------------------------------------


def request_series(rows):
    """{(label, value) pairs: {time in seconds: value}} of the lines of VictoriaMetrics' export."""
    out = {}
    try:
        for row in rows:
            labels = tuple(sorted((k, v) for k, v in row["metric"].items() if k != "__name__"))
            samples = out.setdefault(labels, {})
            for t, v in zip(row["timestamps"], row["values"], strict=True):
                if isinstance(v, (int, float)) and math.isfinite(v):  # a staleness marker is null
                    samples[t / 1000] = v
    except (KeyError, TypeError, ValueError) as e:
        raise BuildError(f"request series: {e!r}") from e
    return {k: v for k, v in out.items() if v}


def app_instance(labels):
    return tuple(labels.get(k) for k in ("service.namespace", "service.name", "service.instance.id"))


def request_increases(series, start, known):
    """{series: [(earlier time, later time, requests)]} of the cumulative counters read from `start` on, and
    {instance: its report times}. A value below the one before it is a counter that started again: what it holds now
    was counted since then. The first value of a series counts only when the series is new (not in `known`) in a
    process that was already reporting."""
    times = {}
    for key, samples in series.items():
        times.setdefault(app_instance(dict(key)), set()).update(samples)
    times = {k: sorted(v) for k, v in times.items()}
    out = {}
    for key, samples in series.items():
        points = sorted(samples.items())
        first, value = points[0]
        steps = out[key] = []
        # a series that was there before shows within APP_GAP of `start`
        if key not in known and first >= start + APP_GAP:
            seen = times[app_instance(dict(key))]
            n = bisect.bisect_left(seen, first)
            if n and first - seen[n - 1] <= APP_GAP:
                steps.append((seen[n - 1], first, value))
        for (t0, v0), (t1, v1) in itertools.pairwise(points):
            if t1 - t0 <= APP_GAP:
                steps.append((t0, t1, v1 - v0 if v1 >= v0 else v1))
    return out, times


class Steps:
    """(earlier time, later time, amount) in time order, none over another; an amount is spread evenly over its
    time. Running sums, so that a window costs two searches, not a pass."""

    def __init__(self, steps):
        self.steps = steps
        self.starts, self.ends = [a for a, _, _ in steps], [b for _, b, _ in steps]
        self.sums = list(itertools.accumulate((n for _, _, n in steps), initial=0))

    def within(self, lo, hi):
        """(amount, first time, last time) of what lies in (lo, hi]; None when no step reaches into it."""
        i, j = bisect.bisect_right(self.ends, lo), bisect.bisect_left(self.starts, hi)
        if i >= j:
            return None
        total = self.sums[j] - self.sums[i]
        (a, b, n), (c, d, m) = self.steps[i], self.steps[j - 1]
        if a < lo:
            total -= n * (lo - a) / (b - a)
        if d > hi:
            total -= m * (d - hi) / (d - c)
        return total, max(lo, a), min(hi, d)


def read_requests(ep, query, reads):
    """({series: {steps, first, last, growth}}, {instance: covered seconds}) of the reads. growth: (the time of the
    last report in which the count grew, True when it grew at an unknown time before it), or None."""
    found, cover = {}, {}
    for start, end in reads:
        series = request_series(ep.export(query, start, ceil_second(end)))
        series = {k: {t: v for t, v in x.items() if t <= end.timestamp()} for k, x in series.items()}
        series = {k: x for k, x in series.items() if x}
        increases, times = request_increases(series, start.timestamp(), found)
        for instance, seen in times.items():
            cover.setdefault(instance, []).extend(
                (a, b, b - a) for a, b in itertools.pairwise(seen) if b - a <= APP_GAP
            )
        later = start != reads[0][0]
        for key, samples in series.items():
            points = sorted(samples)
            item = found.get(key)
            if item is None:
                item = found[key] = {"steps": [], "first": points[0], "growth": None}
                unseen = later and samples[points[0]] > 0
            else:  # it grew between the two reads
                unseen = samples[points[0]] != item["value"]
            grown = [b for _, b, n in increases[key] if n > 0]
            if grown:
                item["growth"] = (max(grown), False)
            elif unseen:
                item["growth"] = (points[0], True)
            item["steps"] += increases[key]
            item["last"], item["value"] = points[-1], samples[points[-1]]
    return found, cover


def request_factors(instances, cover, limits, lo, hi, least=0.5):
    """{instance: what one request of it in (lo, hi] adds to the requests a second of its service}, or None when the
    reports are of less than the share `least` of the window. An instance's rate is its requests over the time it
    reported, held to an edge of the window that it reported close to (within its report interval); over the rest of
    the window it adds nothing, so that a replaced process does not count twice."""
    factors, spans = {}, []
    for instance in instances:
        got = cover[instance].within(lo, hi)
        if got:
            seconds, first, last = got
            held = seconds + sum(gap for gap in (first - lo, hi - last) if gap <= limits[instance])
            factors[instance] = held / seconds / (hi - lo)
            spans.append((first, last))
    union, reached = 0, lo
    for first, last in sorted(spans):
        union += max(0, last - max(first, reached))
        reached = max(reached, last)
    if union < (hi - lo) * least:
        return None
    return factors


def request_window(series, factors, lo, hi):
    """{rate, errors (share)} of `series` in (lo, hi], or None: unknown, also when none of them was reported in the
    last APP_STALE seconds of the window."""
    rate, errors, recent = 0, 0, False
    for x in series if factors is not None else ():
        got = x["steps"].within(lo, hi)
        if got and x["instance"] in factors:
            recent = recent or got[2] > hi - APP_STALE
            rate += got[0] * factors[x["instance"]]
            errors += got[0] * factors[x["instance"]] if x["error"] else 0
    if not recent:
        return None
    return {"rate": max(rate, 0), "errors": errors / rate if rate > 0 else None}


def request_silence(series, reporting):
    """(since, True when it is "at least since", time of the service's last report) when no request of `series` ended
    in the last report of any of its instances that still reports; None when one did or there is no later report to
    say; False when it is not known, because the series ended in a process that goes on reporting. `reporting`:
    {instance: last report} of the whole service, so that instances which replaced those of `series` count as later
    reports."""
    instances = {}
    for x in series:
        grew, seen = instances.get(x["instance"], (0, 0))
        exact = x["growth"][0] if x["growth"] and not x["growth"][1] else 0
        instances[x["instance"]] = (max(grew, exact), max(seen, x["last"]))
    last = max(reporting.values())
    alive = {k: v for k, v in instances.items() if reporting[k] >= last - APP_STALE}
    ended = {k for k, (_, seen) in alive.items() if seen < reporting[k] - APP_STALE}
    if any(grew >= seen for k, (grew, seen) in alive.items() if k not in ended):
        return None
    if ended:
        return False
    growth = [x["growth"] for x in series if x["growth"]]
    since, at_least = max(growth) if growth else (min(x["first"] for x in series), True)
    return (since, at_least, last) if since < last else None


def usual_rate(same_time, rates):
    """(the usual rate, where it is from). `same_time`: {day: rate or None} of APP_SAME_TIME, rounded as the event
    gives them, in the order in which they are taken; `rates`: the 5-minute rates of the hour before the alert. A day
    with fewer than APP_EXPECTED requests (nothing ran, or it hung) is not a usual one."""
    for day, rate in same_time.items():
        if rate is not None and rate >= APP_SAME_FLOOR:
            return rate, day
    if len(rates) >= APP_USUAL_MIN:
        return statistics.median(rates), "hour_before"
    return None, None


def request_numbers(series, factors, windows, at, counted, reporting, earlier, same_time):
    """The numbers of a service or of one of its routes. `earlier`: (series, time) -> their window from the start of what
    was read to that time. `same_time`: {day: its rate in the window of before_firing, or None}. `quiet` is for the
    statement and not part of the event.

    `stopped` asks whether requests were to be expected. What ran before the alert answers that; the usual rate of an
    earlier day is taken instead only where it is larger, after everything else, so that it can find a stop and never
    takes one away, nor gives an answer where there is none."""
    last, before, *hour = [request_window(series, f, *w) for f, w in zip(factors, windows, strict=True)]
    rates = [w["rate"] for w in hour if w]
    same_time = {day: None if rate is None else round(rate, 4) for day, rate in same_time.items()}
    usual, usual_from = usual_rate(same_time, rates)
    recent = statistics.median(rates) if len(rates) >= APP_USUAL_MIN else None
    if recent is None:
        baseline, normally = before["rate"] if before else None, "before the first firing there were"
    else:
        baseline = recent
        # "usual" only where no earlier day is stored to say otherwise
        stored = any(rate is not None for rate in same_time.values())
        normally = "in the hour before the alert there were" if stored else "usual are"
    quiet = request_silence(series, reporting) if counted else None
    if quiet and not baseline and not quiet[1]:
        # they stopped so long before the alert that the hour before it says nothing
        before_that = earlier(series, quiet[0])
        baseline, normally = before_that["rate"] if before_that else None, "before that there were"
    of_day = usual_from in same_time and baseline is not None and usual > baseline
    if of_day:
        baseline, normally = usual, f"at this time {APP_DAY_WORDS[usual_from]} there were"
    if quiet:
        stopped = None if baseline is None else baseline * (quiet[2] - quiet[0]) >= APP_EXPECTED
        if quiet[1] and not stopped:
            quiet = None  # nothing was counted in what was read: no time to give
    elif quiet is False:
        stopped = None
    else:
        reporting = any(x["steps"].steps for x in series) and max(x["last"] for x in series) >= at - APP_STALE
        stopped = False if counted and reporting else None

    def shown(w):
        return {
            "requests_per_second": round(w["rate"], 4) if w else None,
            "error_share": round(w["errors"], 4) if w and w["errors"] is not None else None,
        }

    return {
        "last": shown(last),
        "before_firing": shown(before),
        "usual_requests_per_second": None if usual is None else round(usual, 4),
        "usual_from": usual_from,
        **{f"usual_{day}": rate for day, rate in same_time.items()},
        "no_request_since": fmt_time(dt.datetime.fromtimestamp(quiet[0], dt.UTC)) if quiet else None,
        "stopped": stopped,
        "quiet": (*quiet, normally, baseline, usual_from, of_day, dict(same_time)) if quiet and stopped else None,
    }


def request_order(entry, *names):
    """Stopped first, then the busiest, then by name."""
    rate = entry["usual_requests_per_second"]
    if rate is None:
        rate = entry["before_firing"]["requests_per_second"] or entry["last"]["requests_per_second"] or 0
    return (entry["stopped"] is not True, -rate, *((entry[n] or "") for n in names))


def request_groups(found, cover):
    """One pass over what read_requests() returned: {service: {(method, route): its series}}, {service: its
    instances}, and per instance its report interval (`limits`) and covered time."""
    services, instances = {}, {}
    for key, x in found.items():
        labels = dict(key)
        x["instance"] = app_instance(labels)
        x["error"] = bool(labels.get("error.type"))
        x["steps"] = Steps(x["steps"])
        service = x["instance"][:2]
        route = (labels.get("http.request.method"), labels.get("http.route"))
        services.setdefault(service, {}).setdefault(route, []).append(x)
        instances.setdefault(service, set()).add(x["instance"])
    # an instance reported close to an edge: within the time between two of its reports and APP_EDGE more
    limits = {
        k: min(APP_STALE, statistics.median(n for _, _, n in v) + APP_EDGE) if v else APP_STALE
        for k, v in cover.items()
    }
    return services, instances, limits, {k: Steps(v) for k, v in cover.items()}


def same_time_rates(ep, query, window):
    """(service, route or None for the whole service) -> the requests a second in `window`, or None: reports of less
    than APP_SAME_COVER of it, because the application did not run then, a process was replaced or the store no longer
    holds that time."""
    lo, hi = window
    reads = [(lo - dt.timedelta(seconds=2 * APP_GAP), hi + dt.timedelta(seconds=APP_GAP))]
    services, instances, limits, cover = request_groups(*read_requests(ep, query, reads))
    bounds = (lo.timestamp(), hi.timestamp())

    def rate(service, route=None):
        routes = services.get(service, {})
        part = routes.get(route, []) if route else [x for p in routes.values() for x in p]
        names = sorted(instances.get(service, ()), key=str)
        got = request_window(part, request_factors(names, cover, limits, *bounds, APP_SAME_COVER), *bounds)
        return got["rate"] if got else None

    return rate


def build_application(ep, target, first_firing, period, at, cuts):
    """What the applications of the cluster report about their requests (http.server.request.duration): per service
    and route the rate and the error share before `at` and before the first firing, the usual rate (usual_rate(): of
    the window of before_firing yesterday or a week ago, else of the hour before the alert's condition began to hold,
    `period` seconds before the first firing), and since when no request ended."""
    usual_end = first_firing - dt.timedelta(seconds=period)
    spans = {
        "last": (at - dt.timedelta(seconds=APP_LAST), at),
        "before_firing": (first_firing - dt.timedelta(seconds=APP_BEFORE), first_firing),
        "usual": (usual_end - dt.timedelta(seconds=APP_USUAL_SPAN), usual_end),
    }
    for day, back in APP_SAME_TIME:
        spans[day] = tuple(t - dt.timedelta(seconds=back) for t in spans["before_firing"])
    section = {
        "query": None,
        "statement": "The alert names no cluster: no request series was searched, so what users notice is not known.",
        "windows": {k: {"from": fmt_time(a), "to": fmt_time(b)} for k, (a, b) in spans.items()},
        "services": [],
        "truncated": False,
    }
    if not target["obenhub.cluster.name"]:
        return section
    section["query"] = (
        f'{{"http.server.request.duration_count","obenhub.cluster.name"={q(target["obenhub.cluster.name"])}}}'
    )
    # two reads when the alert has fired for long: what lies between is not used
    lead = dt.timedelta(seconds=2 * APP_GAP)
    start = min(spans["usual"][0], spans["before_firing"][0]) - lead
    if spans["last"][0] - lead <= first_firing + dt.timedelta(seconds=APP_GAP):
        reads = [(min(start, spans["last"][0] - lead), at)]
    else:
        reads = [(start, first_firing + dt.timedelta(seconds=APP_GAP)), (spans["last"][0] - lead, at)]
    found, cover = read_requests(ep, section["query"], reads)
    if not found:
        section["statement"] = APPLICATION_UNKNOWN
        return section

    services, instances, limits, cover = request_groups(found, cover)
    past = {day: same_time_rates(ep, section["query"], spans[day]) for day, _ in APP_SAME_TIME}
    hour = int(spans["usual"][0].timestamp())
    windows = [
        tuple(t.timestamp() for t in spans["last"]),
        tuple(t.timestamp() for t in spans["before_firing"]),
        *((a, a + APP_USUAL_STEP) for a in range(hour, hour + APP_USUAL_SPAN, APP_USUAL_STEP)),
    ]

    listed, read_from = [], reads[0][0].timestamp()
    for service in sorted(services, key=lambda k: tuple(v or "" for v in k)):
        routes = services[service]
        own = [x for part in routes.values() for x in part]
        names = sorted(instances[service], key=str)
        factors = [request_factors(names, cover, limits, *w) for w in windows]
        counted = any(x["growth"] for x in own)
        reporting = {}
        for x in own:
            reporting[x["instance"]] = max(x["last"], reporting.get(x["instance"], 0))

        def earlier(part, until, names=names):
            window = (read_from, until)
            if until - read_from < APP_BEFORE:
                return None
            return request_window(part, request_factors(names, cover, limits, *window), *window)

        entries = []
        for route in sorted(routes, key=lambda r: tuple(v or "" for v in r)):
            numbers = request_numbers(
                routes[route],
                factors,
                windows,
                at.timestamp(),
                counted,
                reporting,
                earlier,
                {day: rate(service, route) for day, rate in past.items()},
            )
            entries.append({"method": route[0], "route": route[1], **numbers})
        entries.sort(key=lambda r: request_order(r, "route", "method"))
        entry = {
            "namespace": service[0],
            "name": service[1],
            "last_report": fmt_time(dt.datetime.fromtimestamp(max(reporting.values()), dt.UTC)),
            **request_numbers(
                own,
                factors,
                windows,
                at.timestamp(),
                counted,
                reporting,
                earlier,
                {day: rate(service) for day, rate in past.items()},
            ),
            "routes": entries[:MAX_APP_ROUTES],
            "routes_truncated": len(entries) > MAX_APP_ROUTES,
            "idle": not counted,
        }
        listed.append(entry)
    listed.sort(key=lambda x: request_order(x, "name", "namespace"))
    section["services"] = listed[:MAX_APP_SERVICES]
    section["truncated"] = len(listed) > MAX_APP_SERVICES or any(x["routes_truncated"] for x in section["services"])
    for entry in section["services"]:
        for e, keys in [(entry, ("namespace", "name")), *((r, ("method", "route")) for r in entry["routes"])]:
            e.update({k: cut_text(e[k], cuts) for k in keys if e[k] is not None})
    section["statement"] = application_statement(section["services"], fmt_time(reads[0][0]))
    return section


def no_request_sentence(to, quiet):
    since, at_least, last, normally, rate, usual_from, of_day, same_time = quiet
    moment = fmt_time(dt.datetime.fromtimestamp(since, dt.UTC))
    ended = f"ended, not since at least {moment}" if at_least else f"ended since {moment}"
    number = f"{rate:.1f}" if rate >= 1 else f"{rate:.2g}"
    text = f"No request to {to} {ended} ({round(last - since)} s before the last report); {normally} {number} a second."
    few = " and ".join(APP_DAY_WORDS[d] for d, r in same_time.items() if r is not None and r < APP_SAME_FLOOR)
    if few and usual_from in same_time:  # the other day had traffic
        text += f" At the same time {few} there were too few to count: that may be usual on such a day."
    elif few:
        text += (
            f" At the same time {few} there were too few to count as well: it may end every day at this time, or "
            "requests failed to run then too."
        )
    elif of_day:
        for day, r in same_time.items():
            if r is None:
                text += f" There is no rate for {APP_DAY_WORDS[day]} at this time."
    return text


def usual_sentence(name, entry):
    """Where the usual rate of a service is from, and what the two days at this time were."""

    def said(day):
        rate = entry[f"usual_{day}"]
        if rate is None:
            return (
                f"no rate (reports of less than {APP_SAME_COVER:.0%} of those 5 minutes: not running then, a process "
                "replaced, or past what the store keeps)"
            )
        if rate < APP_SAME_FLOOR:
            return f"{rate:.3g} a second, too few to be usual"
        return f"{rate:.4g} a second"

    days = f"the same time yesterday: {said('yesterday')}; a week ago: {said('week_ago')}."
    source, usual = entry["usual_from"], entry["usual_requests_per_second"]
    if source is None:
        return f"{name} has no usual rate; {days}"
    if source == "hour_before":
        return (
            f"The usual rate of {name}, {usual:.4g} a second, is of the hour before the alert only, so a change of "
            f"load by the time of day is not allowed for; {days}"
        )
    taken = "yesterday" if source == "yesterday" else "a week ago"
    return f"The usual rate of {name} is of {taken}; {days}"


def application_statement(services, read_from):
    """The sentences of `application`; takes `quiet` and `idle` out of the entries."""
    text = [APPLICATION_COVERAGE]
    for s in services:
        name = s["name"] or "a service without a name"
        quiet = s.pop("quiet")
        if quiet:
            text.append(no_request_sentence(name, quiet))
        for r in s["routes"]:
            quiet = r.pop("quiet")
            if quiet:
                route = " ".join(v for v in (r["method"], r["route"]) if v) or "a request without a route"
                text.append(no_request_sentence(f"{route} of {name}", quiet))
        text.append(usual_sentence(name, s))
        if s.pop("idle"):
            text.append(
                f"{name} reports but counted no request in what was read, from {read_from} on: idle, or its requests "
                "stopped before that, or its counter is not cumulative (delta temporality is not supported)."
            )
        if s["last"]["requests_per_second"] is None:
            text.append(
                f"{name} has not reported enough in the last 2 minutes (its last report: {s['last_report']}): what "
                "its users notice now is not known."
            )
    return " ".join(text)


# ---- blocking sessions ----------------------------------------------------------------------------------------


SYMPTOM = (
    "The earliest start of a lock wait read from 60 s before the first firing on, among waits that began inside the "
    "window. Trouble may have begun earlier (an ended wait, or a symptom that is not a lock wait, is not seen) or "
    "later (the wait may have nothing to do with this alert)."
)
# Oracle's records hold every wait on another session outside the class Idle, not only lock waits
ORACLE_SYMPTOM = SYMPTOM.replace("a lock wait", "a wait on another session")


def number(text):
    """The number a lock record holds as a string; None when empty."""
    if not text:
        return None
    try:
        return int(text)
    except ValueError as e:
        raise BuildError(f"lock record: not a number: {text!r}") from e


def session_of(row, cuts):
    """The session of a PostgreSQL lock record."""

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
        "lock_clause": row.get("postgresql.lock.clause") or None,
        "statement": text("db.query.text"),
        "connected_at": text("postgresql.backend.connection.start"),
        "connected_from": connected_from(row),
    }


def connected_from(row):
    """Where the session of a PostgreSQL lock record came from: "local socket" (client_port -1), the client address,
    or None when the record does not say (no pg_monitor, a background process, a record written before 2027)."""
    if row.get("network.peer.port") == "-1":
        return "local socket"
    return row.get("network.peer.address") or None


def oracle_session_of(row, cuts):
    """The session of an Oracle lock record (packs/oracledb-dg/queries-locks.yaml), where "none" stands for no value."""

    def value(key):
        found = row.get(key)
        return None if found == "none" else found or None

    def text(key):
        found = value(key)
        return cut_text(found, cuts) if found else None

    role = row.get("oracledb.lock.role")
    blocker = number(value("oracledb.blocking.blocker.sid"))
    return {
        "time": fmt_precise(parse_time(row["_time"])),
        "instance": text("service.instance.id"),
        "role": role,
        "pid": number(value("oracledb.sid")),
        "blocks": number(value("oracledb.lock.blocked_session.count")),
        # a row is a blocker when its session does not wait for another one (the query's definition)
        "blocked_by": [blocker] if blocker is not None else ([] if role == "blocker" else None),
        "wait_age": number(value("oracledb.blocking.wait_duration")),
        "transaction_age": number(value("oracledb.lock.transaction_age")),
        "database": text("db.namespace"),
        "user": text("user.name"),
        "application": text("oracledb.module") or text("oracledb.program"),
        "state": text("oracledb.status"),
        "statement": text("db.query.text"),
        "serial": number(value("oracledb.serial")),
        "object_id": number(value("oracledb.lock.object_id")),
        "root_blocker": number(value("oracledb.blocking.blocker.root_sid")),
        "previous_statement": {"previous": True, "current": False}.get(row.get("oracledb.lock.statement")),
    }


class LockRecords(typing.NamedTuple):
    """What differs between the lock records of the two engines."""

    role: str  # the attribute every record has
    truncated: str  # "true" on every row of a run that left a row out
    session: typing.Callable
    symptom: str
    what: str  # when there is a record
    unknown: str  # why none may be stored around the alert although older ones are
    never: str  # what it can mean that none is stored at all
    # whether the alert's own instance keeps a run that is over and comes first: not where only the primary writes,
    # there an old run of an instance that is a standby now is over
    own_run_stays: bool


POSTGRESQL_LOCKS = LockRecords(
    "postgresql.lock.role",
    "postgresql.lock.truncated",
    session_of,
    SYMPTOM,
    "Lock records exist only while a session has waited over 10 s for a lock.",
    "Whether they were still being collected around this alert is not known.",
    "Either nothing ships them here or there was no such wait; which one is not known.",
    True,
)
ORACLE_LOCKS = LockRecords(
    "oracledb.lock.role",
    "oracledb.lock.truncated",
    oracle_session_of,
    ORACLE_SYMPTOM,
    "Lock records exist only while a session has waited over 10 s on another session, and are read on the primary only.",
    "Either no wait on another session was over 10 s around this alert, or the records were not collected then; which "
    "one is not known.",
    "Either no wait on another session was over 10 s, or the installation lacks the grant or the receiver that ships "
    "the records; which one is not known.",
    False,
)


def blocking_coverage(ep, tf, found, lo, hi, end, kind=POSTGRESQL_LOCKS):
    """(reports, statement) of the lock records. They have no heartbeat and exist only while a wait is over 10 s, so
    the only sign that something ships them is a record in the logs that are kept."""
    period = f"from {fmt_time(lo)} to {fmt_time(hi)}"
    if found:
        return True, f"{kind.what} These are the newest ones {period}."
    last = last_received(ep, f"{tf} {kind.role}:*", end)
    if last:
        return True, (
            f"{kind.what} None is stored {period}; the last one of this target was at {fmt_time(last)}. {kind.unknown}"
        )
    return False, (
        f"No lock record of this target is stored in the 7 days of logs before the window's end: nothing was reported. "
        f"{kind.what} {kind.never} An empty list does not mean that no session was blocked."
    )


def build_blocking(ep, target, first_firing, start, end, cuts, kind=POSTGRESQL_LOCKS):
    """(blocking sessions, earliest start of a wait among them (see SYMPTOM) or None).
    The sessions of the newest lock-record run of every instance (the pack's queries-locks.yaml): of the whole cluster,
    because an alert on PgBouncer can have its blocker in PostgreSQL and one on an Oracle standby in the primary; of the
    instance when the alert has no cluster.
    A run more than BLOCK_SPREAD seconds older than the newest of them is over and left out. PostgreSQL never leaves
    out the run of the alert's own instance and lists its sessions first, so the cap cuts those of other instances; of
    Oracle, where only the primary writes records, the alert's instance counts like any other."""
    cluster, instance = target["obenhub.cluster.name"], target["service.instance.id"]
    if cluster:
        tf = f"obenhub.cluster.name:={q(cluster)}"
    elif instance:
        tf = f"service.instance.id:={q(instance)}"
    else:
        statement = "The alert names no cluster and no instance: no lock record was searched."
        return {"query": None, "reports": False, "statement": statement, "sessions": [], "truncated": False}, None
    lo = first_firing - dt.timedelta(seconds=BLOCK_BEFORE)
    hi = min(ceil_second(first_firing + dt.timedelta(seconds=BLOCK_AFTER)), end)
    query = f"_time:[{fmt_time(lo)}, {fmt_time(hi)}] {tf} {kind.role}:* | sort by (_time desc)"
    newest = {}  # instance -> rows of its newest run; all rows of one run share _time
    for r in ep.vl_rows(query):
        run = newest.setdefault(r.get("service.instance.id", ""), [r])
        if run[0] is not r and run[0]["_time"] == r["_time"]:
            run.append(r)
    runs = list(newest.values())
    own = instance if kind.own_run_stays else None
    if runs:
        oldest = max(parse_time(run[0]["_time"]) for run in runs) - dt.timedelta(seconds=BLOCK_SPREAD)
        runs = [
            run
            for run in runs
            if parse_time(run[0]["_time"]) >= oldest or (own and run[0].get("service.instance.id") == own)
        ]
    truncated = any(r.get(kind.truncated) == "true" for run in runs for r in run)
    sessions = [kind.session(r, cuts) for run in runs for r in run]
    sessions.sort(
        key=lambda s: (
            bool(own) and s["instance"] != own,
            s["role"] != "blocker",
            -(s["blocks"] or 0),
            -(s["wait_age"] or 0),
            -(s["transaction_age"] or 0),
            s["instance"] or "",
            s["pid"] or 0,
        )
    )
    # Before the cap, so that a session it cuts still counts. Left out, because each would date the trouble too early
    # and clear a change that caused it: an older run (its waits may be over) and a wait from before the window.
    near = first_firing - dt.timedelta(seconds=BLOCK_SPREAD)
    waits = [
        parse_time(s["time"]) - dt.timedelta(seconds=s["wait_age"])
        for s in sessions
        if s["wait_age"] is not None and parse_time(s["time"]) >= near
    ]
    reports, statement = blocking_coverage(ep, tf, bool(sessions), lo, hi, end, kind)
    return {
        "query": query,
        "reports": reports,
        "statement": statement,
        "sessions": sessions[:MAX_SESSIONS],
        "truncated": truncated or len(sessions) > MAX_SESSIONS,
    }, min((w for w in waits if w >= start), default=None)


def mark_changes(changes, symptom):
    """The changes with recorded_after_first_symptom. The symptom is the start of a wait and not of the blocking
    transaction: a change made while a harmless transaction was already open can be what made the others wait. Of a
    repeated statement the first one decides, for the same reason."""
    late = symptom + dt.timedelta(seconds=SYMPTOM_MARGIN)
    return [{**c, "recorded_after_first_symptom": parse_time(c.get("first_time", c["time"])) > late} for c in changes]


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


def inventory_targets(lab):
    """The target records of lab/<lab>/targets.json."""
    path = ROOT / "lab" / lab / "targets.json"
    if not path.exists():
        return []
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        records = [r for group in data.get("groups", []) for r in group.get("records", [])]
        return [dict(t) for r in records for t in r.get("targets", [])]
    except (OSError, ValueError, AttributeError, TypeError) as e:
        raise BuildError(f"cannot read the inventory {path}: {e}") from e


def build_inventory(lab, target):
    if not target["service.instance.id"]:
        return None
    return next(
        (
            t
            for t in inventory_targets(lab)
            if t.get("id") == target["service.instance.id"]
            and t.get("cluster") in (None, target["obenhub.cluster.name"])
        ),
        None,
    )


def target_service(lab, target, rule):
    """(service of the alert, what it was inferred from or None). Many rules aggregate the service.name label away."""
    if target["service.name"]:
        return target["service.name"], None
    instance, cluster = target["service.instance.id"], target["obenhub.cluster.name"]
    found = set()
    if instance:
        found = {
            t.get("service")
            for t in inventory_targets(lab)
            if t.get("id") == instance and (not cluster or t.get("cluster") in (None, cluster))
        }
        how = f"the target {instance} of lab/{lab}/targets.json"
    elif cluster:
        found = {t.get("service") for t in inventory_targets(lab) if t.get("cluster") == cluster}
        how = f"the targets of cluster {cluster} in lab/{lab}/targets.json"
    if not found:
        # also an instance the inventory lacks: its cluster alone says nothing, a host can carry the same cluster name
        pack = Path(rule["file"]).name if rule else ""
        found = {ORACLE_SERVICE} if pack.startswith(ORACLE_SERVICE) else set()
        how = f"the rule file {pack}"
        # the group of the pgbouncer pack's rules: its log is not a PostgreSQL server log
        if rule and rule.get("group") == PGBOUNCER_SERVICE:
            found, how = {PGBOUNCER_SERVICE}, f"the rule group {PGBOUNCER_SERVICE}"
    service = found.pop() if len(found) == 1 else None
    return service, how if service else None


# ---- the event ------------------------------------------------------------------------------------------------


def window_of(first_firing, resolved, rule_for_seconds, now):
    pad = max(MIN_PAD, rule_for_seconds + EXTRA_PAD)
    start = first_firing - dt.timedelta(seconds=pad)
    end = min(resolved + dt.timedelta(seconds=END_PAD), now) if resolved else now
    return start, ceil_second(end)


def build_event(ep, lab, alertname, instance, at, now, history_from=None, cluster=""):
    items = episodes(ep, alertname, instance, at, now, cluster)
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
    # where the search for recent_changes starts
    since = first_firing - dt.timedelta(seconds=CHANGE_BEFORE)
    if history_from:
        if history_from > first_firing:
            raise BuildError(f"--history-from is after the first firing at {fmt_time(first_firing)}")
        since = max(since, history_from)

    series, series_truncated, series_covers = [], False, NO_SERIES.format("the rule of the alert was not found")
    if rule and rule_type == "vlogs":
        series_covers = NO_SERIES.format("the rule reads logs (LogsQL)")
        notes.append("the rule is a LogsQL rule (vmalert-logs): no metric series for its expression")
    elif rule:
        series, series_truncated, series_covers = build_series(ep, rule["expr"], start, end, target)
    # what the queries and the redaction are chosen by; `target` keeps the labels of the alert
    service, inferred = target_service(lab, target, rule)
    scope = {**target, "service.name": service}
    if is_oracle(scope) and inferred:
        notes.append(
            f"the alert carries no service.name: read as an Oracle (oracledb) target, inferred from {inferred}"
        )
    cuts = []
    if service == PGBACKREST_SERVICE:
        stanzas = sorted({i["a"].get("labels", {}).get("stanza") or "" for i in items} - {""})
        logs, note = build_pgbackrest_logs(ep, scope, stanzas, series, first_firing, start, end, cuts), None
    else:
        logs, note = build_logs(ep, scope, first_firing, start, end, cuts)
    if note:
        notes.append(note)
    note = filesystem_note(ep, scope, start, end)
    if note:
        notes.append(note)
    deployments, deployments_cut = build_deployments(ep, target, since, end, cuts, notes, now)
    configuration, configuration_cut = build_changes(ep, scope, first_firing, since, end, cuts, len(deployments))
    ddl, ddl_cut, ddl_seen, ddl_gaps = (
        ([], False, {}, []) if is_oracle(scope) else build_ddl(ep, target, first_firing, since, end, cuts, now)
    )
    changes, changes_cut = merge_changes(configuration, ddl, deployments)
    coverage, incomplete = build_coverage(ep, scope, first_firing, since, end, ddl_seen, ddl_gaps)
    sequences = symptom = wal_writers = None
    if alertname == WAL_ALERT:
        wal_writers = build_wal_writers(ep, target, first_firing, rule_for or WAL_PERIOD, cuts)
    if alertname == SEQUENCE_ALERT:
        databases = {dotted_labels(i["a"].get("labels", {})).get("postgresql.database.name") for i in items}
        sequences = build_sequences(ep, target, sorted(d for d in databases if d), first_firing, end, cuts)
    locks = ORACLE_LOCKS if is_oracle(scope) else POSTGRESQL_LOCKS
    blocking, symptom = build_blocking(ep, target, first_firing, start, end, cuts, locks)
    if symptom:
        changes = mark_changes(changes, symptom)
    related = build_related(ep, (alertname, instance or target["service.instance.id"]), start, end)
    application = build_application(ep, target, first_firing, rule_for, min(at, now), cuts)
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
        "series_statement": series_covers,
        "logs": logs,
        "recent_changes": changes,
        "recent_changes_truncated": configuration_cut or ddl_cut or deployments_cut or changes_cut or incomplete,
        "recent_changes_coverage": coverage,
        "blocking_sessions": blocking,
        "first_symptom": {"time": fmt_precise(symptom), "statement": locks.symptom} if symptom else None,
        "related_alerts": related,
        "related_alerts_statement": RELATED,
        "application": application,
        "runbook": runbook,
        "inventory": inventory,
        "redactions": 0,
        "notes": notes,
    }
    if sequences is not None:
        event["sequences"] = sequences
    if wal_writers is not None:
        event["wal_writers"] = wal_writers
    # redaction, once, over the whole finished tree (every string and key; times and the schema version excepted)
    redactor = Redactor(oracle=is_oracle(scope))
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
            event = build_event(ep, args.lab, name, instance, parse_time(when), now, args.history_from, args.cluster)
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
    p.add_argument("--cluster", default="", help="obenhub.cluster.name of the alert; empty = any")
    p.add_argument("--at", help="RFC 3339 time at which the alert group was firing")
    p.add_argument(
        "--history-from", help="RFC 3339 time: recent_changes holds nothing older; not after the first firing"
    )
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
        args.history_from = parse_time(args.history_from) if args.history_from is not None else None
        if retro:
            return run_suite(ep, args, now)
        at = parse_time(args.at)
        event = build_event(ep, args.lab, args.alertname, args.instance, at, now, args.history_from, args.cluster)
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
