# managed

The scenarios that apply to a managed PostgreSQL service, run against the free
plan of a provider: Supabase (Free, PostgreSQL 17) and Aiven (free plan,
PostgreSQL 18). One script starts the service, connects a Collector, runs the
scenarios and `control`, keeps the evidence and cleans up. Roadmap: Stage 5,
free part. The Collector and the backend run on the host as in the
[managed guide](../../docs/guides/monitor/managed.md) (a Collector cannot run
on a managed service's host); the same provider code serves
`mise run deploy:managed-test` ([managed-provider.sh](../../deploy/test/managed-provider.sh)).

## Run

```sh
mise run lab:managed:run -- aiven            # the suite for this provider, control last
mise run lab:managed:run -- supabase idle-in-transaction control   # a targeted run
```

It refuses (exit 2, nothing changed) when the git tree has changes outside
`lab/*/results/`, when another lab run holds the shared suite lock
(`lab/scenarios/guard.sh`; every lab but oracle and adb takes it),
when a port from 61420 (`MANAGED_LAB_PORT_BASE`) or the compose project
`obenhub-managed-lab` is taken, or when the provider's API does not show the one
expected target. `MANAGED_LAB_STOP_BEFORE_SCENARIOS=1` does the setup and the
teardown without running a scenario (it skips the tree and lock checks).

Prerequisites: docker, jq, curl, openssl, psql, python3, setsid and flock
(util-linux), `op` (1Password CLI).
Credentials are `op://` references read once per run
(`op://dotfiles/supabase-token-obenhub/{token,db-password}`,
`op://dotfiles/aiven-token-obenhub/token`; the variables are the
`MANAGED_TEST_*` ones of [managed-test.sh](../../deploy/test/managed-test.sh)).
Nothing secret is written to a file, argv or evidence. Aiven needs the free
service in project `obenhub` with an `ip_filter` that is not the whole internet
(it contains this machine's address), Supabase the project `proj-obenhub`.

## What it changes at the provider

- Aiven: powers the service on when it is `POWEROFF` and powers it off again at
  the end (only when this run powered it on); resets the `avnadmin` password
  (the API does not return the real one, so nothing else that logs in as
  `avnadmin` keeps working); creates the role `otel_monitor`
  (`monitoring-role-limited.sql`) and `pg_stat_statements` when missing.
- Supabase: restores the project when it is paused (`INACTIVE`); it is left
  active. Whether activity keeps a free project from being paused is the open
  question of the roadmap. Creates `otel_monitor` (`monitoring-role.sql`).
- Both: scratch objects named `obenhub_*` (and `pgbench_*` in `control`, never
  over existing ones) in the default database (Supabase `postgres`, Aiven
  `defaultdb`), dropped by each scenario's revert. Every statement the
  scenarios run is plain SQL as the admin role over `sslmode=verify-full`.
- Teardown runs on every exit path that can run one (normal end, failure,
  INT, TERM, HUP; a second signal is ignored while it runs) and drops the role
  and the extension it created; a failure there fails the run. SIGKILL and a
  power loss are not covered: look for the role `otel_monitor`, the compose
  project `obenhub-managed-lab` and a powered-on Aiven service by hand.
- The suite lock is checked, not held, during the setup; `run-suite.sh` takes
  it only when the scenarios start (a limitation: another run may take it in
  between and the suite then refuses, after the setup).
- The pgbench container of `control` gets the admin password as
  `docker run -e PGPASSWORD`: `docker inspect` shows it to whoever can use
  docker on this machine for the length of the load (the Collector's password
  has the same exposure; for Supabase this one is the long-lived database
  password). No file holds it.

## Scenarios

Port of the slice 1 scenarios whose fault is plain SQL. The backend is
`deploy/compose` with the pack defaults (no lab thresholds), so the scenarios
wait for the production limits (idle in transaction 300 s, snapshot 1800 s,
physical slot inactive 900 s, lock wait 120 s) and the whole suite takes
hours: 3 h 41 min on Supabase (suite `managed-20261201T061111Z-facb4f4`),
measured times below. `control` has no server-log checks (no
log reaches the backend) and runs `sink_probe_check` only.
`not-applicable.<provider>.txt` lists what a provider cannot run, with the
measured reason; `run.sh` skips and prints it.

| Scenario | Supabase | Aiven |
| --- | --- | --- |
| sequence-near-exhaustion | runs (grants `SELECT` on the one sequence to `otel_monitor`) | runs (same) |
| index-invalid | runs | runs |
| idle-in-transaction | runs, warning tier only | runs, warning tier only |
| lock-blocked | runs, `PostgresBlockedSessions` only | runs, same |
| deadlock | runs | runs |
| snapshot-held | runs, about 40 minutes | runs, about 40 minutes |
| physical-slot-inactive | runs | runs |
| permission-revoked | not applicable: `REVOKE` on a `pg_catalog` function is a no-op | not applicable, same |
| autovacuum-off | table part only: the admin has no `ALTER SYSTEM` privilege | table part only, same |
| top-query | not applicable: the pack has no top-query receiver | same |
| auth-failures | not applicable: needs server log and vmalert-logs | same |
| database-renamed | not applicable: needs server log and vmalert-logs | same |
| data-corrupted | not applicable: needs a shell on the server | same |
| control | pgbench scale 4 (about 60 MB) for 10 minutes, 2 clients | same |

Seconds from inject to the delivered alert and from revert to its resolution,
from `results/<provider>.jsonl` (Supabase: suite
`managed-20261201T061111Z-facb4f4`; Aiven: suite
`managed-20261201T033553Z-3662f1a`, which stopped at `physical-slot-inactive`,
and `managed-20261201T153725Z-1deb927` for the last three scenarios):

| Scenario | Supabase detect / resolve | Aiven detect / resolve |
| --- | --- | --- |
| sequence-near-exhaustion | 589 / 598 | 546 / 296 |
| index-invalid | 561 / 298 | 558 / 296 |
| idle-in-transaction | 373 / 54 | 370 / 56 |
| lock-blocked | 201 / 43 | 200 / 40 |
| deadlock | 48 / 280 | 49 / 284 |
| snapshot-held | 1867 / 42 | 1880 / 43 |
| physical-slot-inactive | 998 / 328 | 1001 / 328 |
| autovacuum-off | 1213 / 294 | 1305 / 298 |

`control` passed on both. On both providers the
scenario's slot is the service's only slot: dropping it makes
`PostgresSeriesVanished` fire for the slot series, and
`physical-slot-inactive` waits about 55 minutes for that to clear (allowed for
slot series only). `sequence-near-exhaustion` expects
`postgresql.sequence.unreadable.count` to equal what the admin counts: 2 on
Supabase (`auth.refresh_tokens_id_seq`, `realtime.subscription_id_seq`), 0 on
Aiven.

Measured on 2026-11-30 with the admin role (`has_parameter_privilege`,
`REVOKE` in a rolled-back transaction, slot creation in a rolled-back
transaction, `CREATE UNIQUE INDEX CONCURRENTLY` on a duplicate): Supabase
`max_connections` 60, `statement_timeout` 2 min for `postgres` (scenarios
that wait longer split the wait into statements or reset it), the session
pooler replaces the client's `application_name`, so sessions name themselves
with `SET application_name`; Aiven `max_connections` 20, `statement_timeout`
0. Supabase ban (measured 2026-11-30): failed logins through the pooler (the
dropped role's pooled connections, "invalid role OID") put an address on the
project's ban list, and the database then refused every login with
`{:error, :econnrefused}` while the API said `ACTIVE_HEALTHY`. List it with
`POST /v1/projects/<ref>/network-bans/retrieve` (body `{}`), remove it with
`DELETE /v1/projects/<ref>/network-bans` (body `{"ipv4_addresses": [...]}`); the
scripts refuse to start while the list is not empty and never remove a ban. The
banned address was an us-east-2 IPv6 address that is not this machine's:
assumption, it is the pooler's address towards the database. The Collector is
stopped before the role is dropped for this reason.

Both: the admin may create a replication slot, the monitoring role sees
the other sessions' state, `backend_xmin` and lock waits (`pg_read_all_stats`
is held on both).

## Evidence

`results/<provider>.jsonl` (one file per provider), not `results/runs.jsonl`:
[scripts/check-evidence.sh](../../scripts/check-evidence.sh) discovers labs by
`lab/*/results/runs.jsonl`, and a lab found there would make every release
wait for a cloud run. A provider's free service is not reproducible at will
(a plan can change, a project can be paused) and the paid run on AWS happens
once, so this lab is run on purpose and its files are read by the owner.
Every record carries `extra.provider`, `extra.pg_version_num` and
`extra.endpoint_kind` (`pooler-session` for Supabase, `direct` for Aiven).
