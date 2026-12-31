# ADR 0009: Query-level and relation-scaled signals - cardinality

- Status: Accepted (owner, 2026-11-24; decision 7 added 2026-12-24,
  decision 10 on 2026-12-25, decisions 12 and 13 on 2026-12-31);
  decision 14 on 2026-12-31, proposed; the owner picked the three signals
- Date: 2026-11-24

## Context

Roadmap item F1 adds query-level telemetry from `pg_stat_statements`,
autovacuum and dead tuples, and wait events, and asks for a decision on
cardinality before any SQL. F5 adds sequence and invalid-index queries that
scale with the number of relations in the same way.

What the pinned `postgresqlreceiver` already does, read at contrib tag
v0.165.0 (`receiver/postgresqlreceiver/metadata.yaml`, `scraper.go`,
`templates/topQueryTemplate.tmpl`, `templates/querySampleTemplate.tmpl`) on
2026-11-24:

- Per-table metrics, enabled by default: `postgresql.rows` (attribute
  `state`, `live` or `dead`, from `n_live_tup` and `n_dead_tup`),
  `postgresql.operations`, `postgresql.table.size`,
  `postgresql.table.vacuum.count`, `postgresql.blocks_read`,
  `postgresql.index.scans`, `postgresql.index.size`. The SQL has no limit on
  the number of tables. The labs enable neither feature gate
  `receiver.postgresql.separateSchemaAttr` nor
  `receiver.postgresql.useOTelSemconv` (both alpha), so the scraper runs its
  legacy mode with one resource per table. No pack rule or dashboard panel
  read any of these metrics then (two panels do since, see decision 6).
- `postgresql.table.vacuum.count` counts manual vacuums only
  (`vacuum_count`); nothing reads `autovacuum_count`, the autovacuum
  thresholds or the `autovacuum` and `track_counts` settings.
- The checkpointer and background writer are covered by
  `postgresql.bgwriter.*`, enabled by default, reading
  `pg_stat_checkpointer` on PostgreSQL 17 and later.
- `postgresql.query.execution.time` (disabled by default) is
  `sum(total_exec_time)` from `pg_stat_statements` per database. It reads
  the view directly, so on a server without the extension every scrape
  reports an error (`client.go`, `getExecutionTimeStats`).
- Per-statement data exists only as log events, all disabled by default, in a
  signal at stability `development`: `db.server.top_query`,
  `db.server.query_plan` and `db.server.query_sample` (rows of
  `pg_stat_activity` with `wait_event_type` and `wait_event`).
- `db.server.top_query` reads up to `max_rows_per_query` statements
  (default 1000) `ORDER BY calls DESC` every
  `top_query_collection.collection_interval` (default 1m), turns the
  counters into deltas against the previous scrape, drops statements with no
  new execution time and emits the `top_n_query` (default 200) with the
  largest execution-time delta (`topQueryTemplate.tmpl`, `scraper.go`
  `collectTopQuery`). A slow statement outside the 1000 most called is not
  seen. The first scrape after a Collector start or a
  `pg_stat_statements_reset()` has no previous value, so it ranks by
  lifetime totals instead of recent load.
- For each emitted statement whose plan is not cached, `collectTopQuery`
  runs `PREPARE` and `EXPLAIN (FORMAT JSON) EXECUTE` on the monitored server,
  up to `max_explain_each_interval` (default 1000) per interval, whether or
  not `db.server.query_plan` is enabled; that event only decides whether
  the plan is emitted (`scraper.go`, `client.go` `explainQuery`).
- There is no wait-event metric.

The pack collects everything at 15 s (`packs/postgresql/README.md`,
"Collection interval"), and its `pg_stat_activity` reads are five scans in
two queries (F4).

## Decision

1. No metric series carries `queryid`, query text, a role, a table, an
   index or a sequence as an attribute from the pack's own SQL. The largest
   attribute set a pack query may emit is per database plus a value from a
   vocabulary that PostgreSQL defines (a state, a wait event type, a wait
   event name). Unconfirmed: whether extensions can add wait event names
   (custom wait events, LWLock tranches); if they can, the vocabulary is
   bounded in practice, not closed.
   Amended 2026-12-29: also one series per replication slot, subscription, standby connection and installed
   extension (`postgresql.extension.mismatched` of `queries-slow.yaml`: name, installed and default version),
   whose number follows what was set up on the server, not its statements or relations.
2. Query-level metrics are per-database totals from `pg_stat_statements`
   in pack SQL: execution time, calls, temporary blocks written, and the
   deallocation count from `pg_stat_statements_info`, which shows that
   statements are evicted and the totals undercount. The totals leave out the
   statements of the role the pack connects as (since 2026-12-26). A plain query on a
   server without the extension fails at parse time (`relation
   "pg_stat_statements" does not exist`, run on the slice1 PostgreSQL 18.7
   image), so these queries need a guard: `query_to_xml` behind a check of
   `pg_extension` returned no rows and no error in the same run. The first
   query settles which guard the pack uses. The receiver's
   `postgresql.query.execution.time` stays off: it would report an error on
   every scrape of a server without the extension.
3. The bounded top-K is the receiver's `db.server.top_query` event, shipped
   as logs to VictoriaLogs, never converted to metrics. It is off in the
   pack and on in the labs (slice1, and since 2026-12-26 every member of
   stage3, pgha and k8s) at a 5 m interval with `top_n_query: 20`,
   `max_rows_per_query: 200` and `max_explain_each_interval: 0`, so that
   the monitoring user runs no `EXPLAIN` on the monitored server;
   `db.server.query_plan` stays off. That 0 disables `EXPLAIN` (the source
   tests `explained < max_explain_each_interval`, false for 0) and that the
   config accepts it (`Validate` in `config.go` does not check the field)
   was confirmed by the `top-query` scenario in slice1 suite
   `slice1-20261125T185820Z-2edce7c`: two `db.server.top_query` records,
   no `EXPLAIN` from the monitoring user. Because the signal is at stability
   `development` and sees only the most called statements, no rule depends
   on it; it is a diagnostic stream.
4. Wait events are one `pg_stat_activity` scan grouped by `state`,
   `wait_event_type` and `wait_event`, which F4 also uses to merge the
   existing five scans into one. Only combinations present at scrape time
   produce series.
5. Signals whose cost grows with the number of relations (dead tuples as
   the autovacuum backlog, F5 sequences and invalid indexes) run in a second `sql_query`
   receiver of the pack with its own query file and a 5 m
   `collection_interval`, and are aggregated in SQL to one value per
   database. Rules over that tier use windows of at least two of its
   intervals, as the README rule for the 15 s tier already requires.
6. The receiver's per-table metrics keep their upstream defaults. The pack
   README states that they produce series per table without a limit and how
   to disable them on a database with many relations. No pack rule reads
   them; the dead-tuple signal of the pack is the per-database backlog of
   decision 5.
   Amended 2026-12-29: two dashboard panels read them, "Tables that grew most in 7 days"
   (`postgresql.table.size`) and "Scans in 7 days of the 100 largest indexes" (`postgresql.index.scans` and
   `postgresql.index.size`).

7. (2026-12-24) Which session blocks which is log records, never a metric:
   every 30 s, only while a lock wait exceeds 10 s, at most 10 blocker and 10
   waiter records per run from at most 20 `pg_blocking_pids()` calls, with
   `postgresql.lock.truncated` when something was left out
   (`packs/postgresql/queries-locks.yaml`). They carry raw statement text.
8. (2026-12-24) The names of the sequences behind decision 5's one value are
   log records: every 5 m, only above half of a sequence's range, at most 10
   (`packs/postgresql/queries-sequences.yaml`).
9. (2026-12-24) Deployed changes are log records, resent whole: a source sends
   a period again at every poll, with a heartbeat from the same read
   (the contract is in `agent/README.md`). Volume is bounded by the source's
   row limit and interval.
10. (2026-12-25) Activity samples are log records of the pack's own
    aggregate query, not the receiver's `db.server.query_sample`: every
    15 s the client sessions that are not idle, the monitoring role's left
    out, grouped by database, query id, state, wait event type and wait
    event, with their number and the longest running time; at most 20
    groups, the largest first, marked when groups were left out. They do
    not say which session it is, and hold no statement text: the query id
    joins `db.server.top_query` (a statement that waits for a table lock has
    none yet). No `pg_blocking_pids()`: decision 7 has the blockers. Off in
    the pack, like decision 3.

    The receiver's event writes one record per session, its only setting is
    a row limit without an order, and it calls `pg_blocking_pids()` for
    every session, where decision 7 allows 20 calls per run (contrib
    v0.167.0, `config.go` and `templates/querySampleTemplate.tmpl`). Execution
    time of both queries, median of 5, one run on PostgreSQL 18.7 with 2 CPUs
    on a busy machine, the aggregate still without the state and the mark;
    the sessions slept, so lock manager contention was not measured:

    | Sessions | Receiver's query | Aggregate |
    | --- | --- | --- |
    | 101, none waiting for a lock | 4.1 ms | 1.1 ms |
    | 301, none waiting for a lock | 16.1 ms | 2.3 ms |
    | 402, 100 waiting for one row | 50.4 ms | 3.4 ms |

11. (2026-12-27) The statements that write the WAL are log records: every
    60 s one per statement, summed over its entries of `pg_stat_statements`,
    the 20 with the largest cumulative `wal_bytes` and, with
    `pg_stat_statements` 1.11 or later, the 20 with the most per second since
    their earliest entry began, so at most 40; a query id and statement text
    are never metric attributes (`packs/postgresql/queries-wal.yaml`). Off in
    the pack, like decision 3. A reader takes the difference of two readings,
    exact only over the same entries (their number, earliest and latest
    start); a statement outside both groups is not seen.

12. (2026-12-31) Which Oracle session blocks which is log records of the
    pack's own query, never a metric: every 30 s on the primary, only while a
    wait on another session exceeds 10 s, at most 10 blocker and 10 waiter
    records, marked when sessions were left out
    (`packs/oracledb-dg/queries-locks.yaml`). They carry statement text whose
    literals and numbers are replaced by a pattern in SQL, which is not
    guaranteed to catch every value.

    Not the receiver's `db.server.query_sample`, which shows the chain
    correctly but costs too much (CDB19 19.33, contrib v0.167.0, lab trials of
    2026-12-31). From the CDB root with `CDB_OBJECTS` readable it joins
    `CONTAINERS(DBA_OBJECTS)` and `CONTAINERS(DBA_PROCEDURES)` by parallel
    query at every poll, also with no lock: about 266,000 buffer gets and 2.2 s
    of database time per poll over 150,139 objects (12 polls: 3,193,053 gets,
    26.2 s in the parallel servers). Without that grant it takes 17,776 gets and
    157 ms per poll and names no object of a PDB. It has no transaction age,
    writes every active session up to a row limit of 100 without an order, and
    needs `V$LOCK`, `DBA_OBJECTS` and `DBA_PROCEDURES`. A prototype of the
    pack's own query over `V$SESSION`, `V$TRANSACTION`, `V$CONTAINERS` and
    `V$SQLSTATS` took 99 gets with a chain of three, 40 to 50 ms, and 10 to
    30 ms with no lock.
13. (2026-12-31) Oracle activity samples are aggregates like decision 10:
    every 15 s the user sessions that are active, the project's own left out,
    grouped by container, SQL id, wait class and event, with their number and
    the longest current call, at most 20 groups, marked when groups were left
    out; no statement text and no user
    (`packs/oracledb-dg/queries-activity.yaml`). Off in the pack.

    Licences: no view that the queries of decisions 12 and 13 read is named in
    a pack list of the 19c Licensing Information User Manual (read whole on
    2026-12-31). The manual does not say in words that sampling `V$SESSION` is
    free, so a site that needs certainty asks Oracle.

14. (2026-12-31, proposed) The Oracle account limits are metrics that name
    the account (`oracledb.user.name`): refused logins, the machines they came
    from and the time since the lock (`queries-slow.yaml`), sessions and the
    profile's limit (`queries-primary.yaml`). Only accounts that exist. The
    sessions query gives at most 20 accounts per database, the refused logins
    one row per account and class for at most 20 accounts of each class.

    This differs from decision 1, which keeps a role out of the attributes: an
    alert about an account limit that does not name the account cannot be acted
    on, and here the query bounds the number of series. A name that matches no
    account, which may be a typed password, is never an attribute.

    The client machine (`oracledb.session.machine`) is on one series only, the
    count of refused logins, and names the machine with the most of them. It
    changes over time (pods, autoscaled hosts), and each new one starts a new
    series; with one row per account and class at most 40 are written at a
    time, however many machines retry. The other machines are in the audit
    trail.

## Consequences

- A database with any number of statements or relations adds a fixed,
  small number of series from the pack; query detail lives in logs, where
  volume is bounded by `top_n_query` and the interval, and the load on the
  monitored server by `max_rows_per_query`.
- Per-statement history in metrics (a time series per slow query) is not
  available; it is read from VictoriaLogs.
- The 5 m tier needs its own collection check:
  `PostgresCollectionIntervalTooLong` covers the 15 s tier only.
- Unconfirmed until run: that `pg_monitor` can read `pg_stat_statements`
  text and `pg_stat_statements_info` on every supported major, and how
  VictoriaMetrics treats staleness for a series written every 5 m. Both are
  checked by `packs:sql-test` and a slice1 run before the first rule over
  the slow tier.
