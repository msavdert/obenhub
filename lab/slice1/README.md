# slice1

Docker Compose project `obenhub-slice1`, versions pinned in `compose.yaml`.
Run it with `mise run lab:up` and `mise run lab:scenarios`; results are in
`results/runs.jsonl`.

## Prerequisites

Docker with Compose, and `mise install` for the tools. `mise run lab:up` starts
the lab and generates its `.env` with random passwords; `mise run lab:down`
stops it. Scenarios run on a clean tree, one suite at a time
([lab/README.md](../README.md)).
The PostgreSQL image is built locally (`postgres/Dockerfile`: the pinned
postgres image plus pgBackRest from PGDG), so the first `lab:up` needs network
access to `apt.postgresql.org`.

## What runs

- PostgreSQL 19 primary and physical standby. Replication has its own network,
  so cutting it does not cut monitoring. A stack started on 18 (before
  roadmap E2) is not upgraded in place: `mise run lab:down` (deletes the
  volumes) before `mise run lab:up`.
- A logical subscriber `pg-subscriber` (database `app`, subscription
  `app_sub`) on its own `logical` network, so cutting logical replication
  leaves the physical standby and monitoring alone.
- PgBouncer 1.26.2 (CloudNativePG image) in front of database `app`,
  transaction pooling, `default_pool_size` 5. It has no metrics endpoint
  (pgbouncer#1354), so `sqlqueryreceiver` queries the admin console
  (`SHOW POOLS`, `SHOW DATABASES`, `SHOW LISTS`, `SHOW STATS`).
- One `otelcol-contrib` Collector: `postgresqlreceiver`, the shared
  PostgreSQL pack ([packs](../../packs)) and `filelog` on `jsonlog`, plus the
  WARN and ERROR entries of `archive_command` (pgBackRest) from the primary's
  standard error file, `backend_type:=archive_command` in VictoriaLogs, and the
  WARN and ERROR entries of pgBackRest's own log files (a volume the primary and
  the backup service share, [add-on](../../packs/pgbackrest/README.md#log-records)),
  `service.name:=pgbackrest`.
  `postgresqlreceiver` v0.164.0 has no replication slot or subscription
  metrics, so the pack queries `pg_replication_slots`, `pg_subscription`,
  `pg_stat_subscription`, `pg_stat_subscription_stats` and `pg_stat_archiver`.
- Every server logs DDL (`log_statement = ddl`), which the diagnosis event
  lists as changes ([agent](../../agent/README.md#ddl-log)); the Collector cuts
  server log text (the postgresql pack's cut, which `control` tries with a secret
  of its own) after a word that holds `password`, `passwd` or `secret` and
  after `://`, which is not every secret (the same section says what it misses)
  and not the statement text of the lock, activity, WAL and top-query records.
- The statements of the primary with the most WAL, in total and per second, as
  log records every 60 s, at most 40 (`sql_query/primary-wal`,
  [queries-wal.yaml](../../packs/postgresql/queries-wal.yaml));
  `wal-spike` requires the job's `INSERT` first in `wal_writers` of the diagnosis
  event (needs `python3` on the host).
- The top statements of the primary as `db.server.top_query` log events in
  VictoriaLogs (ADR 0009 decision 3): receiver `postgresql/primary-topquery`,
  every 5 minutes, the 20 statements with the largest execution-time delta
  among the 200 most called, `EXPLAIN` off (`max_explain_each_interval: 0`).
  The query text is normalised by the receiver. No rule reads them; in
  VictoriaLogs: `event_name:="db.server.top_query"`.
- pgBackRest 2.60.2 (ADR 0007; the exporter image bundles 2.60.0): the primary archives WAL with `archive-push`
  into a repository volume; the `pgbackrest-backup` service creates the stanza
  and keeps one backup per 600 s, scheduled from the repository (a full one when
  none exists or the last is older than ten intervals, else incremental);
  woblerr/pgbackrest_exporter v0.25.0 refreshes every 30 s and the Collector
  scrapes it (`prometheus/pgbackrest`); the pack is
  [packs/pgbackrest](../../packs/pgbackrest).
- An expected-target inventory the heartbeat is checked against; PgBouncer's
  heartbeat is the `SHOW LISTS` row `databases`.
- VictoriaMetrics, VictoriaLogs, vmalert, vmalert-logs (the LogsQL rule of
  `packs/postgresql/log-rules.yml` against VictoriaLogs, 127.0.0.1:18881),
  Alertmanager with a webhook sink
  that proves delivery, an always-firing Watchdog alert the sink must keep
  receiving, and one Grafana dashboard as code (replication, slots,
  subscription state, error counters, PgBouncer pools). `mise run
  lab:slice1:panels` runs its panel queries against the live Grafana.

## Scenarios

Each metric alert rule has `vmalert-tool unittest` tests (the log rules have
none: vmalert-tool takes no log input; `mise run lint:log-rules` checks their
syntax) and is fired by one scenario in `scenarios/` (of the log rules,
`PostgresServerPanic` has no slice 1 scenario: a PANIC cannot be induced
safely); `control` is the
no-fault run (only the Watchdog fires, zero monitoring-role errors in the
server log). Notable details:

- `connections-exhausted` sets `reserved_connections` and grants
  `pg_use_reserved_connections` to the monitoring role so it can still
  connect.
- `connections-exhausted` and `pgbouncer-client-limit` record the first
  client error, and the run record gets `lead_seconds` (first client error
  minus detection; negative when clients failed before the alert fired).
  `scripts/check-evidence.sh` prints the latest value per scenario. Suite
  `slice1-20261202T031812Z-313ceb1` measured -118.0 s and -110.6 s: clients
  failed about two minutes before the alert. Both faults reach the limit in
  one step, and the saturation rules hold the ratio over 75 s, so that lead
  is negative by construction.
- `connections-ramp` and `pgbouncer-client-ramp` are their gradual
  counterparts (roadmap F8): clients go to 80 % of the limit at once, then
  one at a time so that 85 % to 100 % takes `RAMP_BAND_SECONDS` (180 s),
  until one is refused. The first delivery must be the warning. The record's
  extra holds `warning_latency_seconds`, from the client that took the ratio
  above 0.85 to the first delivery (approximate: the Collector's own
  connections come and go). Suite `slice1-20261202T134151Z-08c5c32` measured 106.5 s and
  118.0 s, lead +82.7 s and +74.1 s: the warning comes before the first
  refusal when the last 15 % of the limit fills in more than about two
  minutes.
- `xmin-horizon-held` holds the primary's xmin horizon from the standby: it
  switches `hot_standby_feedback` on there for the run, keeps a repeatable-read
  transaction open in a long query, and consumes a little over 10 million transaction
  ids on the primary (a loop of commits that write no table, in batches that
  wait for the archiver, the replay and the logical slot).
  `PostgresXminHorizonHeld` fires for the primary, which has no old snapshot
  of its own, and `PostgresSnapshotHeldTooLong` for the standby, where the
  session is.
- `prepared-transaction-orphaned` prepares a transaction on the primary and
  leaves it (a two-phase commit whose second half never comes); no session
  holds it and `PostgresSnapshotHeldTooLong` fires. It needs
  `max_prepared_transactions` 2 on the servers: `mise run lab:up` recreates
  the containers of a lab that ran without it. To go back to a checkout
  without the setting, run `mise run lab:down` first, or the standby refuses
  to start with less than the primary had.
- `settings-pending-restart` sets `shared_buffers` on the primary with
  `ALTER SYSTEM` and reloads; only a restart applies it, and
  `PostgresPendingRestart` fires after 5 minutes. The server is not
  restarted: the revert resets the parameter.
- `connection-storm` runs `pgbench -C` as `app` against database `app`: about
  60 new sessions a second from at most 10 clients, so
  `PostgresConnectionStorm` fires and `PostgresConnectionSaturation` does not.
  A storm at this hour yesterday or a week ago keeps the alert quiet, so the
  scenario first waits, up to 90 minutes, as `wal-spike` does.
- `standby-settings-differ` sets `work_mem` on the standby only;
  `PostgresStandbySettingDiffers` fires after 10 minutes.
- `extension-files-differ` makes the `plpgsql.control` of the standby offer an
  older version (the original is kept next to it);
  `PostgresStandbyExtensionDiffers` fires after the next slow collection plus
  10 minutes.
- `statistics-reset` runs `pg_stat_reset()` in a scratch database of its own,
  not in `app`, whose counters autovacuum and other scenarios build on;
  `PostgresStatisticsReset` fires.
- `slot-invalidated` pushes a physical slot past `max_slot_wal_keep_size`,
  then checkpoints.
- `slot-retaining-wal` holds an inactive physical slot while 640 MiB of WAL
  is written, below `max_slot_wal_keep_size`, so the slot retains WAL without
  being invalidated; `PostgresPhysicalSlotInactive` fires with it.
- `slot-near-loss` holds an inactive physical slot while about 1 MiB/s of WAL
  is written for 7 minutes (up to 420 MiB, below the 512 MiB of
  `slot-retaining-wal`), so the time to loss computed from `safe_wal_size` and
  the WAL rate is under an hour while the slot is still reserved;
  `PostgresReplicationSlotNearLoss` fires, and `PostgresPhysicalSlotInactive`
  with it.
- `sequence-near-exhaustion` creates a table in database `app` with an
  integer identity column whose sequence is set to 80 % of the integer range;
  `PostgresSequenceNearExhaustion` fires. The lab's monitoring role holds
  `pg_read_all_data` (option a of `packs/postgresql/monitoring-role.sql`,
  granted at initdb), without which the sequence value is not readable.
- `lock-table-saturated` has one session take 11000 session-level advisory
  locks on the primary, 84 % of the shared lock table (128 * 102 entries);
  `PostgresLockTableSaturation` fires. Advisory locks share the pool of the
  regular locks and are never fast-path locks. The holder is idle, so
  `PostgresAdvisoryLockHeld` fires too at the lab's limit (allowed).
- `advisory-lock-held` leaves one session of database `app` idle with one
  advisory lock; a second session's `pg_try_advisory_lock` returns false, and
  `PostgresAdvisoryLockHeld` fires (lab limit 60 s).
- `index-invalid` runs `CREATE UNIQUE INDEX CONCURRENTLY` on a table with a
  duplicate value in database `app`; the build fails and leaves an invalid
  index, and `PostgresInvalidIndex` fires.
- `data-corrupted` overwrites 16 bytes in one block of its own scratch table,
  evicts the clean copy from shared buffers and reads it: "invalid page",
  `pg_stat_database.checksum_failures` rises and `PostgresDataCorruption`
  fires from both its metric and its log rule. The periodic backups are paused
  while the file is damaged.
- `archiver-failing` removes all access to the repository directory that
  holds the archived WAL (`chmod 000`) and switches WAL segments; both
  archiving alerts fire. Only the primary archives, with pgBackRest
  (`archive-push`); the standby and the subscriber do not archive. The same
  fault makes `pgbackrest info` report an error, so `PgBackRestStanzaError`
  and, after the revert, `PgBackRestBackupStale` may fire; the scenario allows
  both and expects neither.
- `backup-stale` takes a backup, stops the `pgbackrest-backup` service (a
  backup every 600 s) and expects `PgBackRestBackupStale` once the last backup
  is older than the lab's 780 s (`vmalert/rules/pgbackrest.yml`); detection
  takes about 15 minutes. The pack default is 26 h. `archiver-failing`,
  `slot-invalidated`, `slot-retaining-wal` and `checkpoint-pressure` pause the periodic backups for
  their run (each backup is a requested checkpoint).
- `backup-checksum-error` overwrites 16 bytes inside one page of a table on
  the primary's disk and takes a backup. pgBackRest logs an invalid page
  checksum, still ends the backup with exit code 0, and flags the backup;
  `PgBackRestBackupChecksumError` fires while `PgBackRestBackupStale` stays
  silent. The revert drops the table and takes a clean backup, which clears
  the flag; the damaged backup stays until retention expires it. Its time
  to detect includes the wait for checkpoint headroom before the damage
  (`inject_seconds`, limit 600 s); `damaged_backup_done` in the result row is
  when the damaged backup ended.
- `pitr-restore` writes marker rows, notes the time, writes more rows,
  restores with `pgbackrest restore --type=time` into a throwaway container
  and volume without network, and checks that only the earlier rows exist.
  The counts are in the result row. No alert is expected.
- `basebackup-compare` does the backup job with PostgreSQL's own tools in
  a throwaway container: full `pg_basebackup`, writes, `pg_basebackup
  --incremental`, `pg_combinebackup`, `pg_verifybackup`, then a point-in-time
  restore of the combined backup (WAL from the pgBackRest archive) and a row
  check. Step durations and sizes are in the result row; no alert is expected.
  It needs `summarize_wal=on`, set in `compose.yaml` (a lab started before
  that change needs its containers recreated). It pauses the periodic
  pgBackRest backups after taking one, and waits for a 5-minute window without
  a requested checkpoint, because both of its backups are requested
  checkpoints.
- `statements-evicted` runs `pg_stat_statements.max` plus 500 statements that
  differ in a table alias, so entries are evicted and
  `PostgresStatementsEvicted` fires; it needs the extension in database
  `postgres` (created by `postgres/10-init-primary.sh`). `lock-blocked` also
  checks that `postgresql.client_session.count` shows sessions with wait
  event type `Lock`, that VictoriaLogs has the lock records of the blocker and
  the waiter and an activity sample of the waiter, and that the diagnosis
  event names the blocker (needs `python3` on the host).
- `temp-spill` sorts in database `app` with a `work_mem` of 1 MB, about
  23 MB of temporary files every 5 seconds from one session, so
  `PostgresTempFileSpill` fires.
- `dropped-index` runs two steady read loads for at least 15 minutes, then
  drops the index their select needs. In a database of its own the select gets
  slow (`PostgresStatementLatencyRegression`); in `app`, where it has a
  `statement_timeout` of 20 ms, it is cancelled (`PostgresRollbackRatioHigh`).
  Neither alert may be pending before the drop. The lab asks for 5 minutes of
  load in the last day where the pack asks for an hour.
- `top-query` runs a marker statement ten times in database `app` and waits
  up to 12 minutes for its `db.server.top_query` record; it checks the calls,
  the database, that no plan is attached and that the monitoring user ran no
  `PREPARE` or `EXPLAIN`. No alert is expected.
- `autovacuum-backlog` and `autovacuum-off` exercise the slow tier (every 5
  minutes, database `app` only): a table past its autovacuum threshold with
  `autovacuum_naptime` at one day, and `autovacuum` off with a table that has
  `autovacuum_enabled` false. The rules hold 5 to 15 minutes on top of the
  collection interval, so detection takes up to 20 minutes and each scenario
  sets its own timeouts (derived, not yet measured).
- `pgbouncer-pool-saturated` opens more transactions than the pool size.

The Collector's overhead is measured in [lab/overhead](../overhead).

### Names of a scenario's objects

A scenario whose sessions, tables, slots or database are what an investigator reads names them with a word that says
nothing about the fault: `obenhub_<word>` for an object, `slice1-<word>` for an application. To clean up after a killed
run, or to see which scenario an object belongs to:

| Scenario | Names |
|---|---|
| `lock-blocked` | table `obenhub_otter` (database `postgres`); applications `slice1-otter-a` (holds the lock), `slice1-otter-b` (waits) |
| `deadlock` | table `obenhub_heron` (database `app`) |
| `advisory-lock-held` | application `slice1-lynx` |
| `lock-table-saturated` | application `slice1-wombat` |
| `physical-slot-inactive` | slot `obenhub_stoat` |
| `slot-invalidated` | slot `obenhub_puffin` |
| `slot-retaining-wal` | slot `obenhub_plover` |
| `slot-near-loss` | slot `obenhub_bison`; application `slice1-bison` |
| `checkpoint-pressure` | database `obenhub_ibis` |
| `wal-spike` | table `obenhub_newt` (database `postgres`); application `slice1-newt` |
| `temp-spill` | application `slice1-gecko`; statement alias `obenhub_gecko`; file `/tmp/slice1-gecko.sql` on the primary |
| `backup-checksum-error` | table `obenhub_tapir` (database `postgres`) |
| `data-corrupted` | table `obenhub_koala` (database `postgres`) |

The other scenarios name their objects after what they do; their scripts have the names.
