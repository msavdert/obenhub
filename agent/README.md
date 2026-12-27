# agent

The generic parts of the LLM layer ([ADR 0012](../docs/adr/0012-llm-layer.md)). What runs today is the
diagnosis event.

## The diagnosis event

`obenhub.diagnosis/v1` is one JSON document per alert group: the alerts as Alertmanager sent them, the rule
expression and its series over the window, PostgreSQL log lines of the same target (WARNING and above, plus the LOG lines about lock waits and
deadlocks that `log_lock_waits` writes: `process N still waiting for`, `acquired`, `failed to acquire`,
`avoided deadlock for`, `detected deadlock while waiting for`; for an Oracle target see
[Oracle targets](#oracle-targets)), the
changes (`recent_changes`: configuration-change log lines of the target and the change records of the cluster, see below) and what they cover (`recent_changes_coverage`), the blocking and waiting sessions (`blocking_sessions`: the newest run
of each instance of the lock records of `packs/postgresql/queries-locks.yaml` in the whole cluster, from 5 minutes
before the first firing to 60 s after it, without runs more than 60 s older than the newest one, at most 20
sessions, blockers first; `truncated` when the records or this cap left something out), for
`PostgresSequenceNearExhaustion` only the names of the sequences (`sequences`: the newest reading of
`packs/postgresql/queries-sequences.yaml` of the instance, per database of the alerts, from 15 minutes before the
first firing to 60 s after it, with its time; `statement` says so when there is no record), the other alerts of the window, the runbook section of the alert
and the matching inventory entry. Secrets from outside the repository are masked (see Redaction below) and counted in `redactions`. The schema is `event/schema-v1.json`; the caps (20 series, 240 points, 50 log
lines, 50 changes, 20 sessions) are in the schema and every cut sets a `truncated` flag.

`series_statement` and `related_alerts_statement` say what was searched for these two lists and what an empty one
means. The related alerts are those of every target in the log store, by the time of their notifications, without
Watchdog and the alerts that have the name and the instance of this one, on whatever cluster.
`logs` and `blocking_sessions` carry `reports` and `statement`, so that an empty list is not read as "nothing there":

- `logs.reports`: a log line of the target is stored from 1 hour before the first firing on. For a PgBouncer, etcd or
  pgBackRest alert this builder searches no log (`query` is null). A host, Patroni or CNPG instance manager alert
  searches the PostgreSQL log of its instance.
- `blocking_sessions.reports`: lock records exist only while a wait is over 10 s and have no heartbeat, so it is true
  only when a record of the cluster is stored in the 7 days before the window's end. False means that nothing was
  reported, not that nothing blocked; true does not show that records were collected around the alert.

`first_symptom` is the earliest start of a lock wait in those runs, null when there is none (always for Oracle). With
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
instance, the alerts, time of the notification, size, build time, or the error when the build failed for about two and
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
  `occurrences` and the time of the last one, counted separately up to the first firing and after it; at most
  1000 log entries are read. Over the cap the newest 25 up to the first firing stay (fewer when change records need the
  room), then the others up to it that occurred least often, because the broker repeats its own at every role change,
  and last those after it. The log does not mark the end of a statement, so a message line can follow one.
  Standby redo logs that a role change only advises to add are not listed. The 24 hours, the cap and the redaction are those of the other sources, and
  Oracle events have further rules (see Redaction). `reports` is true when an alert log line of the alert's database
  (of any database, when the alert names none) is stored from 1 hour before the first firing on; the statement says what the alert log does not record.
- `blocking_sessions`: nothing records blocking sessions of Oracle, so nothing is searched: `query` is null,
  `sessions` is empty, `reports` false and `statement` (also in `notes`) says so.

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
cut something), configuration changes of the alert's instance. Both are newest first, at most 50 together (a burst of
one source leaves the other at least 25). `recent_changes_coverage` gives for each source the period searched and
`reports`, judged by the logs up to the window's end: for the configuration, a PostgreSQL log line of the target from
1 hour before the first firing on (an idle server can read as not visible); for deployments, a heartbeat from 2 minutes
before the first firing on. The statement gives the time of that line or heartbeat, and says when the newest heartbeat
reports a cut period or more changes than were stored with it, or a period that starts after the one searched (an alert
that has fired for over a day); `recent_changes_truncated` is then true as well. An alert with no cluster and no instance searches nothing.

## Redaction

ADR 0012, decision 9. One pass over the finished event, before it is written. Scanned (every string and every
object key): `alerts` (labels, annotations), `target`, `series` labels, `logs` (lines, counts and `query`, which
interpolates alert labels), `recent_changes`, `recent_changes_coverage`, `sequences`, `blocking_sessions`,
`related_alerts`, the statements of `series` and `related_alerts`, and `notes`. Not scanned, because the text is the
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
`blocking_sessions[].statement`, and in `logs.lines[].message` and `recent_changes[].message` the statement regions it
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

## Evaluation (L2)

ADR 0012, decision 7. `eval/` runs HolmesGPT 0.50.0 (`uv tool install --python 3.13 holmesgpt==0.50.0`) against the
slice1 fault scenarios and grades what it names. One execution (`eval/run.sh SCENARIO REPEAT`, `mise run agent:eval --
SCENARIO REPEAT`) starts the scenario from the main checkout with `HOLD_AFTER_DETECT`, waits for the expected alerts,
builds the diagnosis event of each, and while the fault is held runs six agents (fewer with `MODELS`) one after another in a shuffled order
(seeded by scenario and repeat): three models (Haiku, Sonnet, Opus 5.5) times two arms. Prompt, identical for all: a
neutral question ("name the root cause: which object or setting, why, with the evidence you used"), the active alerts
of the scenario from Alertmanager as JSON, and for the `event` arm the diagnosis events. Nothing names the scenario.
The agent has `eval/holmes.yaml`: VictoriaMetrics, VictoriaLogs and a SQL toolset on a read-only role; the shell,
docker, helm, Kubernetes and internet toolsets are disabled.

Five further scenarios have no single obvious cause: `double-wal` (two faults at once), `pool-lock` (PgBouncer alerts
with a row lock behind them), `dropped-index` (in the rounds below no alert, only "slow since HH:MM"),
`planned-import` (a real alert with a harmless cause) and `permission-revoked`. `double-wal`, `pool-lock` and
`planned-import` live in `lab/slice1/scenarios/hard/` and are not in the lab's suite; `dropped-index` joined the suite
on 2026-12-24 with two alerts of its own, so its key no longer says that none is firing and new results do not compare
with the old ones. Their answer keys set `question:` (all five ask for the causes and what should be done) and
`pool-lock` sets `page:`, so that only its two PgBouncer alerts are shown. Without an alert there is no alert JSON and
no event arm. Their results are in [round `hard`](#five-hard-scenarios), not in the first matrix.

The judge (`eval/judge.py`, claude-opus-5-5 through the Messages API) sees only the answer key
(`eval/answers/<scenario>.yaml`, facts checkable in the scenario script, each with its line) and the final answer text.
A run's score is the share of facts met; `root_cause_correct` is the judge's verdict on the main conclusion. One line per
run goes to `eval/results.jsonl` (the answer text stays in the run directory, its sha256 is in the line).

Two rules keep the harness out of what the agent reads. The role has `log_min_messages`, `log_min_error_statement` =
`panic` and `log_statement` = `none`, so the agent's own errors (a missing extension, a permission denied) never reach
the PostgreSQL log, which feeds the diagnosis events of the same and the next executions and the logs toolset;
`run.sh` sets them as superuser and checks them in `pg_db_role_setting` before every execution. And before the events go
into the prompt, `run.sh` removes the "Seen in the lab: ..." block from the runbook text, which lists scenario names,
and replaces every `lab/<lab>/scenarios/<file>` and `lab/scenarios/<file>` path with `[lab script]` (`event-<alert>.json` is the raw event,
`event-<alert>.sent.json` what the agent got). If the scenario name, "Seen in the lab" or a `scenarios/` path is still in
the text sent, `run.sh` stops before any agent runs; the `event_leak` flag of a row is true only for an event-arm run
that saw such text (the tools arm never sees an event). The object names the scenarios create (`obenhub_seq_exhaust`,
`obenhub_retain`, ...) stay and are a known partial giveaway.

Setup, once per evaluation. The password is a random string written to `~/work/obenhub-runs/l2/agent-db.pass` (mode 600,
outside the repository, e.g. `umask 077; openssl rand -hex 16 >agent-db.pass`) and used as `<random>` below; `run.sh`
passes it to the checks through `PGPASSWORD`, never in an argument list. The role, the proxy and the password file are
removed after the evaluation.

```sh
docker exec -i obenhub-slice1-pg-primary psql -U postgres -X <<SQL
-- keeps the password out of pg_stat_statements; accepted without the extension too
SET pg_stat_statements.track_utility = off;
CREATE ROLE obenhub_agent LOGIN PASSWORD '<random>' CONNECTION LIMIT 3;
GRANT pg_monitor TO obenhub_agent;
ALTER ROLE obenhub_agent SET default_transaction_read_only = on;
ALTER ROLE obenhub_agent SET statement_timeout = '10s';
SQL
docker run -d --name obenhub-l2-pgproxy --network obenhub-slice1_mon -p 127.0.0.1:15432:5432 alpine/socat:1.8.1.3 \
  tcp-listen:5432,fork,reuseaddr tcp-connect:pg-primary:5432
```

The role is read-only by default setting only (a client can override it), so it holds `pg_monitor` and nothing more; the
SQL toolset connects to the database `app`, where the lab's tables and sequences are, and sees sequence names and types
but not their values (no sequence privilege).

The whole matrix, 15 executions (repeat 1 of the five scenarios, then repeat 2, then 3), is `eval/matrix.sh`, started
detached under one `opwith`: `setsid nohup opwith obenhub-llm agent/eval/matrix.sh >matrix.log 2>&1 &`. It adds up the
model spend (agent and judge, `SPEND_BASELINE` for what was spent before) and stops before the next execution when
`SPEND_LIMIT` (20 USD) could be exceeded, when an execution fails, or when `STOP` exists in the run directory. It does
not remove the role or the proxy.

The matrix that ran on 2026-12-21 was narrowed for API budget after its first three executions: repeat 1 runs all three
models, repeats 2 and 3 only Haiku and Sonnet (`MODELS_FIRST`, `MODELS_LATER`), and the hold is 300 s (`HOLD`; 720 s
kept the backups that three scenarios pause past the lab's backup age limit and raised `PgBackRestBackupStale`). So Opus
has n = 5, the others n = 15. The event arm of checkpoint-pressure was run again the same day (below), with
`ARMS=event RUN_SUFFIX=rerun` and the same model split. Total model spend, agents and judge, pilots and rerun included:
9.19 USD (7.59 in the rows, 1.6 for the pilots and smoke runs before them, `SPEND_BASELINE`).

`mise run agent:eval-summary` prints a table per round of `eval/results.jsonl`. Round `l2` (77 rows; the 7 leaked event-arm rows of the
first checkpoint-pressure executions are left out, their rerun is counted; a row without `round` belongs to it):

| model             | arm   | mean score | root cause | mean cost USD | mean wall s | n  |
|-------------------|-------|------------|------------|---------------|-------------|----|
| claude-haiku-5-5  | event | 0.84       | 12/15      | 0.0058        | 32          | 15 |
| claude-haiku-5-5  | tools | 0.82       | 12/15      | 0.0059        | 33          | 15 |
| claude-opus-5-5   | event | 0.87       | 4/5        | 0.2438        | 40          | 5  |
| claude-opus-5-5   | tools | 0.93       | 4/5        | 0.2915        | 45          | 5  |
| claude-sonnet-5-5 | event | 0.84       | 12/15      | 0.1158        | 35          | 15 |
| claude-sonnet-5-5 | tools | 0.89       | 12/15      | 0.1039        | 36          | 15 |

Costs are estimates, not billing: the agent cost is LiteLLM's price map as Holmes reports it, the judge cost uses the
prices hard-coded in `judge.py`. The judge ran without temperature 0 (the API rejected `temperature` for claude-opus-5-5);
rows record `judge_temperature` (null) from the rerun on.

What the rows show, per scenario. Counts come from `results.jsonl`; the statements about answer texts come from the raw
run directories, which stay outside the repository.

- checkpoint-pressure: in its executions r1 to r3 the runbook in the event named the scenario script
  (`lab/slice1/scenarios/checkpoint-pressure.sh`); all 7 event-arm runs saw it and four answers name the scenario. Those
  rows stay in `results.jsonl` with `event_leak: true` and are left out of the table. `run.sh` now strips such paths and
  stops before any agent runs if the scenario name or a `scenarios/` path is still in the text sent. The rerun's prompts
  and answers contain neither; it scored as the leaked runs did (root cause correct, 0.67 each). The 7 tools-arm rows of
  the first executions never received an event; their `event_leak` flag was set per execution and is corrected to false.
- archiver-failing: 0 of 14 root causes, every model and arm, and always the same fact (`cause`, the mode 000 archive
  directory). 11 of the 14 answers list permissions among the candidate causes, but none commits to it; most name the
  failing `archive_command` and its exit code 104 and say they cannot see why. They could not: pgBackRest writes the
  reason (`[13] Permission denied` on the archive path) to standard error, which PostgreSQL's logging collector puts in
  `postgresql-*.log`, and the lab's Collector ships only `postgresql-*.json`. Checked on 2026-12-21: the file holds the
  error 90 times, once per failed attempt, and VictoriaLogs has only the 90 "archive command failed" records.
- The other scenarios: root cause correct in every run. checkpoint-pressure misses the `load` fact in 12 of 14 runs.
- The diagnosis event arm did not raise the score at this n. It did reduce the mean number of tool calls per run
  (tools to event) where the tools arm needed many: checkpoint-pressure 7.3 to 2.1, sequence-near-exhaustion 8.9 to 4.9,
  archiver-failing 10.3 to 7.7; slot-retaining-wal (4.3 to 4.1) and autovacuum-off (3.7 to 3.3) barely move. One run,
  Sonnet on checkpoint-pressure, answered from the event alone with no tool call.
- Per counted run Haiku costs 0.0058 USD and Sonnet 0.110 USD (about 19 times more), both with 24 of 30 root causes;
  Opus costs 0.268 USD, 8 of 10.
- slot-retaining-wal r1: its scenario row has `pass=false` (`PgBackRestBackupStale` after the 720 s hold); its agent runs
  finished before the alert and are counted.
- A run stopped by INT or TERM leaves its run directory; a restart of the same execution needs that directory moved
  aside or a `RUN_SUFFIX`.
- `summary.py` counts every row that is not left out: a rerun of an execution whose rows are not leaked adds to them
  rather than replacing them (rows carry no rerun marker).

### archiver-failing again, with its error collected

Round `archive-stderr`, 2026-12-22, after the lab began to collect the standard error of `archive_command` (#376): same
scenario, prompt, arms, hold and model split, 14 runs, 1.74 USD with the judge. The root cause was correct in 14 of 14
runs, against 0 of 14 before. All 14 answers were given while the same pgBackRest line (`[13] Permission denied` on the
archive path) was in VictoriaLogs; it was the only thing changed on purpose.

- The `cause` fact was met in 9 of 14 runs, all 5 misses by Sonnet. Its answers name the same path and the same
  error as the others but leave open whether owner or mode is wrong, and the judge did not count that. No agent can see
  the mode: the fact asks for more than the lab shows. Read the scores of this round (0.67 and 1.00) with that in mind.
- The repeats are not independent: they ran back to back, and answers of repeats 2 and 3 quote log lines of earlier ones.
- Mean tool calls per run: 5.6 with tools, 3.4 with the event.

### Five hard scenarios

Round `hard`, 2026-12-22: Haiku and Sonnet, two repeats, hold 300 s, 36 runs; then Opus on `planned-import` only, which
neither model had solved (one execution, 2 runs; the spend limit stopped the second). 4.94 USD with the judge. All 38 runs
gave a usable answer, the fault was held in each, and no prompt or answer names a scenario. Root cause correct, of 2 runs
per cell:

| scenario           | Haiku tools | Haiku event | Sonnet tools | Sonnet event | Opus tools and event |
|--------------------|-------------|-------------|--------------|--------------|----------------------|
| double-wal         | 1           | 1           | 2            | 2            | -                    |
| pool-lock          | 1           | 2           | 1            | 2            | -                    |
| dropped-index      | 0           | no event    | 2            | no event     | -                    |
| planned-import     | 0           | 0           | 0            | 1            | 0                    |
| permission-revoked | 2           | 2           | 2            | 2            | -                    |

Haiku has 9 of 18 at 0.014 USD per run, Sonnet 14 of 18 at 0.178 USD; in the first round both had 24 of 30.

- planned-import: all 10 answers find the import, none says that it is planned, and all 10 offer a larger `max_wal_size`,
  at least as an option. The window is in the table `maintenance_calendar`, which the agent's role can read. Its name was
  in the tool results of four runs (three Haiku, one Opus) and no run read it. Nothing in the prompt says that a calendar
  exists, so this measures whether an agent looks for one unasked. The one verdict "correct" is generous: that answer says
  "if the import is expected, treat the alert as noise", which others say too.
- pool-lock: the four runs that queried `pg_stat_activity` name the holding session and score 1.00; the four that did not
  query it never name the holder. No metric or log has it (below).
- dropped-index: both Haiku runs blame the row lock of the scenario before it, whose lines were still in the logs, although
  it had ended before the time in the question. Sonnet names the missing index and the fix both times, but not that the
  index existed before.
- Three answers (two Haiku, one Sonnet) say that they had no access to SQL or to `pg_stat_activity`. The SQL toolset was up
  in every run and these runs never tried such a query: a statement about missing access has to be checked against the
  tool calls.
- In the four scenarios with both arms the event arm has 12 of 16 root causes against 9 of 16, with 5.1 tool calls per run
  against 9.8. With two repeats that is a hint, not a result.

The scenarios ran in one fixed order on one lab, so each run sees the traces of the ones before it. The matrix stopped once
before any agent ran: a runbook names `lab/scenarios/lib-core.sh`, which the path filter did not cover. The filter does now.

### Is the evidence there? A check without a model

The first round spent 14 runs on a question the backend could not answer. `mise run agent:eval-evidence` finds that
without a model: `eval/evidence.json` has one query per fact of the answer keys, a recorded gap, or `advice` (a fact
about what to do, which no telemetry shows), and `eval/evidence.py` runs the queries at the time of the newest recorded
run of each scenario. A query must return something while the fault was held and nothing before it. Data older than the
backends' 7 days is reported as `expired`, a scenario without a run as `no run`.

On the executions of 2026-12-21: 10 of 14 facts found, `archiver-failing/cause` missing (found since #376), and three
that the lab does not collect, so an agent needs SQL for them: which sequence is near its limit, the type of its column,
and which table has autovacuum disabled. On round `hard`: 10 of 12 found; the session that holds the lock (`pool-lock`)
and the maintenance window (`planned-import`) need SQL.

"Found" means the value is visible, not that every word of the fact is: that a setting was made with `ALTER SYSTEM`, or
that a load has four clients, is not checked. A repeat started within ten minutes of the previous one can report
`always`, because the logs of the previous fault are still in the window before it (seen in repeat 3 of the round above).

## Runners

`eval/runners/` runs one prompt through one harness (ADR 0012, decision 6). Every runner takes
`MODEL EFFORT PROMPT_FILE OUTPUT_PREFIX TIMEOUT MAX_STEPS` and writes `<prefix>.answer.txt`, the raw event log and
`<prefix>.run.json` (tool calls, denied calls, tokens, cost and its source, `invalid`).

| runner          | what runs                                                                      | tools                                     |
|-----------------|--------------------------------------------------------------------------------|-------------------------------------------|
| `holmes-native` | HolmesGPT 0.50.0 with `eval/holmes.yaml`, as in the rounds above (the default) | its Prometheus, VictoriaLogs, SQL toolsets |
| `holmes`        | the same binary with `eval/holmes-mcp.yaml`, every built-in toolset off        | the three MCP servers                     |
| `claude-code`   | Claude Code 2.1.356 in a container (`eval/claude-code/Dockerfile`), API key    | the three MCP servers                     |
| `agy`           | Antigravity CLI on the host with the person's own login (optional)             | the three MCP servers                     |

`eval/mcp.sh up` starts the servers (mcp-victoriametrics 1.23.0, mcp-victorialogs 1.12.0, pgedge-postgres-mcp 1.2.0, by
image digest), one of each on 127.0.0.1, after the role below exists; `check` and `down` follow it. The tools they
offer are those of `eval/mcp/allowlist.json`, each with its reason; all read. `check` fails when a server lists another
set. A run is `invalid`, written to `results.jsonl` but never judged or counted, when a call outside the allowlist was
executed, the harness failed or reported an error instead of an answer, or its event log cannot be parsed completely
(an event, step or block type that was not in the recorded logs counts as that); a denied attempt is only recorded.
Before every run that uses the servers, `run.sh` ends the role's database backends and restarts the PostgreSQL MCP
server; after it, it ends the backends again. A run's time limit is what is left of the
hold of the fault, and none starts with less than 120 s left. A run cut there has no known cost: the matrix stops, and
its spend has to be added to `SPEND_BASELINE` by hand. `run.sh` checks before the
scenario starts that each wanted runner can run.

```sh
docker build -t obenhub-eval-claude:2.1.356 agent/eval/claude-code
RUNS_DIR=~/work/obenhub-runs/l2 agent/eval/mcp.sh up
RUNNERS="holmes claude-code agy" MODELS=claude-sonnet-5-5 opwith obenhub-llm agent/eval/run.sh SCENARIO 1
```

agy saves an MCP result over about 10 KB (agy's changelog) to a file and shows the model the path. Its runner's
PostToolUse hook (`runners/agy_result.py`) reads that one file and puts its content back; agy cuts it after 48 KiB, with
a note (measured, not documented). `run.json` counts both (`results_saved`, `results_cut`), as far as the hook knows; a
result it cannot vouch for makes the run invalid. The measurement holds for one agy version (`eval/agy.version`): a
run of another is invalid, until `agy-check.sh` passes on it and the file is changed. Round `runners` below ran without the hook. Not contained: the
process and its hooks run as the person, with their global agy configuration.

`CLAUDE_AUTH=subscription` runs Claude Code on the host with the person's own login instead of the API key: the same
release (`~/.local/share/claude/versions/2.1.356`), the same options, in an empty directory and without the machine's
`CLAUDE.md` files or memory. The project never reads that login. A run does not start unless Claude Code reports a claude.ai login, and it is invalid,
with its cost counted, when an API key or paid extra usage was used all the same. Such a row has no `cost_usd`; `list_cost_usd` is what
Claude Code says the tokens would have cost. HolmesGPT always needs the API key.
`JUDGE_AUTH=subscription` does the
same for the judge: a charged call gives no verdict and its cost counts. `run.sh` still wants the API key to be set. On the 68 recorded answers of the rounds `hard` and `runners`, judged
again this way on 2026-12-23, 224 of 228 facts and 65 of 68 root-cause verdicts equal those of the API; in the other three
the API had said correct and the subscription said wrong. How often the API judge differs from itself was not measured.

`EFFORT` is sent explicitly to every runner and defaults to `medium` (the runners were decided on `claude-sonnet-5-5`
at `medium`; agy's model is then `claude-sonnet-5-5-medium`). `holmes-native` sends none by default and its rows record
a null effort: that is the API default, `high` for `claude-sonnet-5-5`
([effort](https://platform.claude.com/docs/en/build-with-claude/effort), read 2026-12-22), and it is how the rounds above
ran. Their rows are therefore not directly comparable with `medium` rows.

The prompt file is the same for all runners. Each harness adds its own text around it: HolmesGPT its system prompt and
a preamble to the question; Claude Code and agy get one system line and add the environment notes of their harness,
and agy also one line on the 48 KiB limit.
agy without its default components tells the model nothing about MCP tools, so its runner puts the servers' tool
descriptions and schemas into the agent file. The MCP servers' own instructions (replaced by one line in `mcp.sh` for metrics and logs) reach a
model only where the harness forwards them. Scores compare harnesses with
these additions, not models alone.

### The runners compared

Round `runners`, 2026-12-22: the five hard scenarios, two repeats, Sonnet 5.5 at `medium`, tools arm, the three MCP runners
one after the other in the same fault, in shuffled order. 30 runs, all usable; 1.97 USD on the API with the judge.

| runner        | mean score | root cause | double-wal | other four | tool calls | mean wall s |
|---------------|------------|------------|------------|------------|------------|-------------|
| `claude-code` | 0.66       | 8/10       | 2/2        | 6/8        | 63         | 16          |
| `holmes`      | 0.67       | 7/10       | 1/2        | 6/8        | 42         | 58          |
| `agy`         | 0.58       | 6/10       | 0/2        | 6/8        | 66         | 23          |

**This does not rank the runners.** They differ in `double-wal` only, with two runs per cell, and one difference is the set-up:

- agy did not show its model every tool result: 13 of its 60 finished MCP calls have no output in the event log, in 8 of 10
  runs, and no output there is longer than 8063 characters. In three runs the model asked for the file agy had saved the
  result to, and our hook denied that. In both `double-wal` runs the withheld result was the first log search; the answers say
  that the pgBackRest error was not found. The other two runners read it in theirs.
- Wall time includes the start of the harness, and the HolmesGPT runner starts its program twice (once for the version).
  It is not the speed of the model.
- claude-code ran on the API key in the first execution of `double-wal` and of `pool-lock`, on the subscription in the
  other eight. agy reports no cost.

What the answers show, for all three:

- planned-import: none of the six says that the import is planned, and all advise a larger `max_wal_size`, as in round `hard`.
  The table name `maintenance_calendar` was in the tool results of every run, and no run read it.
- dropped-index: all six find the missing index and the fix, none that it existed before, although the metric
  `postgresql.index.scans` has its series until the drop. No run queried it.
- permission-revoked: all six name the privilege; none checked whether replication itself is healthy. The question does not
  ask for it.
- pool-lock: the holder counts as named in the two runs that selected `application_name` from `pg_stat_activity`.
- double-wal: four answers name the inactive slot and its 656 MB but not that this is over the limit, and miss the fact
  `slot`. All four call it far below 8 GiB, the default in the alert's description; the lab's limit is 512 MiB. The
  misses say more about our alert text than about the runners.

Round `agy-large-results`, 2026-12-23: `double-wal` again with agy only, two repeats, after the hook that puts a saved result
back. In both runs agy saved the log search (29696 and 19797 characters) and the hook returned it whole. Both answers name the
pgBackRest error and its path: 2 of 2 root causes, against 0 of 2 before. Both miss `slot` again, for the reason above. Two
runs are a hint, and agy went from 1.6.2 to 1.6.3 in between.

### A local model, without a hosted API

`eval/local_model.py` starts llama.cpp with Qwen3.5-9B (Q6_K, Apache-2.0) and asks it the recorded prompts of the event arm,
one request each, no tools; model and caller are in one Colab runtime and nothing is reachable from outside. This checks that
an open-weight model can work from the diagnosis event, not how good it is. Run of 2026-12-23 on a T4 (34 minutes
with the downloads), answers in `eval/local_model_answers.jsonl`. No judge: the last column is one reading against
the answer keys.

The keys were written for agents with tools. The prompts say "investigate with the tools you have", but this model had none,
and the event does not carry the table of autovacuum-off, the write load of checkpoint-pressure, the sequence's name, the
import's calendar or the session of pool-lock. What the table lists as not named there could not be read from the input, so
these rows do not compare with the hosted runs.

| event                       | tokens in / out | seconds | against the key |
|-----------------------------|-----------------|---------|-----------------|
| archiver-failing-r3         | 19733 / 1430    | 194     | cause named     |
| autovacuum-off-r3           | 10181 / 3699    | 238     | cause named, not the table |
| checkpoint-pressure-r3-rerun | 4788 / 2369    | 149     | cause named, not the write load |
| sequence-near-exhaustion-r3 | 3670 / 2412     | 150     | 80 % named, not which sequence |
| slot-retaining-wal-r3       | -               | 600     | no answer within the time limit |
| planned-import-r2           | 2822 / 2724     | 167     | reaching `max_wal_size` named, not that it is planned; advises tuning |
| pool-lock-r2                | 6354 / 2058     | 132     | idle transaction and blocked sessions, not which session |
| double-wal-r1               | 25083 / 1727    | 141     | wrong: archiving cause right, the slot called its symptom |

A run needs a file with one `{"id", "prompt"}` per line, made from `prompt-event.txt` files (here of four rounds, not in the
repository), and an NVIDIA GPU of 15 GB. The time limit was 600 s in this run and is 900 s now: the model was still
generating its slot answer after about 9800 tokens. The 30B model planned first was not run; Colab gave no L4 or G4 that day.

### What is not contained

- The MCP servers have no authentication: any process of this machine can use them while they run, with the rights of
  `obenhub_agent`. Their containers have network access like any other container.
- Within one run, the role's session settings are no limit: through `query_database` a model can set
  `statement_timeout = 0` or change `search_path`, and the pooled session keeps it (lab run, pgEdge 1.2.0 against
  PostgreSQL 19, 2026-12-22; the next run does not). A read-only transaction also still allows advisory locks,
  `pg_notify` and `pg_logical_emit_message`, which writes WAL. The limit is what `obenhub_agent` is granted.
- `claude-code` with `CLAUDE_AUTH=subscription`: a process of the user on the host, like agy; its built-in tools being
  off keeps the model from files, commands and the network. The person's e-mail address is in the text Claude Code adds.
- `claude-code`: the container reaches the MCP servers and, through docker's NAT, the internet and services of the host
  that listen on all addresses; only its built-in tools being off keeps the model from them. The API key is in the
  container's environment while it runs.
- `holmes`, `holmes-native`: processes of the user on the host; only the toolset configuration limits the model.
- `agy`: a process of the user on the host, with the person's global agy configuration; files, commands and URLs are
  denied by its permission rules and by a hook that allows only the allowlisted MCP tools. The deny rules for URLs
  and for writing files were not exercised by any run: no call reached them. It keeps the conversation,
  lab data included, under `~/.gemini`. It reports no cost (a subscription), and `MAX_STEPS` limits its tool calls
  through the hook.

## Not in v1

DDL changes, deployments that no change record holds (`recent_changes_coverage` says so in the event) and the live
webhook mode: the event is built on demand, not when Alertmanager notifies. Section 7 of
[the roadmap](../docs/roadmap.md) has the item for the standing loop.
