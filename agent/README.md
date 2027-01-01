# agent

The generic parts of the LLM layer ([ADR 0012](../docs/adr/0012-llm-layer.md)). What runs today is the
diagnosis event.

obenhub calls no model. The agent and its evaluation live in the repository `obenhub-sre`, private for now. What
`eval/` keeps is what belongs to the labs: the answer keys of the slice1 scenarios (`answers/`), which `obenhub-sre`
reads, and a check without a model that the evidence for each of their facts is in the backend (`evidence.py`, for each
fact a query, a recorded gap, or `advice`, which no telemetry shows, in `evidence.json`; `mise run agent:eval-evidence`).

## The diagnosis event

`obenhub.diagnosis/v1` is one JSON document per alert group: the alerts as Alertmanager sent them, the rule
expression and its series over the window, PostgreSQL log lines of the same target (WARNING and above, plus the LOG lines about lock waits and
deadlocks that `log_lock_waits` writes: `process N still waiting for`, `acquired`, `failed to acquire`,
`avoided deadlock for`, `detected deadlock while waiting for`; for an Oracle target see
[Oracle targets](#oracle-targets)), the
changes (`recent_changes`: configuration-change log lines of the target, the DDL log and the change records of the cluster, see below) and what they cover (`recent_changes_coverage`), the blocking and waiting sessions (`blocking_sessions`: the newest run
of each instance of the lock records of `packs/postgresql/queries-locks.yaml`, for an Oracle target of
`packs/oracledb-dg/queries-locks.yaml`, in the whole cluster, from 5 minutes before the first firing to 60 s after it, without runs more than 60 s older than the newest one, at most 20
sessions, blockers first; `truncated` when the records or this cap left something out; a PostgreSQL session with
when it was opened and whether over the local socket or from which address, `connected_at` and `connected_from`,
from `pg_stat_activity`; PostgreSQL shows no operating-system user and connection logging is not collected: it
names one only under peer or ident, and costs a log line per connection at the least, from 18 on with
`log_connections = 'authentication'`, about 0.43 KB of jsonlog, and three lines, 1.1 KB, with every aspect or
before 18), for
`PostgresSequenceNearExhaustion` only the names of the sequences (`sequences`: the newest reading of
`packs/postgresql/queries-sequences.yaml` of the instance, per database of the alerts, from 15 minutes before the
first firing to 60 s after it, with its time; `statement` says so when there is no record), for `PostgresWalSpike`
only the statements that wrote the WAL (`wal_writers`: the difference between two readings of
`packs/postgresql/queries-wal.yaml` of the instance, at the first firing and the rule's `for:` before it, exact only
over the same entries of `pg_stat_statements` and else a lower bound, at most 10,
each with its share of `postgresql.wal.written`; `statement` says what the readings miss and when they cannot tell), the other alerts of the window, the runbook section of the alert,
the matching inventory entry and what the applications report about their requests (`application`,
see [Requests](#requests)). Secrets from outside the repository are masked (see Redaction below) and counted in `redactions`. The schema is `event/schema-v1.json`; the caps (20 series, 240 points, 50 log
lines, 50 changes, 20 sessions) are in the schema and every cut sets a `truncated` flag.

For a PostgreSQL target whose cluster has neither a `system.filesystem.usage` series nor a kubelet series of a
data volume (`k8s.volume.available` of CloudNativePG's volume `pgdata`; not every storage driver reports it) in the
window, `notes` says so (slice1 has none: its data directories are Docker
volumes on the host's root filesystem, which the [box target](../targets/box) watches).

### Log entries of a pgBackRest alert

Two sources, WARN and ERROR only: pgBackRest's own log files
([add-on](../packs/pgbackrest/README.md#log-records)), searched from 3 days before the first firing, because a
backup fails up to the alert's age limit (26 h by default) before the alert; and what `archive_command` wrote to
the standard error of the cluster's servers, in the event's window. Where the alert names a stanza, of pgBackRest's
files only those of that stanza (`<stanza>-<command>.log`) and those whose name gives no stanza
(`stanza_unmatched`) are searched. Each line has its `instance`, and its `file` and `host` where the record names
them. The lines are the newest; the newest ERROR of a backup and the newest WARNING have a place each, and of the
50 places `archive_command` gets at most half while pgBackRest has entries for the rest. A backup that succeeds
without a warning leaves no entry, so an older ERROR may be resolved: `statement` says so, with the time of the
last completed backup where the event's series hold its age. `statement` says for each source the period searched,
and claims a search only when an entry of the source is stored in the 7 days of logs before the window's end;
else that it is not known whether the source is collected. `reports` is that of pgBackRest's own files.

`series_statement` and `related_alerts_statement` say what was searched for these two lists and what an empty one
means. The related alerts are those of every target in the log store, by the time of their notifications, without
Watchdog and the alerts that have the name and the instance of this one, on whatever cluster.
`logs` and `blocking_sessions` carry `reports` and `statement`, so that an empty list is not read as "nothing there":

- `logs.reports`: a log line of the target is stored from 1 hour before the first firing on. For a PgBouncer or etcd
  alert this builder searches no log (`query` is null). A host, Patroni or CNPG instance manager alert
  searches the PostgreSQL log of its instance. A pgBackRest alert is searched as
  [below](#log-entries-of-a-pgbackrest-alert).
- `blocking_sessions.reports`: lock records exist only while a wait is over 10 s and have no heartbeat (Oracle: a
  wait on another session, and the records are written by the primary only), so it is true
  only when a record of the cluster is stored in the 7 days before the window's end. False means that nothing was
  reported, not that nothing blocked; true does not show that records were collected around the alert.

`first_symptom` is the earliest start of a lock wait in those runs (Oracle: of any wait on another session outside the
wait class `Idle`), null when there is none. With
it every entry of `recent_changes` has `recorded_after_first_symptom`: true when its time is over 10 s later. A wrong
true would clear the change that caused the trouble, so doubt reads false:

- It is the start of a wait, not of the blocking transaction: a change made while that transaction was already open
  can be what made the others wait.
- Runs over 60 s older than the first firing and waits from before the window do not count.
- The 10 s cover the rounding of wait ages and small clock differences; a deploying system whose clock is further
  ahead than that is not caught, nor is a wait inside the window that has nothing to do with the alert.

`event/build.py` only reads: VictoriaMetrics, VictoriaLogs and the vmalert rules API over HTTP, plus the
repository files (runbooks, `lab/<lab>/targets.json`). The alerts come from the Alertmanager notifications the
lab stores in VictoriaLogs. Endpoints default to the slice1 ports and are set with `VM`, `VL`, `VMALERT` and
`VMALERT_LOGS`. In single mode an endpoint that does not answer ends the run with exit code 2 and no output; retrospective mode is
described below.

One alert group, firing at a given time:

```sh
mise run agent:event -- --lab slice1 --alertname PostgresBlockedSessions --instance pg-primary \
  --at 2026-12-21T01:11:00Z --out event.json
```

`--cluster` names the alert's `obenhub.cluster.name`: without it, the same alert of another cluster that fires at that
time is in the event too.

Every expected alert of a recorded suite, one file per alert (`DIR/<scenario>-<alertname>-<instance>.json`) and one
summary line per event on stdout. `DIR` must be new or empty (otherwise exit 2) and is created with the first event (a suite in which nothing can be
built leaves no directory). An alert that was never detected or
has no stored notification is reported as `built: false` and the exit code is 1; an endpoint failure stops the run
with exit 2 and the events written before it stay:

```sh
mise run agent:event -- --lab slice1 --runs lab/slice1/results/runs.jsonl \
  --suite slice1-20261211T093720Z-adbab52 --out /tmp/events
```

`event/results/` keeps that summary for the full suites of 2026-12-25 (commit c89d3ff), rebuilt on 2026-12-26 with
the builder at e19fcf5: every alert slice1 (51) and oracle (57) expected gave an event that validates. For another
lab than slice1 set `VM`, `VL`, `VMALERT` and `VMALERT_LOGS` to its ports.

The window starts at the first firing time minus the larger of 30 minutes and the rule's `for` plus 15 minutes,
and ends 10 minutes after the resolution (the build time while the alert still fires). VictoriaLogs keeps about
7 days, so a suite older than that finds no notifications and its events are reported as not built.

### Events of the delivered alerts

On slice1 the container `event-watch` ([watch.py](event/watch.py)) builds one event file per notification with new
alerts, a minute after it and without a model. It reads the notifications that Alertmanager's webhook stores in
VictoriaLogs. An alert is one fingerprint and start time, so repeats make no file, and new alerts of one group that
arrive together share one (22 files for 36 alerts on 2026-12-26); `Watchdog` and the harness's
`ObenhubSinkProbe` are left out. Its volume `events` holds the files and `deliveries.jsonl`, one line per event (alert name,
instance, cluster, the alerts, time of the notification, size, build time, the git blobs of the builder's files, or the error when the build failed for about two and
a half hours). `lab:down` deletes the volume: copy the files out first.

```sh
docker exec obenhub-slice1-event-watch cat /events/deliveries.jsonl | jq -r .alertname | sort | uniq -c | sort -rn
docker cp obenhub-slice1-event-watch:/events/events /tmp/slice1-events
```

Tests: `mise run agent:event-test` (a fake VictoriaMetrics, VictoriaLogs and vmalert; no docker). Events are
checked against the schema with `check-jsonschema`, which `mise.toml` pins.

## Oracle targets

An Oracle alert reads the text alert log (`packs/oracledb-dg/otelcol.yaml`) where a PostgreSQL target reads its
server log; every other target is read as described above. An alert is Oracle when its `service.name` label is
`oracledb`. Many rules aggregate that label away; then the service is that of the alert's instance in
`lab/<lab>/targets.json`, without an instance the one service all targets of its cluster share there, and when that
finds nothing `oracledb` if the rule's file name starts with it. `target` keeps the alert's labels; a note says what the service
was inferred from.

- `logs`: the alert's database, or every database of the cluster when the alert names no instance; `instance` of a
  line says which. Every `WARN` and `ERROR` entry (those with an `ORA-` code) and the `INFO` entries that
  match `ORACLE_DIAGNOSTIC` in `event/build.py`, where each pattern says whether it was seen in the lab. `severity`
  is `severity_text` (counted under the key `error_severity`), `state_code` the first `ORA-` code. When more than 50
  match, `WARN` and `ERROR` come first and the newest `INFO` fill the rest.
- `recent_changes` (source `oracle_alert_log`): the statements the alert log recorded that change configuration or
  state (`ORACLE_CHANGE`), of every database of the cluster, because an alert of a standby often has its cause on the
  primary; `instance` names the database. A statement that an alert log has several times is one entry with its
  `occurrences` and the time of the last one, counted separately up to the first firing and after it (`first_time`,
  the time of the first one read, is there when there are several, and decides `recorded_after_first_symptom`); at most
  1000 log entries are read. Over the cap the newest 25 up to the first firing stay (fewer when change records need the
  room), then the others up to it that occurred least often, because the broker repeats its own at every role change,
  and last those after it. The log does not mark the end of a statement, so a message line can follow one.
  Standby redo logs that a role change only advises to add are not listed. The 24 hours, the cap and the redaction are those of the other sources, and
  Oracle events have further rules (see Redaction). `reports` is true when an alert log line of the alert's database
  (of any database, when the alert names none) is stored from 1 hour before the first firing on; the statement says what the alert log does not record.
- `blocking_sessions`: the lock records of the primary (`packs/oracledb-dg/queries-locks.yaml`), read by the same
  rules as PostgreSQL's with one exception: the alert's own instance keeps no run that is over and is not listed first,
  because only a primary writes, so an old run of an instance that is a standby now is over. `pid` and `blocked_by` are SIDs, `database` is the container, `application` the session's
  module (else its program), `state` its status. A session also has `serial`, `object_id`, `root_blocker` and
  `previous_statement` (true: the statement is the last one the session ran, not one that is running); PostgreSQL
  sessions have none of the four, Oracle sessions no `lock_clause`. The record's `none` is null; `blocked_by` of a
  blocker row is empty. No record can mean that no wait on another session was over 10 s, or that the installation
  lacks the grant or the receiver: the `statement` says so. On RAC a blocker of another instance is not told apart
  (not tried). The activity samples (`queries-activity.yaml`) are not read, as PostgreSQL's are not.

The other caps keep the newest entries: `truncated` or `recent_changes_truncated` says so, and an older line or change, such
as the statement or shutdown that began the incident, may be missing.

## Change records

A contract for what the team deploys, in any tool: one log record per change, in the same VictoriaLogs.

- Body: a sentence with component, version, author and summary.
- `obenhub.cluster.name` (and `service.instance.id`) of the database the change concerns.
- `obenhub.change.applied_at`, ISO 8601 with an offset or `Z`: when it was applied. The record's own time may be later
  (the time it was collected) and is not read as the time of the change.
- `obenhub.change.component`, `.version`, `.previous_version` (the component's version before the change; empty when the
  source does not know it), `.author`, `.link`; `deployment.id`, the change's id in the team's tool.

The source **sends a whole period again at every poll**, and **from the same read** one heartbeat record, also when the
period has no change: `obenhub.change.heartbeat`, the same cluster, `obenhub.change.period_start` (the start of the
period, in the form of `applied_at`), `.period_count` (how many changes the period has) and `.period_truncated`
(`true` when a row limit left some out). The heartbeat has no `applied_at` and is not a change. Resending is what makes
a lost batch or a late commit come back; one read is what makes a failing query stop the heartbeat. A heartbeat still
does not prove that every record was stored, so the event compares `period_count` with the change records stored with
the heartbeat: the records of one read have the same record time. One source per cluster: the event cannot tell two
apart. A planned change is not sent before it is applied.

`deployment.id` is from the semantic conventions (`model/deployment/registry.yaml` at v1.46.0, development). That
release has no deployment or change event (the `events.yaml` files of `model/`), and `service.name` and
`service.version` describe the emitting service, so the rest are this project's names (ADR 0006).

The one source that runs is Acme's change table: one statement of the Collector's `sql_query` receiver every 30 s,
the last 48 hours, at most 100 changes ([lab/acme/orders/otelcol.yaml](../lab/acme/orders/otelcol.yaml)). The same
record sent twice is one entry, also when only its previous version differs: the record collected last decides, an
empty value included.

The event takes changes from 24 hours before the first firing to the window's end: the change records of the whole
cluster by `applied_at` (the newest 1000 distinct records are read; `recent_changes_truncated` when that or the cap
cut something), configuration changes of the alert's instance, and the DDL log of the cluster (below). The list is
newest first and holds at most 50 entries: the places go to the sources in turn, so each keeps at least its newest 16,
and 25 when only two have entries. `recent_changes_coverage` gives for each source the period searched and
`reports`, judged by the logs up to the window's end: for the configuration, a PostgreSQL log line of the target from
1 hour before the first firing on (an idle server can read as not visible); for deployments, a heartbeat from 2 minutes
before the first firing on. The statement gives the time of that line or heartbeat, and says when the newest heartbeat
reports a cut period or more changes than were stored with it, or a period that starts after the one searched (an alert
that has fired for over a day); `recent_changes_truncated` is then true as well. An alert with no cluster and no instance searches nothing.
`--history-from TIME` starts the search of every source at TIME when that is later than the 24 hours, and the coverage
names that start; no other section changes, and a TIME after the first firing is refused (a lab run uses it to leave out earlier runs).

## Requests

What users notice, from any application that reports its HTTP server metrics the OpenTelemetry way, in the same
VictoriaMetrics:

- The histogram `http.server.request.duration` of semantic conventions v1.46.0 (stable); only its count is read.
  Cumulative temporality, with every series sent at every export, at least every 90 s.
- Resource attribute `obenhub.cluster.name`: the database cluster whose alerts it belongs to (the application's choice,
  not part of the semantic conventions). `service.name`, `service.namespace` and `service.instance.id` name it; the
  last is needed as soon as there are two processes: their counters would fall into one series, and its rates mean nothing.
- Attributes `http.request.method` and `http.route`; a request with `error.type` is an error.

`application` holds, per service (at most 5) and route (at most 10, stopped ones first): requests a second and the
share of errors in the 2 minutes up to the event's time and in the 5 minutes up to the first firing, and the usual
rate (below). A service's rate
is the sum over its instances. `no_request_since`: the last report in which the count grew, when every instance
that still reports has a later one without growth. `stopped`: 5 or more requests were to be expected between then
and the last report, by what ran before the alert (the median of the hour before it; without that, the 5 minutes up
to the first firing; when that is 0, the rate before they stopped) or by the usual rate where that is larger. The usual
rate of an earlier day only adds: it takes no stop away and answers nothing where the rest cannot (null stays null).
The statement names the rate used, and says when at this time yesterday or a week ago there were too few requests,
because the stop may be usual then. While a process is replaced a rate can read up to twice too high. A request is counted when it ends, so hanging requests are in no number, and the 2 minutes can
still hold requests from before they stopped. A null is not zero: nothing or too little was reported, and
`statement` says so.

A series that appears in a process that was already reporting (the first 503) counts from zero; the first value of
any other series is not counted, and a counter that starts again counts from zero.

The usual rate is the rate in the same 5 minutes as `before_firing`, 24 hours earlier; 7 days earlier where yesterday
has none; and only where neither has one, the median of the 5-minute rates in the hour before the first firing minus
the rule's `for:`. `usual_from` says which; `usual_yesterday` and `usual_week_ago` give both days, so that they can
disagree in the open: an average of the two would be a rate that no window had. The window of `before_firing` is
shifted and not the whole hour, because a load that changes with the clock gives yesterday's hour the same mix of two
levels as today's.

A day counts when the service's reports cover 90 % of the window and it holds 5 or more requests; fewer can mean that
nothing ran or that requests hung. A day is null when its reports cover less than that: the application did not
report then, or the store keeps less than that far back (no error). A process replaced inside the window (a new
`service.instance.id`) also drops the day at a 60 s export interval, the SDKs' default (at 10 s only when nothing
reported for about 30 s). Not detected: a day on which a fault or an unusual load
left part of the traffic, a weekend or holiday beside a working day (the value of a week ago is there to compare), and
a step of the load that comes some minutes earlier or later than the day before. The rate is of the clock time of the
first firing, also in an event built hours later, whose `last` is of another time of day.

## DDL log

Source `postgresql_ddl_log`, PostgreSQL targets only: the statements the servers of the cluster logged with
`log_statement = ddl` or more (slice1, pgha and k8s set `ddl`), whole query strings, so one entry can hold several statements and a
`SELECT` before the DDL one. Which commands count is `GetCommandLogLevel` in `src/backend/tcop/utility.c` (read at
REL_19_0); `TRUNCATE`, `VACUUM`, `ANALYZE`, `REINDEX` and `DO` do not, and `EXPLAIN` only with `ANALYZE` on. Query
strings whose DDL only creates temporary objects are left out. An entry says instance, database and user, and `author`
is the database user; the same text again (same server, database and user) is one entry with `occurrences`, the time of
the last one and `first_time`, counted separately up to the first firing and after it; lines that the Collector cut stay apart, because what is gone can
differ. A name with other characters than letters, digits and `_.@-` reads `(name withheld)`. The time is
that of the log line. The source reads the jsonlog field names (`user`, `dbname`, `session_id`, `line_num`,
`statement`); the cnpg pack [renames](../packs/cnpg/README.md#log-records) CloudNativePG's to them.

The log is read twice, up to the first firing and after it, the newest 1000 lines each, so that later statements cannot
push out the cause; lines that only create a temporary object or insert rows (no `;` before their end) are left out of
the reads. A read that hits the limit sets `recent_changes_truncated` and the coverage says so.

PostgreSQL logs the line before the statement runs, so one still running or waiting for a lock is listed already. An ERROR, FATAL or PANIC line of the same session with the same
query string says that the newest such line before it failed, and that entry is left out: a failed rename did not
change anything. An error with SQLSTATE `25P02` (transaction aborted before) counts only on the line right after the
statement's (simple protocol: logged, then refused); the extended protocol refuses at parse and logs no statement. A query string with `COMMIT` or `END`, a `CONCURRENTLY` statement and a
`CLUSTER` or `REPACK` of everything can leave a part behind: it stays and says that it ended in an error. A statement
that the Collector cut before a secret (`***[cut]`) always stays, is never judged as failed, and sets `recent_changes_truncated`.
A transaction rolled back later is not detected, and neither is DDL inside a function or a `DO` block. Entries up to
the first firing go first into the 50 places. `reports` is true only when a DDL line of the cluster is stored in the
period searched: `log_statement` is not collected, so without one the event says that it is not known whether it is on.

The line holds the statement as written. The Collector fragments of the postgresql and cnpg packs (and so the labs)
cut the text of PostgreSQL
records after the first word that holds `password`, `passwd` or `secret`, or after `://`, and writes `***[cut]`. It
looks for the word in the SQL of `statement`, `execute` and `duration` lines (not in the statement name), in pgaudit's
`AUDIT:` and auto_explain's `plan:` lines, in the value
of a parameter-change line (the whole value of a custom setting such as `app.password`) and in the attributes
`statement`, `internal_query`, `context`, `detail` and `hint`. DDL behind the cut is not seen, but the entry says that
it was cut. Not caught: a secret in a statement with none of these words before it (an option of a foreign server with
another name, a parameter in `detail`), a word written with escapes (`U&"p\0061ssword"`), the text of an error message
in the body (a syntax error that quotes the literal) and the server's own log file. A log line longer than the Collector's limit (1 MiB; 100 KiB on CloudNativePG, `max_log_size` 102400) is split by
the Collector, does not parse and becomes `unparsed log line ***[cut]`: it and its DDL are not seen. The cut covers the
server log pipelines, not the statement text of the lock, activity, WAL and top-query records (the WAL records cut
their own in SQL). The event's redaction and literal
masking apply as to other log text.

## Redaction

ADR 0012, decision 9. One pass over the finished event, before it is written. Scanned (every string and every
object key): `alerts` (labels, annotations), `target`, `series` labels, `logs` (lines, counts and `query`, which
interpolates alert labels), `recent_changes`, `recent_changes_coverage`, `sequences`, `wal_writers`, `blocking_sessions`,
`related_alerts`, the statements of `series` and `related_alerts`, `application` (service and route names, query,
statement) and `notes`. Not scanned, because the text is the
repository's or a time: `rule`, `runbook`, `inventory`, the schema version, the lab name and the time fields. A log
message or change line longer than 4096 characters is cut there (marker `…[cut]`, a note in `notes`) before it is
scanned. Three rules:

- Keyword: `password`, `pwd`, `secret`, `token` or `authorization` (any case), as a word or the end of one
  (`PGPASSWORD`, `sslpassword`, `db_password`; `secret_key` and `password_hash` do not match), followed by a gap of
  spaces, `/* */` and `--` comments and the words `ENCRYPTED` or `UNENCRYPTED`, and then a value start: `=`, `:`,
  `'`, `"`, `E'`, `U&'`, `$$` or `$tag$`. From the value start to the end of the whole string is replaced by
  `***`. A word that contains a keyword and stands in double quotes is an identifier and stays (`column "db_password"
  does not exist`, `SELECT "password" "alias"`), except as a JSON key that ends in the keyword (`"password":`,
  `"db_token":`). `Key (password)=(value) already exists` masks the value after `)=(`. `password authentication
  failed for user "x"`, `parameter "password_encryption" changed to ...`, `PASSWORD NULL`, `password $1` and a
  keyword followed by a comment and then ordinary text stay.
- Key: when an object key (label, annotation or series label name) contains a keyword at all, its whole value is
  replaced.
- URL: in `scheme://user:password@host` the password, up to the last `@` before the first `/`, `?`, `#` or
  whitespace, is replaced by `***`.

A multi-line message is masked from such a header (`authorization: <redacted>`, as pgBackRest prints a failed
request) to its end, so an error code after it is lost.

Addresses are not masked: `blocking_sessions[].connected_from` is the client's address as `pg_stat_activity` has
it, like the addresses in log lines. The rules are for secrets (ADR 0012, decision 9: "No secrets in prompts"),
and where a session came from is what the field is there to say. Where a client address is personal data, leave
the lock records' `network.peer.address` out (the header of `packs/postgresql/queries-locks.yaml`).

A statement of `blocking_sessions` that was cut (200 characters long) and ends inside the user-info of a URL, before
the `@`, is masked from the password to the end.

Every event also masks, to the end of the string, what follows `IDENTIFIED BY` (`VALUES` kept; comments or no space
between the words and the value). Oracle events also mask `WITH SECRET`, `ADD SECRET` or `UPDATE SECRET`; and the password of a connect
string `user/password@target`, where the user does not follow a path character. Not covered: `user/password` without
`@`, a proxy user `user[client]/password@`, and a connect string that lost its `@` to the 4096-character cut.

The rules are fail-safe, not complete. Not covered: forms without a trigger
(`password("S")`), keyword prefixes (`secret_key=`, `password_hash=`), other names (`pw=`, `pass=`, `passwd=`,
`apikey=`), an identifier-quoted keyword followed by a value (`"password"="S"`), percent-encoded values, a
user-info without a scheme (`user:pw@host`) or with whitespace in it, zero-width characters and NUL between the
keyword and the value, a value that follows its column name elsewhere (`name,password VALUES`), JSON-escaped quotes
(`\"password\":`), an unterminated comment before the value, and secrets with no keyword at all. Accepted
over-masking, because the trigger matches ordinary text: `Token "abc" is invalid`,
`SET SESSION AUTHORIZATION 'app'`, `WHERE token = 'abc'`, `the password: is rotated ...`, `Token: x`.

### Literals in statement text

After those rules, `event/sqlmask.py` replaces string literals, numbers and comments with `?` (PostgreSQL and Oracle
quoting; identifiers, `$1` and, in Oracle events, `:name` stay). The length or precision of a simple cast
(`::numeric(10,2)`, `CAST(x AS varchar(20))`) stays; in other forms it is masked too. It reads the whole of
`blocking_sessions[].statement` and `wal_writers.entries[].statement`, and in `logs.lines[].message` and `recent_changes[].message` the statement regions it
finds by pattern:

- A region starts after `statement:`, `query:`, `query text:`, `parameters:`, `SQL statement "`,
  `SQL expression "`, `signalled during:`, `execute NAME:`, a deadlock's
  `process N:`, a `duration:` parse, bind or execute, or Oracle's `SQL statement below ...:`, and at a line that
  begins like a SQL command (`event/sqlmask.py` lists them). In the message of a change record, which is prose, such a
  line needs a whole SQL shape, such as `UPDATE t SET c =`.
- It ends at a line with a `DETAIL:`, `HINT:`, `CONTEXT:`, `STATEMENT:` or similar prefix or a `process N:`, in Oracle
  events also at an `ORA-` line (only there after `SQL statement below`), and for `SQL statement "` at the last quote
  before such a line or the end.
- An unterminated literal, comment or quoted identifier is replaced to the end of its region, and so is, with
  `standard_conforming_strings` possibly off, a plain string with a backslash before a quote. After such a region the
  text up to the next one is replaced, and so is a next one that does not begin with a SQL command or is not complete.
- A statement with a character the lexer does not know is replaced whole by `[statement not readable: replaced]`.
- `ALTER SYSTEM`, `SESSION`, `DATABASE`, `ROLE` and `USER ... SET` keep their values up to `;` or the end of
  that line, unless the statement has a user mapping, `OPTIONS` or a password-like name (`password`,
  `passwd`, `pwd`, `secret`, `token`, `passphrase`, `credential`, `api_key`; `password_encryption` is not one). A
  secret in a parameter with another name stays.
- Outside the regions, only what stands between the parentheses of `Key (...)=(...)` and
  `Failing row contains (...)` is replaced.

`redactions` counts what either step replaced. Not replaced: values that an error message quotes outside a statement
(`invalid input syntax for type integer: "x"`), identifiers (a secret written as a name), a statement inside a sentence
without a marker (a change record that says `ran: ALTER ...`), lines before a region that no rule above matches, and
annotations, labels and notes. A literal that is cut and then followed, with no marker between, by another statement
can leave words of that statement readable. The raw text stays in the log store.

## Not in v1

DDL inside functions and `DO` blocks and on servers that do not log it ([DDL log](#ddl-log)), deployments that no change record holds (`recent_changes_coverage` says so in the event) and the live
webhook mode: the event is built on demand, not when Alertmanager notifies. Section 7 of
[the roadmap](../docs/roadmap.md) has the item for the standing loop.
