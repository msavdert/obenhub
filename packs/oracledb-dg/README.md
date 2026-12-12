# Oracle Data Guard pack

`queries.yaml` is the `sql_query` list read on both databases of a Data
Guard pair through a `SYSDG` connection (ADR 0008 decisions 4 and 5). The
metric list is generated:
[docs/reference/oracledb-dg-pack-metrics.md](../../docs/reference/oracledb-dg-pack-metrics.md).
Names follow [ADR 0006](../../docs/adr/0006-naming-contract.md) under the
receiver's namespace `oracledb.*`; `scripts/check-pack-names.py` fails when a
name equals an `oracledbreceiver` metric (`upstream-receiver-metrics.txt`,
contrib v0.164.0).

`queries-primary.yaml` holds the queries that only the primary can answer
(the state of the `C##OBENHUB_*` and `OBENHUB_*` accounts from `DBA_USERS`, the expiry
and status of every non-Oracle-maintained account in every open container from `CDB_USERS`, and the
diagnostic incidents from `V$DIAG_INCIDENT`, which a mounted standby does not serve; the top 10 clients by session count from `V$SESSION`, suspended resumable statements per container from `CDB_RESUMABLE`, the top 10 temporary-space consumers from `V$TEMPSEG_USAGE`, the oldest open transaction and the longest active call per container from `V$TRANSACTION` and `V$SESSION`, and the redo log switch rate and the archived non-current redo log groups per thread from `V$LOG_HISTORY`, `V$THREAD` and `V$LOG`). One receiver that connects to the primary only reads
it (`sql_query/primary_account`, `lab/oracle/files/otelcol-obs.yaml`).

`queries-slow.yaml` holds the queries whose cost grows with the data dictionary, read by their own receiver every 5 minutes on one connection (`sql_query/primary_slow`; the sql_query receiver has one interval per receiver and no per-query interval: `receiver/sqlqueryreceiver/config.go` and `internal/sqlquery/config.go` at contrib v0.166.0, see the header of `queries-slow.yaml`). It holds `oracledb.foreign_key.unindexed.count` (ADR 0010 tier 2, group 4): per container and owner the number of enabled foreign keys whose columns are not the leading columns of any index of the child table, Oracle-maintained schemas left out, from `CDB_CONSTRAINTS`, `CDB_CONS_COLUMNS`, `CDB_IND_COLUMNS` and `CDB_USERS` (no grant: `SYSDG` reads them; cost history and measurements: header of `queries-slow.yaml`). It is shown on the dashboard and in the runbook and has no alert: an unindexed key is a design finding, not an incident. The same file holds `oracledb.sql.max_version_count` (ADR 0010 tier 2, group 5): per open container the highest `VERSION_COUNT` of any statement in `V$SQLAREA`, 0 when there is none, no SQL_ID attribute (unbounded over time, ADR 0009; the runbook has the query that names it); `SYSDG` reads it without a grant and it took 0.05 to 0.16 s per run on 2800 cursors of the lab's CDB19. `OracleHighCursorVersionCount` fires above 100 versions for 10 minutes, unless the lab sets `obenhub.oracledb.sql_version_count.limit`. The same file holds `oracledb.sequence.nocache.count` and `oracledb.sequence.small_cache.count` (ADR 0010 tier 2, group 6): per open container the number of sequences with `CACHE_SIZE` 0 and with 1 to 19, Oracle-maintained schemas left out, from `CDB_SEQUENCES` and `CDB_USERS` (no grant: `SYSDG` reads them; 0.00 to 0.06 s per run on CDB19; no sequence or owner name attribute, ADR 0009). They are shown on the dashboard and in the runbook and have no alert: a NOCACHE sequence can be deliberate. `OracleSequenceContention` reads `oracledb.wait_event.time` for `row cache lock` and `enq: SQ - contention` summed (the group 1 query, no second query; `row cache lock` appeared in the lab at about 1.9 s per second from three sessions on one NOCACHE sequence, `enq: SQ - contention` did not, `row cache mutex` is not read) and fires above 0.5 s per second over 5 minutes, with a hold of 5 minutes, unless the lab sets `obenhub.oracledb.sequence_wait.limit`. `OracleCursorMutexContention` reads `oracledb.wait_event.time` for `cursor: pin S wait on X` (the group 1 query, no second query; only that event, see the rule comment) and fires above 0.5 s per second over 5 minutes, with a hold of 5 minutes, unless the lab sets `obenhub.oracledb.cursor_mutex_wait.limit`. `OracleTMLockContention` reads `oracledb.wait_event.time` for `enq: TM - contention` (the group 1 query, instance-wide, no second query for the counter; `V$SYSTEM_EVENT` credited the time of waits that were still running in the lab trial of 2026-12-07: 1225.9 s and 3 `TOTAL_WAITS` at the alert with three sessions still waiting, one run, other events not measured; the rule uses the time only) and fires above 0.5 s per second over 5 minutes, with a hold of 5 minutes, unless the lab sets `obenhub.oracledb.tm_wait.limit`. The same file holds `oracledb.sql.multi_plan.count` and `oracledb.sql.max_plan_count` (ADR 0010 tier 2, group 7): per open container the number of SQL_IDs with two or more distinct `PLAN_HASH_VALUE`s among their child cursors in `V$SQL` and the highest number of plans of one SQL_ID, Oracle-maintained parsing schemas and plan-less children (`PLAN_HASH_VALUE` 0) left out, no SQL_ID attribute (ADR 0009); `SYSDG` reads `V$SQL` and `CDB_USERS` without a grant and it took 0.6 s per run on 3400 cursors of the lab's CDB19, and 0.13 to 0.24 s since `CDB_USERS` is read once into a materialized subquery (read inline, the join ran the recursive `DBA_USERS` statement for every cursor and grew the Collector session's PGA by 0.4 to 3 MB per run: header of `queries-slow.yaml`) (`V$SQLSTATS` cannot be used: one row per SQL_ID and no parsing schema column). They are shown on the dashboard and in the runbook and have no alert: adaptive cursor sharing gives a statement several plans on purpose, so the gauge would stay above 0 wherever it is in use. The same file holds the Scheduler job signals (ADR 0010 tier 3, group 1), all from `CDB_SCHEDULER_JOB_RUN_DETAILS`, `CDB_SCHEDULER_JOBS`, `CDB_SCHEDULER_RUNNING_JOBS` and `CDB_USERS`, jobs of Oracle-maintained owners left out, at most 20 jobs per container and only jobs in a bad state (never a series per run): `oracledb.scheduler.job.failed_runs` and `.last_failure_age` (jobs with a run `FAILED` in the last hour, `OracleSchedulerJobFailed`), `oracledb.scheduler.job.broken` and `.failure_count` (jobs `BROKEN`, `OracleSchedulerJobBroken`), `oracledb.scheduler.job.elapsed` and `.max_run_duration` (running jobs that reached their own `MAX_RUN_DURATION`, or 900 s, `OracleSchedulerJobRunningLong`, which compares with the job's own maximum and with 4 hours when it has none, unless the lab sets `obenhub.oracledb.scheduler_job_run.limit`). All three alerts are `warning` (the pack has no `info` tier). `SYSDG` reads the three `CDB_` views without a grant (lab read of 2026-12-12 on CDB19, no ORA-00942) and they run 0.19, 0.43 and 0.44 s per run with no job in a bad state; each reads `CDB_USERS` once in a materialized subquery, and the Collector's slow-receiver session stayed at 3.77 MB used and 4.7 MB allocated for 56 minutes after the deploy, including two scenario runs with jobs in a bad state (the header of `queries-slow.yaml` has the sources and the log names). The `ORA$AT_*` autotask jobs belong to `SYS` and are left out with the other Oracle-maintained owners.

Top SQL is the oracledb receiver's `db.server.top_query` event, not a metric (ADR 0009 decision 3): it is off in this pack's fragment and on in the lab ([`lab/oracle/files/otelcol-obs.yaml`](../../lab/oracle/files/otelcol-obs.yaml), receiver `oracledb/primary_topquery`, a logs pipeline only). Read at contrib v0.166.0: every `top_query_collection.collection_interval` (the lab: 5 minutes, receiver tick 1 minute) the receiver reads the cursors of `V$SQL` active since the previous read, at most `max_query_sample_count` rows (1000; its SQL has no `ORDER BY`, so on an instance with more active cursors the subset is arbitrary), turns the counters into deltas against its own cache, drops cursors with no new execution or a negative delta (aged out and loaded again) and emits the `top_query_count` (20) with the largest elapsed-time delta, with `oracledb.sql_id`, `oracledb.plan_hash_value`, `db.namespace` (the container) and the executions, elapsed time (seconds), CPU and buffer gets of the delta. A cursor the previous collection did not see is only remembered and appears from the next collection. The statement text is obfuscated (literals become `?`, comments are dropped; identifiers are kept, `KeepIdentifierQuotation`, `obfuscate.go` at v0.166.0), and literals are all the obfuscator hides, so any other secret in a statement text would be shipped. Whether `V$SQL` holds the password of a `CREATE USER ... IDENTIFIED BY` or `ALTER USER ... IDENTIFIED BY` in `SQL_TEXT` is unverified: no such statement was in `V$SQL` of CDB19 on 2026-12-09 (`m12.log`) and a password statement was not run to find out. If Oracle keeps it as typed, an unquoted password (an identifier, not a literal) would reach VictoriaLogs when the statement is among the 20 slowest of a collection, which a short DDL rarely is but is not excluded. The event is off in this pack; before switching it on in production, run one `ALTER USER ... IDENTIFIED BY` with a throwaway password on a test database and read `V$SQL` for it, and keep the log store's access as narrow as the database's `V$SQL`. The statement text is obfuscated; the plan the receiver attaches is not (its predicates keep literals, for example `"A"."ID"<=100`), so the lab Collector drops `oracledb.query_plan` (about 34 KB per record, 70 percent of the volume of a collection on CDB19). The user of the receiver needs `SELECT` on `V$SQL`, `V$SQL_PLAN_STATISTICS_ALL` and `CDB_PROCEDURES` (receiver README; without them `ORA-00942`, measured with `C##OBENHUB_MON` on 2026-12-09). They are not in [`deploy/oracle/monitoring-user.sql`](../../deploy/oracle/monitoring-user.sql) because the event is off here and `V$SQL` holds the text of every session's statements; the lab grants them in `lab/oracle/scripts/mon-lib.sh` (`TOPQUERY_VIEWS`, run by `provision.sh`). Cost on CDB19 of the receiver's two statements, per collection, from `V$SQL` (`obenhub-runs/t2g7`, 2026-12-09): the top-SQL statement took 1.7 s elapsed and 0 buffer gets (`m6.log`), 2.6 s and 2 (trial 3), 2.5 s and 2 (the trial after the audit, `trial-r2.log`), and 3.6 s and 14 in `m11.log`, where a second child of the same statement had 8183 buffer gets in total (0 executions recorded); so count on 2 to 4 s per collection, not the 1.7 s best case. The plan read of 20 cursors took 0.4 to 0.6 s (83 buffer gets in `m7.sql`, 0 in the two trials; the plan is read whether or not it is shipped). The statements of this pack and of the receiver are in the stream themselves.

## Oracle version

Tested through the Collector on 19.33 only (the `CDB19` pair, 2026-11-13). The
queries of this pack, `queries-primary.yaml` and the
[backup pack](../oracledb-backup/queries.yaml) also ran as SQL*Plus
statements on 19.32, 19.33 and 26ai (23.26.3) primaries on 2026-11-24, as
SYSDBA: every query ran and returned its metric columns. That the managed recovery process
disappears when apply is stopped was observed in the apply-stopped trial runs
of 2026-11-14 (`lab/oracle/results/runs.jsonl`).

A query that needs a newer release carries `# ora-min: <version>` in its
comment block (none does yet). `mise run packs:oracle-sql-test [SID ...]`
runs every query of the three Oracle query files once per lab database
(default `CDB19 CDB19B CDB26`) and compares the result with `ora-min`;
`mise run packs:oracle-catalog-diff <old SID> <new SID>` (for example `CDB19B
CDB19` or `CDB19 CDB26`) lists the dictionary relations and columns the
queries read that differ. Both need ssh to the lab host of
`lab/oracle/pair.sh`, so they are not part of `mise run check`: run them when a
release update or a new release lands on the lab. The 19.32 to 19.33 diff is
empty; 19.33 to 26ai differs only in `V$DATAGUARD_PROCESS.ROLE`
(`VARCHAR2(24)` to `VARCHAR2(31)`), 2026-11-24.

## Dashboard

`dashboards/oracle-dg.json` (uid `obenhub-oracle-dg`) shows the pack's metrics
and the firing alerts; `lab/oracle/mon` mounts it into Grafana.

## Alert rules

`rules.yml` holds 41 rules, 36 alert names (group `oracledb-dg`; `OracleProcessesSaturation`, `OracleResourceLimitSaturation`, `OracleTablespaceUsageHigh`, `OracleLongTransaction` and `OracleLongActiveCall` have a warning and a critical tier, as `PostgresConnectionSaturation`), unit-tested in `tests/`
(`mise run lab:oracle:rules-test`). Each rule comment names the lab/oracle
scenario that exercised it, or says that none has; the lab values of the
thresholds are recorded by the lab, the defaults are in the rules.
`OracleTargetAbsent` reads `obenhub.expected_target` from the lab's
inventory (`lab/oracle/mon/vmalert/inventory.yml`).

`log-rules.yml` holds six LogsQL rules, `OracleInternalError` (ORA-00600 or
ORA-07445 in the alert log, which the Collector on each database VM ships to
VictoriaLogs), `OracleSnapshotTooOld` (ORA-01555), `OracleRedoCheckpointNotComplete` ("Checkpoint not complete", more than 40 entries in 15 minutes) and `OracleRedoArchivalRequired` ("Cannot allocate log, archival required"), `OracleSharedPoolExhausted` (ORA-04031) and `OraclePrivateMemoryExhausted` (ORA-04030 or ORA-04036), evaluated by the lab's vmalert-logs
(`lab/mon/compose.base.yaml`; no unit test, vmalert-tool takes no log input;
`mise run lint:log-rules` checks the syntax; scenarios `alert-log-internal-error`,
`undo-exhausted`, `redo-switch-storm`, `archiver-stuck` and `private-memory-exhausted`; the two redo rules were also run against a throwaway VictoriaLogs holding the lab's real alert log entries, 2026-12-05).

`OracleSharedPoolExhausted` has no scenario (unit test only): ORA-04031 could not be induced safely, see the comment of the rule. Where to look when it fires: `V$SGASTAT` (largest consumers of the shared pool), `V$SHARED_POOL_RESERVED` (`REQUEST_FAILURES`, `LAST_FAILURE_SIZE`), `V$RSRCPDBMETRIC` for a PDB with its own `SGA_TARGET`, and `V$SQL` grouped by `FORCE_MATCHING_SIGNATURE` for literal SQL; ASMM moves memory between pools, so a small pool is not itself the finding (CDB19, 2026-12-05: 66 MB free of 576 MB, no failure). Oracle's Action text for ORA-04031 (19c Error Messages): reduce shared memory use, pin large packages with `DBMS_SHARED_POOL`, or raise `SHARED_POOL_SIZE` and `SHARED_POOL_RESERVED_SIZE`.

The two memory rules match the text of the entry, not `db.response.status_code` (only the
first code of an entry is kept there, and ORA-04031 can follow another code), and
were tested against a throwaway VictoriaLogs with twelve entries (ORA-04022,
ORA-04020, ORA-04045, ORA-14031 and an entry 30 minutes old do not match).
There is no metric for the shared pool: `V$SHARED_POOL_RESERVED` `REQUEST_FAILURES`
is described as the times no memory was found for a request, and an ORA-04031 as the
result when an internal flush does not meet the need (Database Reference 19c); whether it
counts every ORA-04031 was not measured (unverified), and it would not warn earlier than the
entry. The free memory of the pool has no threshold under ASMM (the pool borrows from the buffer
cache). `oracledb.shared_pool.utilization` is in the receiver's list; no Collector file of this repository mentions it (grep) and the lab's VictoriaMetrics held no series with `shared_pool` or `sga` in the name on 2026-12-05, so the receiver does not emit it in the lab. No real ORA-04031 has been seen in the lab (none since 2026-11-28, the oldest oracledb record in VictoriaLogs): that the entry reaches the alert log, and in which form, is taken from the Oracle documentation of the error and is unverified; the rule's text match is the guard against the form.

Session events are not alerts. ORA-03113, ORA-03135 and ORA-00609 are records in
VictoriaLogs like any other alert log entry, with `db.response.status_code` set when
the code is the first in the entry:
`service.name:=oracledb db.response.status_code:in("ORA-03113", "ORA-03135", "ORA-00609")`.
In the lab the only ones seen (6 ORA-03113 in 30 days, none of the others) were written
by LGWR when its redo transport to the standby broke (the entry text says `Error 3113 for
LNO:n to 'cdb19_stby'`; the scenario that caused each is assumed to be `transport-cut`), not by client
sessions; ORA-03136 (inbound connection timed out, severity WARN) is the frequent one
(984 in 30 days). Whether a killed client session writes anything to the server's alert
log is unverified.

`OracleResumableSuspended` reads `oracledb.resumable.suspended` (`queries-primary.yaml`): a resumable statement that hit a space error is suspended, not failed, and waits for its timeout. It is the only alert for `ORA-30036` (undo): that error is not written to the alert log unless the statement is resumable, and `V$UNDOSTAT` of a PDB is not visible from the CDB root where the receivers connect (lab reads, scenario `undo-exhausted`), so there is no undo-exhausted alert and no PDB-level receiver connection. A full temporary tablespace is seen by `OracleTablespaceUsageHigh` (late: the view lists a new tablespace minutes after its creation, scenario `temp-exhausted`); `oracledb.temp_segment.usage` names the top 10 consumers.

`OracleListenerUnreachable` reads `tcpcheck.status` from the `tcpcheck`
receiver (alpha, contrib v0.164.0), configured in
`lab/oracle/files/otelcol-obs.yaml`, not from this pack's queries. It is a TCP
connect only; ADR 0008 decision 7 records that no login is probed per check.

`OracleMonitoringAccountNotOpen` reads `oracledb.user.open` from
`queries-primary.yaml`: the receivers hold pooled sessions, so an expired
account is not seen by them while the pool lives (scenario `password-expired`).

`OracleProcessesSaturation` reads `oracledb.processes.usage` and `oracledb.processes.limit` of the `oracledb` receiver (30 s), which keeps working at the limit through its pooled session while new logins fail (scenario `processes-exhausted`).

`OracleResourceLimitSaturation` reads the `usage` and `limit` series of four more `V$RESOURCE_LIMIT` resources of the `oracledb` receiver (30 s): `sessions`, `transactions`, `enqueue_locks` and `dml_locks`, one alert per resource (label `resource`). A limit of -1 (`UNLIMITED` after the receiver) never fires. In the lab `transactions` and `dml_locks` are unlimited and `sessions` cannot be reached before `PROCESSES`, so only `enqueue_locks` has a scenario (`enqueue-locks-exhausted`); the other three are unit tested. `oracledb.session.count` (`queries-primary.yaml`, top 10 clients by machine and program) names the client that holds the sessions.

`OracleTablespaceUsageHigh` reads `oracledb.tablespace_size.usage` and `oracledb.tablespace_size.limit` of the `oracledb` receiver (30 s), enabled by default upstream; the limit is the size a tablespace can grow to with autoextend. The lab Collector adds `oracle.db.pdb` to both metrics, otherwise a tablespace of the root and of a PDB with the same name are averaged into one series (scenario `tablespace-full`).

`OracleBlockedSessions` reads `oracledb.lock.oldest_wait_age` from `queries-primary.yaml`, the longest wait of a session for a lock held by another session (`V$SESSION`, wait class Application, read at the CDB root); oracledbreceiver has no metric for it (`metadata.yaml` at contrib v0.164.0). One warning tier, lab threshold 30 s (scenario `blocking-session`).

`OracleLongTransaction` reads `oracledb.transaction.oldest_age` and `OracleLongActiveCall` reads `oracledb.call.oldest_active_age`, both from `queries-primary.yaml`: one series per open container, 0 when none, read at the CDB root without a grant (`V$TRANSACTION` and `V$SESSION` list every container with `CON_ID`; lab read 2026-12-05). The first is the age of the oldest open transaction whether or not its session is doing anything, the second the longest current call of an ACTIVE user session that is not asleep in the Idle wait class. The transaction query leaves out only RMAN and Data Pump sessions; the call query leaves out background sessions, RMAN, Data Pump, Oracle's automated maintenance tasks (`ACTION` like `ORA$AT_%`), the project's own sessions (`SYSDG`, `C##OBENHUB_*`) and calls that are waiting in the Idle class right now. Two tiers each, 1800 s and 3600 s for transactions and 3600 s and 14400 s for calls by default (architect choices, assumptions, not from a source); the lab records 60 s and 180 s (scenarios `long-transaction` and `long-active-call`). The sessions are not labels: the runbook reads them from `V$SESSION`.

`OracleRedoLogSwitchRateHigh` reads `oracledb.redo_log.switch.rate` (the switches of the last 30 minutes of the current incarnation from `V$LOG_HISTORY` times 2, per thread, no series on a non-primary; chosen over the sequence number because that restarts at a `RESETLOGS`) and `OracleRedoNoArchivedGroup` reads `oracledb.redo_log.archived.count` (non-current `V$LOG` groups that are archived; ACTIVE groups count, a slow checkpoint is the alert log rule `OracleRedoCheckpointNotComplete`); both are in `queries-primary.yaml` and need no grant (`V$LOG`, `V$LOG_HISTORY` and `V$THREAD` answered as `SYSDG`, lab read 2026-12-05). Default 12 switches an hour and 2 minutes without an archived non-current group are architect choices (assumptions); the lab records 120 an hour. Scenarios `redo-switch-storm` (the rate) and `archiver-stuck` (the archived count).

Wait time (ADR 0010 tier 2, groups 1 and 2), all from `queries-primary.yaml` as cumulative counters of the instance (`CON_ID` is 0 on every row of the three views, so no series carries a container): `oracledb.wait_class.time` and `.waits` per non-Idle class (`V$SYSTEM_WAIT_CLASS`, 10 ms resolution, the view has no microsecond column), `oracledb.wait_event.time` and `.waits` per non-Idle event with at least 1 s of wait time in total (`V$SYSTEM_EVENT`; 65 of 155 events on CDB19 on 2026-12-06, a floor on a monotonic counter keeps rate() intact), and `oracledb.wait_event.bucket.waits` for `log file sync` and `db file sequential read` (`V$EVENT_HISTOGRAM`, cumulative per bound in `oracledb.wait.shorter_than`, 1 to 4096 ms and `+Inf`): 178 series on CDB19 (class 20, event 130, histogram 28), above the 150 per instance that the tier set as a rough budget: the event part is bounded by the 1 s floor and the instance has 65 of its 155 events in it, the whole group is two numbers per event at a 15 s interval, about 12 samples a minute per series, and a floor that cannot drop a series again keeps rate() exact, so the figure was accepted over an allow-list; the Collector's own cardinality check is the guard (assumption: not measured on a busy production database). No grant was needed (SYSDG reads the views). The two alerts `OracleCommitLatencyHigh` (histogram share) and `OracleSingleBlockReadSlow` (mean) are the only ones; the class and top-event series are diagnosis, shown by dashboard panels (stacked rate per class, top 10 events by `topk` over the rate, the two latencies), because where the time goes is not a condition. Upstream `oracledb.database.wait.utilization` and `oracledb.io.single_block.read.latency` read `V$SYSMETRIC` and `oracledb.session.wait.time` one `V$SYSSTAT` total (contrib v0.164.0, read 2026-12-06): none gives a class or an event, none is enabled. Scenario `slow-redo-and-reads`.

Resource Manager (ADR 0010 tier 2, group 3), from `queries-primary.yaml`: `oracledb.resource_plan.active` (info gauge, value 1, one series per container with the plan in force and the Job Scheduler window that enabled it, from `V$RSRC_PLAN` and the open row of `V$RSRC_PLAN_HISTORY`) and `oracledb.consumer_group.cpu_wait.time` per container and consumer group (`V$RSRC_CONSUMER_GROUP`, cumulative seconds, reset by the database when a PDB changes its plan); `OracleResourceManagerThrottling` reads the first sum over the container and names the plan and window from the gauge. The wait event `resmgr:cpu quantum` of `V$SYSTEM_EVENT` is not queried again: it is the same time without the container and group. About 10 consumer-group series and 3 plan series on CDB19 (assumption: the group count follows the plan, tens at most). Pack-free: no V$RSRC view is named by the 19c Licensing Information User Manual as a pack feature, and Database Resource Manager is an Enterprise Edition feature: <https://docs.oracle.com/en/database/oracle/oracle-database/19/dblic/Licensing-Information.html>, read 2026-12-06 with a page fetch (the page text passed through a summarising model, not checked against the PDF; unverified), Table 1-6 (Manageability), row "Database Resource Manager": SE2 N, EE Y, EE-ES Y, BaseDB SE N, BaseDB EE Y, BaseDB EE-HP Y, BaseDB EE-EP Y, ExaDB Y, Notes empty. No grant was needed (SYSDG reads the views, read 2026-12-06). No inventory override: the default limit of 0.5 s per second is used by the lab.

Memory (ADR 0010 tier 2, group 8), from `queries-primary.yaml` at 15 s, V$ views only (14 ms, 60 ms and 6 ms per execution on the lab's CDB19 as the Collector's login, `obenhub-runs/t2g8/m6.log`):

| Item | Where it is covered |
|---|---|
| Open cursors per session against `open_cursors` | added: `oracledb.session.cursor.open.max` and `oracledb.session.cursor.limit` per container (the busiest user session of `V$SESSTAT` and the parameter in force, the PDB's own value else the instance's); `OracleOpenCursorsNearLimit` above 0.9 for 5 minutes. The receiver's `oracledb.cursor.open` (off by default) is the instance-wide sum, no per-session maximum and no limit. |
| PGA against its limit | added: `oracledb.pga.allocated` and `oracledb.pga.limit` (V$PGASTAT, `PGA_AGGREGATE_LIMIT`); `OraclePGANearLimit` above 0.85 for 5 minutes, unit tests only. Per container `oracledb.session.pga.memory` and `oracledb.session.pga.limit` are on the dashboard without a rule (that the sum of user session PGA is what Oracle compares with a PDB-level limit is unverified). The receiver's `oracledb.pga_memory` (on by default) is the sum of `session pga memory`, no limit. |
| PGA over-allocation | added: `oracledb.pga.over_allocation.count` (cumulative); `OraclePGAOverAllocation` when it rises in every 5 minute window for 10 minutes, unit tests only. A short allocation moves the count too (8 to 22 in 60 s with one 220 MB session in the lab), so a rule on any increase was rejected. |
| Shared pool free | added: `oracledb.sga.pool.free` and `.size` per pool (V$SGASTAT), dashboard only: under ASMM a small free figure is normal and `OracleSharedPoolExhausted` (ORA-04031) is the failure. The receiver's `oracledb.shared_pool.utilization` reads V$SYSMETRIC. |
| SGA resize operations | added: `oracledb.sga.resize.count`, completed GROW and SHRINK of the last hour per component (V$SGA_RESIZE_OPS), dashboard only: the lab's CDB19 has no GROW or SHRINK since it started, so the query was never seen to count one. |
| Hard parse rate | covered: the receiver's `oracledb.hard_parses` (cumulative, on by default; dashboard panel as a rate); no rule: the lab's 5 minute rate had an average of 0.17 to 0.36 per second, a 99th percentile of 5 to 7.3 and a maximum of 16 in 3 days and 347 in 7 days (VictoriaMetrics, `obenhub-runs/t2g8/m9-hardparse.log`, two series after a Collector restart; the scenarios of other groups move it), the 19c pages read (V$SYSSTAT, parameters) give no figure, so no threshold is defensible. The receiver's `oracledb.hard_parses.rate` reads V$SYSMETRIC and is off. |

The measurements behind the choices, the manual trials and the manual-only evidence are in `lab/oracle/README.md` (scenario `open-cursors-exhausted`) and in the comments of `queries-primary.yaml` and `rules.yml`.

Parallel downgrades and redo allocation retries (ADR 0010 tier 2, group 9), from the `oracledb` receiver only, no custom SQL (ADR 0003): the receiver at the pinned contrib v0.166.0 has both signals, off by default (`metadata.yaml`), and the pack's `otelcol.yaml` and the lab's `otelcol-obs.yaml` enable them. They are read in the scrape that already runs for `oracledb.hard_parses` (`scraper.go`, `select * from v$sysstat` by statistic name, or `V$CON_SYSSTAT` joined to `V$CONTAINERS` on a CDB-root connection with the grants), so they add no query.

| Item | Where it is covered |
|---|---|
| Parallel downgrades | enabled: `oracledb.parallel_operations_downgraded_to_serial`, `_downgraded_1_to_25_pct`, `_25_to_50_pct`, `_50_to_75_pct`, `_75_to_99_pct` and `oracledb.parallel_operations_not_downgraded` (cumulative, V$SYSSTAT `Parallel operations downgraded ...`: "because of insufficient parallel execution servers", 19c Database Reference, Statistics Descriptions, read 2026-12-10). `OracleParallelDowngradedToSerial`: more than 5 executions to serial in each 5 minute window for 10 minutes (project choice, assumption; override `obenhub.oracledb.parallel_serial_downgrade.limit`), scenario `parallel-downgrade`. The partial downgrades are a graceful degradation and are on the dashboard only (panel 45). |
| Redo allocation retries | enabled: `oracledb.redo.retries` (V$SYSSTAT `redo buffer allocation retries`, `scraper.go` `redoBufferAllocRetries`, attribute `oracledb.redo.retry.type` = `buffer_allocation`). Collected and on dashboard panel 46, no alert: the rule `OracleRedoBufferAllocationRetries` was dropped because the counter trickles under an ordinary lab workload (182 to 188 between 18:15 and 18:21 UTC in `sequence-contention`, `obenhub-runs/t2g9/suite-feff08a-redo.log`), which held an increase above 0 true for 10 minutes and failed the suite run `oracle-20261210T131605Z-feff08a`, and no lab fault can calibrate a higher threshold. 19c Performance Tuning Guide, Tuning the Database Buffer Cache, "Using Redo Log Buffer Statistics": "should be near zero over an interval. If this value increases consistently ... the redo log buffer being too small or by checkpointing". A log switch moves it too (19c Database Reference). |
| `oracledb.redo_allocation.utilization` | not enabled: it reads `V$SYSMETRIC` (`V$CON_SYSMETRIC` on a CDB root), the metric `Redo Allocation Hit Ratio` (`scraper.go` `sysmetricRedoAllocationHitRatio`), described upstream as `(#Redo - RedoSpaceReq)/#Redo`, and costs a second query for a ratio of redo space requests, not of buffer retries. What `RedoSpaceReq` is in Oracle is unverified. |

Measured on the lab's CDB19 (2026-12-10, `obenhub-runs/t2g9/m1.log`, `m2.log`, `trial3.log`): `V$CON_SYSSTAT` has one row per container for these statistics, so the receiver reads them per container (the parallel counters carry `oracle.db.pdb`, three series on CDB19) and `oracledb.redo.retries` as the sum of the containers (11 + 0 + 155 = the instance's 166). The root's counter of downgrades to serial also moves while a `PDB19` session runs parallel statements (+4 for two statements in `m12-blk.log`, 535 against 288 of `PDB19` in the scenario's window; cause not established, unverified), and `OracleParallelDowngradedToSerial` sums the containers, like `V$SYSSTAT`. The scenario `parallel-downgrade` (lab README) drives it: alert delivered 678.3 s after the start, resolved 384.6 s after the revert started. There is no redo retries alert: the counter is dashboard only (panel 46). A smaller `LOG_BUFFER` would hold it up but needs a restart (19c Database Reference), so no lab fault can calibrate a threshold, and a threshold of 0 fires on routine trickles: in the suite `oracle-20261210T131605Z-feff08a` (`obenhub-runs/t2g9/suite-feff08a-redo.log`) `sequence-contention` added 6 in 7 minutes (182 to 188 between 18:15 and 18:21 UTC) and fired it, `slow-redo-and-reads` added 89 within one minute (92 to 181 at 17:19) and `redo-switch-storm` 3 (89 to 92), and the alert was pending on and off through that suite (75 pending samples between 13:51 and 18:24). `parallel-downgrade` did not move it. Not measured: the figures of a production database for the 5-per-5-minutes default, which is a project choice (assumption).

## Collection interval

The rules assume the `sql_query` receivers at 15 s (`lab/oracle/files/otelcol-obs.yaml`):
the `[30s]` latest-value windows and the `[45s:15s]` subquery hold at least
two collections. Three sources are slower and have their own windows (the third, `queries-slow.yaml` every 5 minutes, is read through `[10m]` by the dashboard and by `OracleHighCursorVersionCount`):
the `oracledb` receiver (`OracleProcessesSaturation`, `OracleResourceLimitSaturation`, `OracleTablespaceUsageHigh`)
runs at 30 s and reads `[90s:30s]`, three collections; the RMAN backup
queries run at 60 s and are read as instant values
([packs/oracledb-backup](../oracledb-backup/README.md)). A window holds at least two
collections of its own source. `OracleCollectionIntervalTooLong` fires when
the samples of `oracledb.collection.heartbeat` (the 15 s `sql_query`
receiver) are on average more than 20 s apart.

## Thresholds

Every policy threshold is a production default in the rule that a lab can override with a recorded series; the series, defaults and units are in the generated table [oracledb-dg-pack-alerts.md#thresholds](../../docs/reference/oracledb-dg-pack-alerts.md#thresholds).

## Collector fragment

The two accounts the fragment logs in with (`OBENHUB_ORACLE_MON_USER`, `OBENHUB_ORACLE_DG_USER`) are created outside the lab by [`deploy/oracle/monitoring-user.sql`](../../deploy/oracle/monitoring-user.sql), as the [Oracle guide page](../../docs/guides/monitor/oracle.md) says; the lab's `lab/oracle/scripts/provision.sh` builds the same grants from `mon-lib.sh`, and `mise run lint:oracle-user-sql` keeps the two equal.

`otelcol.yaml` is the Collector fragment of this pack: receivers, processors and the pipelines named `*/obenhub-oracledb-dg*`, exporting to `otlp_http/obenhub`. It needs the base in [`../otelcol-base.yaml`](../otelcol-base.yaml) (exporter and extensions) and the files of this pack at `/etc/otelcol-contrib/packs/oracledb-dg/`. The lab Collector configurations stay hand-written. `mise run lint:otelcol` validates the fragment with its base, starts the Collector once with it (a receiver that cannot reach its target is fine, one that cannot start is not), and fails when a lab block differs from it, except in hosts, ports, endpoints, targets, usernames and TLS settings, identity values, and the entries of `ALLOW` in `scripts/check-otelcol-fragments.py`, each with a reason; a lab credential must stay an `${env:...}` reference ([ADR 0005](../../docs/adr/0005-lab-collection-topology-and-packs.md) decision 3).

One database per Collector process; the alert log is read on the database VM, the other receivers may run elsewhere.

Variables:

| Variable | Meaning | Example |
| --- | --- | --- |
| `OBENHUB_CLUSTER_NAME` | obenhub.cluster.name, unique within the backend (ADR 0006 decision 7) | `pgha` |
| `OBENHUB_ORACLE_ALERT_LOG` | absolute path of the instance alert log | `/u01/app/oracle/diag/rdbms/cdb19/CDB19/trace/alert_CDB19.log` |
| `OBENHUB_ORACLE_DB_UNIQUE_NAME` | db_unique_name; service.instance.id | `CDB19` |
| `OBENHUB_ORACLE_DG_PASSWORD` | its password |  |
| `OBENHUB_ORACLE_DG_USER` | account of the sql_query receivers, percent-encoded for the URL | `C%23%23OBENHUB_DG` |
| `OBENHUB_ORACLE_HOST` | listener host; also server.address | `ora-au-lab.lab.local` |
| `OBENHUB_ORACLE_MON_PASSWORD` | its password |  |
| `OBENHUB_ORACLE_MON_USER` | account of the oracledb receiver | `C##OBENHUB_MON` |
| `OBENHUB_ORACLE_PORT` | listener port; also server.port | `1521` |
| `OBENHUB_ORACLE_SERVICE` | service name the receivers connect to | `CDB19` |
| `OBENHUB_SERVICE_NAMESPACE` | service.namespace of every series | `obenhub-lab` |
