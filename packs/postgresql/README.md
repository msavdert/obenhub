# PostgreSQL pack

`queries.yaml` is the `sql_query` list every PostgreSQL target of the labs
shares (every 15 s), `queries-slow.yaml` the slow tier of queries whose cost
grows with the number of relations (every 5 minutes, see "Slow tier"); `rules.yml` and `tests/` are its alerts (group `postgresql`, and
`logical-replication` for subscriptions and logical slots, which fires only
where those exist). The metric list is generated:
[docs/reference/postgresql-pack-metrics.md](../../docs/reference/postgresql-pack-metrics.md).
Names follow [ADR 0006](../../docs/adr/0006-naming-contract.md).
`log-rules.yml` holds the LogsQL rules over the server log in VictoriaLogs
(authentication failures, PANIC, corruption and FATAL lines), evaluated by
each lab's vmalert-logs (`lab/mon/compose.base.yaml`; no unit test,
vmalert-tool takes no log input; `mise run lint:log-rules` checks the syntax).
`dashboards/postgresql.json` is the dashboard; slice1, pgha and k8s mount it.

## PostgreSQL version

Every query in `queries.yaml` and `queries-slow.yaml` has a `# pg-min: <N>` line in its comment block,
the lowest major it runs on. `mise run packs:sql-test` starts a throwaway
container of each supported major (15 to 19, the majors not end of life on
endoflife.date on 2026-11-23, plus 19, released 2026-11-19; images pinned in `tests/images.sh`), creates the
monitoring role and runs every query as `otel_monitor`: it must succeed from
`pg-min` up and fail with an SQL error below it. It is part of `mise run
check`. A query that fails on an older major loses only its own metrics; the others
still report, but it fails again on every scrape, one Collector error line each.
So that an install has none, `scripts/gen-pg-queries.py` writes
`queries-pg15.yaml` and `queries-pg16.yaml`: `queries.yaml` without the entries
whose `pg-min` is above that major (byte-identical otherwise); 17 and later use
`queries.yaml` itself. On PostgreSQL 15 or 16 set `OBENHUB_PG_QUERY_FILE` to the
file of the major (default `queries.yaml`). `mise run packs:queries-gen-check`
(part of `check`) fails on a stale or missing file; `packs:sql-test` also runs
each generated file's queries on its major, which must all succeed. The slow
tier has no variant (every entry is 15); the generator fails when that changes.

The test prints only ok or an SQL error per major. The reasons
below are not produced by it: they are read from `packs:catalog-diff` outputs
(16 to 17, 17 to 18, 15 to 16) on 2026-11-23 and 18 to 19 on 2026-11-24.

| Query (first metric) | pg-min | Reason |
| --- | --- | --- |
| `postgresql.io.operation` (with `operation_time`) | 16 | the view `pg_stat_io` (PostgreSQL 16 docs, monitoring-stats; the test fails it on 15) |
| `postgresql.replication_slot.invalidated` (with `inactive_age`) | 17 | `inactive_since`, `invalidation_reason` of `pg_replication_slots` |
| `postgresql.subscription.apply_worker_running` (with `last_msg_age`) | 17 | `pg_stat_subscription.worker_type` |
| `postgresql.subscription.conflict` | 15 | no rows below 18: the `confl_*` columns of `pg_stat_subscription_stats` (18, `confl_update_deleted` 19) are read as keys of `to_jsonb(t)` (roadmap E3) |

The other slot and subscription metrics (`replication_slot.count`, the number
of slots, 0 included; `replication_slot.active`,
`retained_wal`, `unconfirmed_wal`, `wal_status`, `safe_wal_size`,
`subscription.enabled`, `apply_error`, `sync_error`) run on 15 and 16. What
is not alerted on 15 and 16: `PostgresPhysicalSlotInactive` (it reads the
17-only `inactive_age`) and `PostgresLogicalSubscriptionNotStreaming` (it reads
the 17-only subscription metrics). `PostgresReplicationSlotInvalidated` also
fires there, for a slot with `wal_status` lost and no `invalidated` series,
without the reason attribute (a lost slot has a NULL `restart_lsn`, so the
retention alerts do not see it; auditor run on 15.20 and 16).
`PostgresLogicalApplyErrors`, the slot retention and `safe_wal_size` alerts,
and the unconfirmed-WAL branch of `PostgresLogicalSlotStalled` work there.

The other queries run on 15. `postgresql.subscription.sync_error` reads
`sync_error_count` below 19 and the sum of `sync_table_error_count` and
`sync_seq_error_count` from 19, the same way. `monitoring-role.sql` grants
`pg_use_reserved_connections` only where the role exists (16 and later).

`mise run packs:catalog-diff <old> <new>` (for example `17 18`) lists the
`pg_catalog` columns and functions the queries mention that were added,
removed or changed between two majors, from the same images. Run it when a
new major or minor is pinned; a new query takes its `pg-min` from the test.

## Statements and wait events

`postgresql.statement.*` and `postgresql.client_session.count` follow [ADR 0009](../../docs/adr/0009-query-and-relation-cardinality.md): per-database totals and one series per state and wait event, never a query or its id.

- Requirement: `pg_stat_statements` in `shared_preload_libraries` and `CREATE EXTENSION pg_stat_statements` in database `postgres`, the database the pack connects to (slice1: `shared_preload_libraries` in `lab/slice1/compose.yaml`, the extension in `lab/slice1/postgres/10-init-primary.sh`; stage3 and pgha: both through Patroni, `patroni.yml` and `post-bootstrap.sh`; k8s: a `pg_stat_statements.*` parameter in `lab/k8s/cnpg/cluster.yaml`, for which CloudNativePG does both). The monitoring role needs `pg_monitor`: `pg_read_all_stats` for the view and `pg_read_all_settings` for the preload check; a role without the latter gets no statement series and no error.
- Guard: the statement query is one statement for the totals and the eviction count (row kinds `database` and `instance`). It returns no rows and no error, so there are no `postgresql.statement.*` series and no alert, when the extension is missing from that database, when the library is not in `shared_preload_libraries`, or when the role lacks `pg_read_all_settings`. The SQL text is passed to `query_to_xml()` behind that check, because a plain query fails at parse time (and, preloaded or not, fails on a missing library). `mise run packs:sql-test` runs it on every supported major in each case: extension missing, extension created (rows), a role with no grants and a role with only `pg_read_all_stats` (no rows), and a server that does not preload the library (no rows).
- `postgresql.statement.execution_time`, `.call` and `.temp_block_written` leave out the statements of the role the Collector connects as, so give it a role that no application uses; a database where only the monitor works reads 0. They are gauges, not counters: a statement evicted from the view leaves the sum. Do not `rate()` them (a fall reads as a counter reset); the dashboard uses `deriv()` clamped at 0. `postgresql.statement.deallocation` is the cumulative eviction count and `PostgresStatementsEvicted` fires when it rises: the totals then undercount.
- `PostgresStatementLatencyRegression` compares the mean execution time of each database with its own median of the last day, counting only 5-minute windows with more than 1000 calls, and needs an hour of them (a pod that Kubernetes recreates keeps its history); when the time around the same hour a day or a week ago was longer than the median, that counts instead, so a daily job is quiet from its second day on and office hours from their second Monday. `PostgresRollbackRatioHigh` and `PostgresWalSpike` find their usual value the same way: the metrics store must keep at least eight days of series. A statement that is cancelled is not in the view; `PostgresRollbackRatioHigh`, which reads `pg_stat_database` and needs no extension, sees it. The reasons for the limits are next to the rules.
- `PostgresRecoveryConflicts` reads the receiver's optional metric `postgresql.query.conflicts`: five series per listed database and instance (ten per instance on slice1), always 0 on a primary.
- `PostgresRestarted` reads the start of the checkpointer in `pg_stat_activity`, which the monitoring role sees through `pg_read_all_stats` (part of `pg_monitor`); without it both `postgresql.postmaster.age` and `postgresql.server_processes.age` have no series and the alert cannot fire. Only a server that was collected in the hour before the start counts.
- `PostgresStatisticsReset` reads `postgresql.database.stats_reset_age`, from `pg_stat_database.stats_reset` of every database of the server: set by `pg_stat_reset()` and by a reset of one table's, index's or function's counters; empty, so no series, for a database never reset, a new one and after a crash recovery; kept across a clean restart (measured on 15, 18 and 19, on 16 and 17 without the table reset, 2026-12-29; index resets not tried). Only on a primary, where autovacuum runs, and for 5 minutes. A job that resets on purpose fires it each time.
- `postgresql.setting.value` has 18 numeric parameters per instance (the list is in `queries.yaml`), `postgresql.setting.pending_restart` one series per parameter that waits for a restart; both read `pg_settings` once per collection, and no text of a setting leaves the server.
- `PostgresConnectionStorm` reads `postgresql.session.established` (`pg_stat_database.sessions`, one series per database), so it needs no `log_connections`. It compares with the largest of three values of the cluster's busiest instance: the highest 5 minute rate around this time yesterday, the same a week ago, and the average of the last day. So a daily or weekly load is silent from its second time, a storm at the same hour as yesterday's stays silent, and one that goes on stops alerting after some hours. The week needs 8 days of retention.
- `PostgresAdvisoryLockHeld` reads `postgresql.advisory_lock.idle_hold_age`: the time since the last statement ended of the longest-idle client session that holds an advisory lock, a lower bound of the lock's age. A holder that runs statements or is idle in a transaction is not counted, so a lock leaked into a busy pooled server connection is not seen.
- `PostgresTempFileSpill` reads `pg_stat_database` through the receiver (`postgresql.temp.io`, `postgresql.temp_files`), so it needs no extension and sees only the listed databases. A file is counted when it is deleted and published after its transaction ends.
- Per-statement data is not a metric of the pack: the receiver's `db.server.top_query` log event is off in the pack and on in the labs: on slice1's primary, and on every member of stage3, pgha and k8s, where the primary moves (ADR 0009 decision 3; configuration and scenario in [lab/slice1](../../lab/slice1/README.md)). `control` of those three labs looks for a marker statement from every member.
- Two limits of that event (receiver v0.167.0, `collectTopQuery` in `scraper.go`; reproduced on 2026-12-26): the first read after a Collector start sends each statement's totals so far, and a statement is sent again only once its totals pass the last ones the receiver saw. After a crash or `pg_stat_statements_reset()` the usual statements are therefore missing, for about as long as they had been counted before; a restart of the Collector ends that.
- `postgresql.client_session.count` has the attributes `postgresql.session.state`, `postgresql.wait_event.type` and `postgresql.wait_event.name`; a missing value is the string `none`.

## I/O latency and cache hit ratio

`postgresql.io.operation` and `postgresql.io.operation_time` are `pg_stat_io` (PostgreSQL 16 and later; no series on 15) by backend group, object and operation, at most 48 series of each per instance; the folding and its reasons are next to the query in `queries.yaml`. The dashboard computes the latency as time per operation. No alert: a useful limit depends on the storage.

- `track_io_timing` is off by default, and then `postgresql.io.operation_time` has no series for relation data and the latency panels are empty; the operations are still counted. Turn it on for the whole server in `postgresql.conf`, not per database or role: the query reads the setting of its own session, and untimed sessions would lower the latency (a reload is enough; check its cost on your platform with `pg_test_timing`, PostgreSQL 18 docs, runtime-config-statistics). WAL (`object` `wal`, 18 and later) needs `track_wal_io_timing`, off by default too. slice1, stage3, pgha and k8s set `track_io_timing` on, and none of them sets `track_wal_io_timing`.
- The cache hit ratio is the receiver's `postgresql.blks_hit` and `postgresql.blks_read` (`pg_stat_database`, per listed database, catalogs included), off by default in the receiver and enabled in the pack's and the labs' receiver blocks. The receiver's `postgresql.blocks_read` is not used for it: at contrib v0.167.0 it reads `pg_statio_user_tables` only (user tables with their indexes and TOAST, no catalog), one series per table ("Series per table").

## Slow tier

`queries-slow.yaml` is read by a second `sql_query` receiver, `sql_query/obenhub-postgresql-slow` in `otelcol.yaml`, with `collection_interval: 5m` and `max_open_conn: 1`, so a catalog-heavy query never runs at 15 s on a busy primary ([ADR 0009](../../docs/adr/0009-query-and-relation-cardinality.md) decision 5; roadmap F1). Its series are one per database, except `postgresql.extension.mismatched` (one per installed extension, "Versions" below): `postgresql.autovacuum.pending_table.count` (tables whose `n_dead_tup` is above `autovacuum_vacuum_threshold + autovacuum_vacuum_scale_factor * reltuples`, storage parameters of the table honoured, tables with autovacuum disabled left out), `postgresql.autovacuum.disabled_table.count`, `postgresql.autovacuum.enabled`, `postgresql.track_counts.enabled`, `postgresql.sequence.highest_utilization` (the highest share of its range any readable sequence has used, the range ending at the owning integer column's maximum when that is lower than the sequence's `max_value`), `postgresql.sequence.unreadable.count`, `postgresql.index.invalid.count`, `postgresql.constraint.unvalidated.count` (details in the bullet below) and `postgresql.collection.slow_heartbeat`. Rules: `PostgresAutovacuumOff`, `PostgresAutovacuumBacklog`, `PostgresAutovacuumTableDisabled`, `PostgresSequenceNearExhaustion`, `PostgresInvalidIndex`, `PostgresSlowCollectionIntervalTooLong` and `PostgresSlowTierStalled` (group `postgresql-slow`).

- One instance reads one database. `pg_stat_user_tables` and `pg_class` show only the connected database, so the `database` of the receiver is the one database read and the attribute `postgresql.database.name` is `current_database()`. The fragment reads `OBENHUB_PG_SLOW_DATABASE`. To read another database, copy the `sql_query/obenhub-postgresql-slow` block under a new name (for example `sql_query/obenhub-postgresql-slow-sales`), set its `database`, and add it to the `receivers` of the metrics pipeline; the series differ by the database attribute and the rules group by it. For the names behind the sequence share ([Sequence records](#sequence-records)) copy `sql_query/obenhub-postgresql-sequences` the same way and add it to the logs pipeline `logs/obenhub-postgresql-sequences`. A database without tables of interest (the labs leave out `postgres`) needs no instance.
- The lab Collectors read database `app` only (slice1: primary, standby and subscriber; stage3, pgha and k8s: every node), the one with tables in every lab.
- On a server in recovery every slow-tier query except the heartbeat and the extension query returns no row: autovacuum does not run on a standby and its statistics are not those of the primary, so there is no backlog series there, and the series appear after a promotion.
- The threshold is the one the autovacuum launcher applies (PostgreSQL docs, "Routine Vacuuming"), evaluated from the statistics views. "Tables without recent writes" are not left out: autovacuum does not look at write recency, and no statistics view holds a last-write time. The insert-triggered threshold (13 and later) is not read.
- Sequence values need SELECT or USAGE on each sequence, which `pg_monitor` does not give: `pg_read_all_data` (opt-in, `monitoring-role.sql -v read_all_data=on`; the labs use it) or `monitoring-role-sequences.sql`. Without either the sequence query returns no row; the choice is described in [the guide](../../docs/guides/monitor/index.md), step 2.
- Invalid indexes (`postgresql.index.invalid.count`, `PostgresInvalidIndex`) and unvalidated constraints (`postgresql.constraint.unvalidated.count`, a dashboard panel with no alert: `NOT VALID` is a deliberate migration step, not a fault) are one value per database too. Partitioned parent indexes (`CREATE INDEX ... ON ONLY` leaves them invalid until the partitions' indexes are attached) and indexes a `CREATE INDEX` or `REINDEX` is building are left out through `pg_stat_progress_create_index`, which shows other users' rows to `pg_read_all_stats` (part of `pg_monitor`), so no grant beyond the role script is needed; the lock-table series (`postgresql.lock_table.entry.count`, `.limit`) are in the 15 s tier, from the same `pg_locks` scan as the lock waits, and need no new grant (the lock-wait query already reads `pg_locks` as the monitoring role).
- The cost grows with the number of tables of the database (one `pg_options_to_table` call per table); at 5 minutes that is 12 scans an hour. Not measured on a database with many tables.

## Versions

A member left on another minor release, or with older or missing extension files, shows nothing until it is promoted. A major near the end of its community support shows nothing at all.

- `postgresql.server.version` (15 s tier) is `server_version_num` of the running server. `PostgresStandbyVersionDiffers` compares each standby with the primary of its cluster.
- `PostgresMajorVersionEndOfLife` reads the major from the same series and fires when the community support of that major ends in less than 180 days (`obenhub.postgresql.end_of_life.limit`, in seconds) or has ended: one info alert per cluster and major, with the number of members on it. The dates of 14 to 19 are in the rule and in the dashboard table "Community support of the major version", from [the versioning policy](https://www.postgresql.org/support/versioning/); `mise run eol` compares both with endoflife.date and reports a released major that is missing. A major older than 14 counts as ended, one newer than the table is silent until it is added. Unit tests only: no lab runs a major near its end.
- `postgresql.extension.mismatched` (slow tier) has one series per extension installed in the slow tier's database, on a standby too: 1 when the installed version (`postgresql.extension.version`, the catalog, which a standby has from the primary) is not the `default_version` that the control files of this host offer (`postgresql.extension.default_version`, absent when the host has no files). Version strings are compared for equality, never ordered. `PostgresStandbyExtensionDiffers` fires when a standby's files offer another version than the primary's, or none; an installed version behind the files on every member (`ALTER EXTENSION UPDATE` not run) is shown in the dashboard table "Versions: server and extensions" and raises no alert.

Limits:

- Only the connected database's extensions. An extension installed only in another database is not compared unless that database has a slow-tier receiver of its own.
- Only what the control file declares: two builds of a package with the same `default_version` look equal.
- The library a session has loaded is not visible. PostgreSQL 18 has `pg_get_loaded_modules()`, which lists the modules of the current session only; not read.
- A control file that does not parse, of any extension on the host, installed or not, makes `pg_available_extensions` fail (checked on 15.20 and 18.7, 2026-12-29), and that member has no extension series. On the primary this silences `PostgresStandbyExtensionDiffers` for the whole cluster once its last sample is 10 minutes old: there is nothing to compare with. `PostgresSlowTierStalled` stays quiet, because the slow tier's heartbeat is a query of its own, and no other alert watches for it. To see it: the Collector logs the failed query of the slow-tier receiver, and `SELECT * FROM pg_available_extensions` on that server names the file.

## Lock records

`queries-locks.yaml` is read by `sql_query/obenhub-postgresql-locks` every 30 s in a logs pipeline of its own: while a
session has waited more than 10 s, one log record per blocking and waiting session (at most 10 of each), with the attributes
`postgresql.lock.role`, `postgresql.lock.truncated` and `postgresql.lock.clause` (the row lock the statement ends with, which the cut of the text at 200 characters would hide), and where each session came from: `network.peer.address`, `network.peer.port` (-1: a Unix socket) and `postgresql.backend.connection.start`. The file's header has the bounds, the cost, the attribute names and how to leave it out;
`db.query.text` is raw statement text, which may hold personal data, and the client address can be a person's machine.

## Activity samples

`queries-activity.yaml` is off in the pack ([ADR 0009](../../docs/adr/0009-query-and-relation-cardinality.md), decision 10) and on
for slice1's primary: every 15 s one log record per group of sessions that are not idle, by database, query id, state and
wait event, at most 20, with their number and the longest running time. The file's header has the bounds, the cost and the
attribute names. To use it, copy `sql_query/obenhub-postgresql-locks` and `logs/obenhub-postgresql-locks` of `otelcol.yaml` under
another name, with this file and `collection_interval: 15s`. On
Kubernetes also add the file to the ConfigMap of the pack; the Helm values have no block for it. `postgresql.queryid` joins the
records to the statements of `db.server.top_query`, except where it is empty (the header says when).

## Sequence records

`queries-sequences.yaml` is read by `sql_query/obenhub-postgresql-sequences` every 5 minutes, on the slow tier's database,
in a logs pipeline of its own: one log record per sequence above half of its usable range, at most 10, highest first
(`postgresql.sequence.name`, `.schema`, `.column`, `.utilization`). It gives the names behind
`postgresql.sequence.highest_utilization`, computed the same way.

## WAL records

`queries-wal.yaml` is off in the pack ([ADR 0009](../../docs/adr/0009-query-and-relation-cardinality.md), decision 11) and on
in slice1 (the primary), pgha and k8s: every 60 s one log record per statement of `pg_stat_statements` (database and query id, summed
over its entries) in two groups, at most 40: the 20 with the most WAL in total and the 20 with the most per second since
their earliest entry began (`postgresql.queryid`, `db.query.text`, `postgresql.statement.wal.written`,
`postgresql.statement.entries`). The second group needs `stats_since`, which the view has with `pg_stat_statements` 1.11
or later: it comes with PostgreSQL 17, and an upgraded server has it after `ALTER EXTENSION pg_stat_statements UPDATE`.
Without it the group is empty, so a new writer is missed while 20 older statements have written more in total. The
diagnosis event of `PostgresWalSpike` subtracts two readings and names what each statement wrote, as a lower bound where
the two sums are not over the same entries. The file's header has the bounds, the cost, the attribute names and what is
not in the records. It needs `CREATE EXTENSION pg_stat_statements` in the database the
receiver connects to, in a schema of its search path, the library in `shared_preload_libraries` and `pg_monitor`;
without the extension every read fails. To use it, copy `sql_query/obenhub-postgresql-locks` and
`logs/obenhub-postgresql-locks` of `otelcol.yaml` under another name, with this file and `collection_interval: 60s`. On
Kubernetes also add the file to the ConfigMap of the pack; the Helm values have no block for it. `db.query.text` is
statement text, cut after a password-like word, and may hold personal data.

## Series per table

The upstream `postgresql` receiver's per-table metrics are enabled by default and produce one series per table (and per index for `postgresql.index.*`) with no limit: `postgresql.rows`, `postgresql.operations`, `postgresql.table.size`, `postgresql.table.vacuum.count`, `postgresql.blocks_read`, `postgresql.index.scans` and `postgresql.index.size` (ADR 0009, decision 6, read at contrib v0.165.0). No rule of the pack reads them, and two panels do: "Tables that grew most in 7 days" (`postgresql.table.size`) and "Scans in 7 days of the 100 largest indexes" (`postgresql.index.scans`, `postgresql.index.size`). On a database with many relations, switch them off in the receiver block of the Collector configuration:

```yaml
receivers:
  postgresql/obenhub-postgresql:
    metrics:
      postgresql.deadlocks:
        enabled: true
      postgresql.temp.io:
        enabled: true
      postgresql.temp_files:
        enabled: true
      postgresql.rows: {enabled: false}
      postgresql.operations: {enabled: false}
      postgresql.table.size: {enabled: false}
      postgresql.table.vacuum.count: {enabled: false}
      postgresql.blocks_read: {enabled: false}
      postgresql.index.scans: {enabled: false}
      postgresql.index.size: {enabled: false}
```

Not run in a lab: the `enabled: false` form is the receiver's metric setting (the same setting as the three metrics above, with `false`), unconfirmed for these seven names until a run.

An index without a scan has a panel and no alert, for three reasons. The metric does not say whether the index enforces a primary key, a unique or an exclusion constraint, and such an index is needed without any scan: in slice1's store `order_lines_pkey` has 0 scans in 7 days. A job that runs once a quarter is outside every window the labs keep (15 days). And nothing about an unused index is urgent, while dropping one that is needed is a fault.

Two limits of that panel. The receiver writes the table and index name without the schema, so where two schemas of one database hold the same names (one schema per tenant, for example) both land in one series and the row's scans and size are wrong, by orders of magnitude for the scans; the feature gate `receiver.postgresql.separateSchemaAttr` separates them, and the panel's groupings would then need `postgresql.schema.name` (read at contrib v0.167.0, not run). And the query reads 7 days of samples of every index of the cluster, not only of the 100 shown.

## Checks

`scripts/check-pack-names.py` (part of `mise run check`) fails when a pack
metric has no unit, ends in a unit word, has an undotted attribute, or has the
name of a postgresqlreceiver metric (`upstream-receiver-metrics.txt`).

`scripts/check-series-vanished.py` (`mise run lint:series-vanished`) fails when
the metric list of `PostgresSeriesVanished` in `rules.yml` differs from
`queries.yaml`; the one metric left out on purpose (the heartbeat) is listed,
with the reason, in the script.

## Collection interval

The rules assume 15 s for every source of the pack: the `postgresql` receiver
and each `sqlquery` receiver that reads `queries.yaml` set
`collection_interval: 15s` in every lab. A window holds at least two
collections: `[30s]` for the latest value, `[75s:15s]` and `[45s:15s]` for
the sustained-condition tiers. A source set to 60 s would leave those windows
with one sample or none, so the rules would go quiet or flap without an
error; `PostgresCollectionIntervalTooLong` fires when the samples of
`postgresql.collection.heartbeat` are on average more than 20 s apart. To
collect slower, widen every window to at least twice the new interval first.
`PostgresTargetAbsent` also needs the Collector's own metrics every 15 s
(`interval: 15000` of the periodic reader, as in `packs/collector/otelcol.yaml`):
above 20 s it never fires, and `CollectorSelfMetricsIntervalTooLong` (Collector pack) says so. The optional certificate check is not one of these
sources: every hour by default ("Server certificate").

The slow tier is collected every 5 minutes (`sql_query/obenhub-postgresql-slow`, `collection_interval: 5m`) and its rules, in group `postgresql-slow`, are sized for that: `[10m]` for the latest value (two collections), `[15m]` for presence (three), `[30m]` for the interval check (six), and a `for` that is a multiple of 5 minutes, so detection takes up to one interval plus the hold (`PostgresAutovacuumOff` and `PostgresSequenceNearExhaustion` 5 m, `PostgresAutovacuumBacklog` and `PostgresAutovacuumTableDisabled` 15 m, `PostgresStandbyExtensionDiffers` 10 m). Every rule over a slow-tier series uses `last_over_time` over such a window and does not read the series directly or rely on staleness: how long VictoriaMetrics keeps a 5 minute series as the latest value is not confirmed here. `PostgresSlowCollectionIntervalTooLong` fires when the samples of `postgresql.collection.slow_heartbeat` are on average more than 450 s apart over 30 minutes, and `PostgresSlowTierStalled` when a database that reported it in the last hour has sent none for 15 minutes. `PostgresSeriesVanished` does not watch these series: its 2 minute window is shorter than their interval (`scripts/check-series-vanished.py` fails when one is added to it). To collect the slow tier slower, widen every window of that group to at least twice the new interval first.

## DDL log (optional)

With `log_statement = ddl` the server logs every query string that holds a DDL command; the fragment's log pipeline
collects it, and the diagnosis event lists it as a change ([agent/README.md](../../agent/README.md#ddl-log)). The cost
is one log line per such query string; a migration or an application that creates temporary tables writes many (not
measured). Nothing in this project turns the setting on for you: set it on the server (a reload is enough).

The line is the raw statement, passwords included, so the fragment's log pipeline cuts it, on by default
(`transform/obenhub-postgresql-cut-secrets` in `otelcol.yaml`): the text after a word that holds `password`, `passwd`
or `secret`, or after `://`, becomes `***[cut]`. What it does not catch is listed in
[agent/README.md](../../agent/README.md#ddl-log), and the server's own log file keeps the statement whole: prefer
`\password`. A line that is not jsonlog has no `error_severity` and is replaced whole.

## Server certificate

`otelcol-certificate.yaml` is an optional add-on of the [Collector fragment](#collector-fragment) for a server with TLS
on: merge it after `otelcol.yaml` (one more `--config`). It is not part of the fragment because on a server without TLS
every check fails and logs an error. SQL has no source for the expiry, so it uses the upstream `tls_check` receiver
(tlscheckreceiver, alpha, contrib v0.167.0, in the contrib distribution): `tlscheck.time_left`, the seconds the
certificate has left, negative after the expiry, with the certificate's issuer and common name as attributes. It does
not verify the certificate, so an expired or self-signed one is read too. The alert is `PostgresCertificateExpiring`
(under 14 days, critical under 3 days), the dashboard panel "Server certificate: time left". A check that fails writes no
series, so the alert ends 3 h after the last check that succeeded; `PostgresCertificateCheckStopped` then fires while
the server is collected, until a check succeeds or 7 days after the last one. An installation without the add-on never
has the series and is silent. Where TLS is switched off on purpose, silence that alert or let it end.

`OBENHUB_PG_CERT_TARGETS` is a YAML list, normally with one target (of several, the expiry alert and the panel take
the certificate with the least time left and the alert names its `tlscheck.target`; a check that stops is reported per
target, also for a target that was renamed or taken out, for 7 days):

| PostgreSQL | Target | What is read |
| --- | --- | --- |
| 17 and later | `[{endpoint: "db1.example.net:5432"}]` | the certificate the server serves, by direct TLS (tried on 18.7 and 19.0, 2026-12-29) |
| 15 and 16 | `[{file_path: /path/to/server.crt}]` | the file: the Collector must reach it and read it. A renewed file that was never reloaded looks fine while the old certificate is served. PostgreSQL 16 refuses the direct TLS of an `endpoint` target (tried, 2026-12-29) |

- One series for the server certificate. The receiver reported the leaf of a file that holds the leaf and then the CA
  (tried with 0.167.0); the expiry of the CA or an intermediate is not watched.
- Cost of a check of an `endpoint` target: one line in the server log, `LOG:  received direct SSL connection request
  without ALPN protocol negotiation extension` (18.7 and 19.0). Hence the default interval of `1h`
  (`OBENHUB_PG_CERT_INTERVAL`), 24 lines a day. Keep it at `1h` or less: the alerts look back 3 h, so an interval above
  that leaves gaps and fires `PostgresCertificateCheckStopped`. A renewed certificate resolves the expiry alert only at
  the next check.
- Software that renews late by design needs a lower warning limit than 14 days. CloudNativePG 1.31.0 renews the
  certificates it manages "with automatic renewal 7 days before expiration (within a 90-day validity period)"
  (`docs/src/certificates.md`; `EXPIRING_CHECK_THRESHOLD`, default 7, in `operator_conf.md`, both read at v1.31.0), so
  the default warning would fire for a week in each period: record `obenhub.postgresql.certificate_expiry.limit` with
  `severity="warning"` below 7 days (the critical default of 3 days fits). The add-on is not wired into the Kubernetes install of this repository.

## Parameters that differ on purpose

`PostgresStandbySettingDiffers` fires for every standby whose value differs from the primary's. A difference that is
meant is left out by a recorded series with the value 1, in a rule file of the installation next to the pack's:

```yaml
groups:
  - name: postgresql-parameters
    rules:
      # this parameter, on every standby of every cluster
      - record: obenhub.postgresql.standby_setting.ignore
        expr: vector(1)
        labels:
          postgresql.setting.name: work_mem
      # this parameter, on one member only
      - record: obenhub.postgresql.standby_setting.ignore
        expr: vector(1)
        labels:
          obenhub.cluster.name: orders
          service.instance.id: orders-report
          postgresql.setting.name: max_wal_size
```

A record for one member carries both `obenhub.cluster.name` and `service.instance.id`; with one of the two it leaves out
nothing. A standby with a smaller `max_connections`, `max_worker_processes`, `max_wal_senders`,
`max_prepared_transactions` or `max_locks_per_transaction` than its primary stops replaying: do not record those for a
lower value.

## Monitoring role without pg_read_all_settings

`monitoring-role-limited.sql` grants `pg_read_all_settings` only where the caller may. Without it `pg_settings` does not
show the parameters that only superusers and members of that role see, so `PostgresPendingRestart` does not report a
pending restart of any of them: `shared_preload_libraries`, `config_file`, `data_directory`, `external_pid_file`,
`hba_file`, `hosts_file`, `ident_file`, `jit_provider`, `unix_socket_directories` (all the postmaster parameters hidden
from a login role without it on 19.0, 2026-12-29).

## Thresholds

Every policy threshold is a production default in the rule that a lab can override with a recorded series; the series, defaults and units are in the generated table [postgresql-pack-alerts.md#thresholds](../../docs/reference/postgresql-pack-alerts.md#thresholds).

## Collector fragment

`otelcol.yaml` is the Collector fragment of this pack: receivers, processors and the pipelines named `*/obenhub-postgresql*`, exporting to `otlp_http/obenhub`. It needs the base in [`../otelcol-base.yaml`](../otelcol-base.yaml) (exporter and extensions) and the files of this pack at `/etc/otelcol-contrib/packs/postgresql/`. The lab Collector configurations stay hand-written. `mise run lint:otelcol` validates the fragment with its base, starts the Collector once with it (a receiver that cannot reach its target is fine, one that cannot start is not), and fails when a lab block differs from it, except in hosts, ports, endpoints, targets, usernames and TLS settings, identity values, and the entries of `ALLOW` in `scripts/check-otelcol-fragments.py`, each with a reason; a lab credential must stay an `${env:...}` reference ([ADR 0005](../../docs/adr/0005-lab-collection-topology-and-packs.md) decision 3).

Variables:

| Variable | Meaning | Example |
| --- | --- | --- |
| `OBENHUB_CLUSTER_NAME` | obenhub.cluster.name, unique within the backend (ADR 0006 decision 7) | `pgha` |
| `OBENHUB_PG_CA_FILE` | CA file that verifies the server certificate | `/etc/otelcol-contrib/tls/ca.crt` |
| `OBENHUB_PG_CERT_INTERVAL` | only `otelcol-certificate.yaml`: time between two checks, unset means `1h` | `1h` |
| `OBENHUB_PG_CERT_TARGETS` | only `otelcol-certificate.yaml`: a YAML list, normally one target ("Server certificate") | `[{endpoint: "db1.example.net:5432"}]` |
| `OBENHUB_PG_DATABASES` | databases the receiver connects to, a YAML list | `[postgres, app]` |
| `OBENHUB_PG_HOST` | PostgreSQL host; also server.address | `db1.example.net` |
| `OBENHUB_PG_INSTANCE_ID` | service.instance.id, unique within the cluster | `pgha-1` |
| `OBENHUB_PG_LOG_GLOB` | glob of the jsonlog files | `/var/log/postgresql/postgresql-*.json` |
| `OBENHUB_PG_PASSWORD` | its password; from a secret store, never a file in a repository |  |
| `OBENHUB_PG_PORT` | PostgreSQL port; also server.port | `5432` |
| `OBENHUB_PG_QUERY_FILE` | the fast tier's file in this directory, unset means `queries.yaml`, empty stops the Collector at start; `queries-pg15.yaml` or `queries-pg16.yaml` on those majors ("PostgreSQL version") | `queries-pg16.yaml` |
| `OBENHUB_PG_SLOW_DATABASE` | the one database the slow tier reads ("Slow tier" below) | `app` |
| `OBENHUB_PG_SSLMODE` | sslmode of sql_query | `verify-full` |
| `OBENHUB_PG_TLS_INSECURE` | true turns TLS off for the postgresql receiver; keep it consistent with the sslmode | `false` |
| `OBENHUB_PG_USER` | monitoring role (packs/postgresql/monitoring-role.sql) | `otel_monitor` |
| `OBENHUB_SERVICE_NAMESPACE` | service.namespace of every series | `obenhub-lab` |
