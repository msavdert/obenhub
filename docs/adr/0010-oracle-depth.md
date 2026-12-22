# ADR 0010: Oracle depth - signal catalogue and order

- Status: Accepted
- Date: 2026-12-02

## Context

ADR 0008 built the Oracle lab around Data Guard: broker, FSFO, standby lag
and apply, redo transport, primary changes, RMAN backups, the recovery area,
tablespaces, processes, blocked sessions, the listener, the monitoring
account and ORA-00600/07445 in the alert log (25 alerts in
`packs/oracledb-dg` and `packs/oracledb-backup`). On 2026-12-02 the owner,
an Oracle DBA, asked for Oracle to be the most detailed engine after
PostgreSQL: every candidate below is taken, the critical ones first.

Sources of the candidates, all read on 2026-12-02:

- The owner's experience of running Oracle, from private notes: used for
  ideas and starting thresholds only, nothing is copied. The notes are not
  needed to follow this record: the candidates are listed below, and the
  query, rule or runbook of a signal cites the Oracle document or lab run it
  rests on.
- Upstream: the `oracledbreceiver` `metadata.yaml` on contrib `main` (latest
  release v0.166.0, 2026-11-24): about 125 metrics and five events that are
  off by default, among them redo retries, shared pool and library cache
  utilisation, parallel downgrades, `tablespace.status` and a `top_query`
  event.
- Catalogues read for ideas only: Oracle Enterprise Manager 13.5
  database-instance metrics (default thresholds), the Zabbix Oracle ODBC
  template (AGPL-3.0, method only), `oracle/oracle-db-appdev-monitoring`
  and `iamseth/oracledb_exporter` default metrics (MIT; ADR 0004 applies if
  a query is ever adapted), the Grafana Cloud Oracle integration and the
  Datadog Oracle metric list.
- Signals from general Oracle knowledge, marked "unverified" until a
  database doc or a lab run backs them.

Licensing. The Licensing Information User Manuals of 19c and 26 name ASH
(`V$ACTIVE_SESSION_HISTORY`), `DBA_HIST_*` except six views (among them
`DBA_HIST_UNDOSTAT` and `DBA_HIST_SNAPSHOT`) and `DBMS_WORKLOAD_REPOSITORY`
as Diagnostics Pack, `V$SQL_MONITOR` and `V$SQL_PLAN_MONITOR` as Tuning
Pack, and `ENABLE_DDL_LOGGING=TRUE` as Lifecycle Management Pack; Unified
Auditing needs no pack. The manuals were first read through summaries.
On 2026-12-02 the text of both was searched verbatim: the 19c PDF
(E94254-63, 22 January 2026), the 26ai PDF (G43241-06) and the live 26ai
HTML page
([Licensing-Information](https://docs.oracle.com/en/database/oracle/oracle-database/26/dblic/Licensing-Information.html)).
The only `V$` views they name are `V$ACTIVE_SESSION_HISTORY` (Diagnostics
Pack), `V$SQL_MONITOR` and `V$SQL_PLAN_MONITOR` (Tuning Pack). No
`V$*METRIC*` view is named, either directly or through a wildcard. The
Diagnostics Pack row does list generic features: "Performance monitoring
and diagnostics", "Metric and Alert/Event history". The same row also
says that "direct access to the underlying data" of the pack needs the
licence. The manuals do not say whether those features cover the metric
views.

## Decision

1. **No pack views; cumulative views before metric views.** ADR 0008
   decision 6 stands. Rates come from deltas of cumulative views
   (`V$SYSSTAT`, `V$SYSTEM_EVENT`, `V$SYSTEM_WAIT_CLASS`,
   `V$EVENT_HISTOGRAM`), which the backend turns into rates anyway. The
   verbatim check of 2026-12-02 (Context) found no `V$*METRIC*` view among
   the pack features. A new query still reads a metric view only where no
   cumulative view gives the signal, and that query names the reason. This
   rule keeps the generic pack wording out of the lab.
2. **Upstream first** (ADR 0003): a signal that an off-by-default
   `oracledbreceiver` metric or event provides is enabled there before a
   custom query is written; a gap found on the way is an upstream candidate.
3. **Three tiers, worked in order.** Within a tier, the order is the list
   order. Each signal lands like a PostgreSQL one: query or receiver metric,
   rule with unit tests, a scenario in `lab/oracle` with a control run, a
   runbook section. "Unit test only" marks a signal the lab cannot induce.

   Tier 1, outage or data loss:
   1. Database open mode not `READ WRITE` on a primary, or changed; instance
      restart (uptime) - `V$DATABASE`, `V$INSTANCE`
   2. Archivelog or force logging off on a Data Guard primary -
      `V$DATABASE`
   3. Datafiles needing recovery, data failures, block corruption, new
      diagnostic incidents (ORA-00600 and kin through ADR) -
      `V$RECOVER_FILE`, `V$IR_FAILURE`, `V$DATABASE_BLOCK_CORRUPTION`,
      `V$DIAG_INCIDENT`; corruption is induced on a lab-only tablespace
   4. Accounts expiring within seven days or locked, application and
      monitoring users (an expired password refuses the monitoring account's
      next login with ORA-28001; pooled sessions keep collecting until then,
      scenario `password-expired`) -
      `DBA_USERS`
   5. Resource limits near their ceiling: sessions, transactions, enqueue
      locks, DML locks - `V$RESOURCE_LIMIT`; sessions grouped by machine and
      program, top N only, to name the leaking client
   6. Temp and undo exhaustion, snapshot too old (ORA-01555 count),
      resumable sessions suspended - `V$TEMPSEG_USAGE`, `V$UNDOSTAT`,
      `DBA_RESUMABLE`
   7. Long open transactions and long active calls (RMAN and Data Pump
      excluded) - `V$TRANSACTION`, `V$SESSION`
   8. Redo: log switch rate, no inactive group left to switch to,
      "checkpoint not complete" - `V$LOG`, `V$LOG_HISTORY`, alert log
   9. Shared pool exhaustion (ORA-04031) and the ORA-04xxx class in the
      alert log; ORA-03113, 03135 and 00609 kept as session events
   10. SCN headroom: not pack-free. Measured 2026-12-05 on the lab's 19.33
       primary: no view exposes the reasonable SCN limit, its rate or the
       SCN compatibility in use (they are in X$ and hidden parameters), and
       `DBMS_SCN` returns them only through OUT parameters, so a `SELECT`
       cannot call it without a new object (decision 1). A formula over
       `V$DATABASE.CURRENT_SCN` with the published time bases was 37 to 262
       days off `DBMS_SCN`'s own headroom. Left to a PL/SQL-capable
       collector; not in the pack

   Tier 2, performance diagnosis:
   1. Time per wait class and the top wait events, from deltas -
      `V$SYSTEM_WAIT_CLASS`, `V$SYSTEM_EVENT`
   2. `log file sync` and `db file sequential read` latency -
      `V$EVENT_HISTOGRAM`
   3. Resource Manager throttling: `resmgr:cpu quantum` waits with the
      active plan and scheduler window
   4. TM enqueue waits, and an inventory of foreign keys without a
      supporting index - `DBA_CONSTRAINTS`, `DBA_IND_COLUMNS`
   5. Cursor contention: `cursor: pin S wait on X`, statements with a high
      `version_count` - `V$SQL`, `V$SQL_SHARED_CURSOR`
   6. Sequences without cache under load (`enq: SQ` and row cache waits)
   7. Top SQL and statements with several plans - receiver `top_query`
      event, `V$SQLSTATS`, `V$SQL`
   8. Memory: PGA over-allocation, PGA against its limit, shared pool free,
      SGA resize operations, hard parse rate, open cursors per session
      against `open_cursors` - `V$PGASTAT`, `V$SGASTAT`,
      `V$SGA_RESIZE_OPS`, `V$SYSSTAT`, `V$SESSTAT`
   9. Parallel downgrades and redo allocation retries (receiver metrics)

   Tier 3, hygiene, on a slow collection interval:
   1. Scheduler jobs failed, broken or running long - `DBA_SCHEDULER_*`
   2. Invalid objects and unusable indexes (not Oracle-maintained)
   3. Stale optimizer statistics - `DBA_TAB_STATISTICS`
   4. Guaranteed restore points (they hold recovery area space) -
      `V$RESTORE_POINT`
   5. Datafiles against `db_files`; tablespaces not ONLINE
   6. SYSAUX and audit trail size; segment growth as a daily record
   7. Failed logins from the unified audit trail (needs `AUDIT_VIEWER`)
   8. Sessions idle for more than a day
   9. Parameter and standards drift (`archive_lag_target`, multiplexed redo
      and control files, `undo_retention` and about thirty more), version
      change

   Unit test only: ASM disk groups and offline disks (no ASM in the lab),
   RAC global cache (no RAC).
4. **Separate decisions before they start:** an `AFTER SERVERERROR`
   trigger for client-visible errors and a unified audit policy for DDL
   (both write to the monitored database), and the `DBMS_SYSTEM.KSDWRT`
   alert-log smoke test (needs SYS).
5. **Order against other work.** Tier 1 starts after release 0.23.0 and
   runs beside the homelab target; tier 2 follows tier 1; tier 3 last.

## Consequences

- The Oracle lab grows by roughly thirty scenarios; its full suite gets
  longer and is split into a regular and a slow list as `lab/oracle`
  already does.
- The monitoring user needs more single-view grants (ADR 0008 decision 4);
  each grant is added with the query that needs it.
- Decision 1 keeps the pack set unproven for the metric views until the
  manual is read verbatim; until then a few signals cost a delta instead of
  a ready ratio.
