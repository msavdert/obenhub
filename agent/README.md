# agent

The generic parts of the LLM layer ([ADR 0012](../docs/adr/0012-llm-layer.md)). What runs today is the
diagnosis event.

## The diagnosis event

`obenhub.diagnosis/v1` is one JSON document per alert group: the alerts as Alertmanager sent them, the rule
expression and its series over the window, PostgreSQL log lines of the same target (WARNING and above, plus the LOG lines about lock waits and
deadlocks that `log_lock_waits` writes: `process N still waiting for`, `acquired`, `failed to acquire`,
`avoided deadlock for`, `detected deadlock while waiting for`), the
configuration-change log lines of the target, the other alerts of the window, the runbook section of the alert
and the matching inventory entry. Secrets from outside the repository are masked (see Redaction below) and counted in `redactions`. The schema is `event/schema-v1.json`; the caps (20 series, 240 points, 50 log
lines, 50 changes) are in the schema and every cut sets a `truncated` flag.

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

The window starts at the first firing time minus the larger of 30 minutes and the rule's `for` plus 15 minutes,
and ends 10 minutes after the resolution (the build time while the alert still fires). VictoriaLogs keeps about
7 days, so a suite older than that finds no notifications and its events are reported as not built.

Tests: `mise run agent:event-test` (a fake VictoriaMetrics, VictoriaLogs and vmalert; no docker). Events are
checked against the schema with `check-jsonschema`, which `mise.toml` pins.

## Redaction

ADR 0012, decision 9. One pass over the finished event, before it is written. Scanned (every string and every
object key): `alerts` (labels, annotations), `target`, `series` labels, `logs` (lines, counts and `query`, which
interpolates alert labels), `recent_changes`, `related_alerts` and `notes`. Not scanned, because the text is the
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

Spans are counted in `redactions`. The rules are fail-safe, not complete. Not covered: forms without a trigger
(`password("S")`), keyword prefixes (`secret_key=`, `password_hash=`), other names (`pw=`, `pass=`, `passwd=`,
`apikey=`), an identifier-quoted keyword followed by a value (`"password"="S"`), percent-encoded values, a
user-info without a scheme (`user:pw@host`) or with whitespace in it, zero-width characters and NUL between the
keyword and the value, JSON-escaped quotes (`\"password\":`), an unterminated comment before the value, and secrets
with no keyword at all. Accepted over-masking, because the trigger matches ordinary text: `Token "abc" is invalid`,
`SET SESSION AUTHORIZATION 'app'`, `WHERE token = 'abc'`, `the password: is rotated ...`, `Token: x`.

## Not in v1

Deploy, version and DDL changes (only configuration-change log lines are in `recent_changes`) and the live
webhook mode: the event is built on demand, not when Alertmanager notifies. L4 in
[the roadmap](../docs/roadmap.md) (shadow mode on the homelab) will need it; it has no item of its own there.
