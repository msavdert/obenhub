# Oracle Data Guard pack runbook

One section for each alert of `packs/oracledb-dg/rules.yml` and `log-rules.yml` that a lab scenario fires; the other alerts are only in the [generated reference](../reference/oracledb-dg-pack-alerts.md). Each section gives what the alert means, the query or command to run first with the file it comes from, and the scenarios that fire it (scripts in `lab/<lab>/scenarios/`) with the latest passing run, named by its `suite` field in `lab/<lab>/results/runs.jsonl`.

Command several sections use:

```bash
dgmgrl -silent / 'show configuration'
```

Run as the oracle user on the host of the database: `dg` in `lab/oracle/scenarios/lib.sh`.

## OraclePrimaryChanged

A database reports PRIMARY after having reported another role within the last 3 minutes: a standby was promoted, by switchover or failover. Reference: [OraclePrimaryChanged](../reference/oracledb-dg-pack-alerts.md#oracleprimarychanged).

Look first: On each database of the pair.

```sql
SELECT db_unique_name, database_role, open_mode FROM v$database;
```

The role query of `packs/oracledb-dg/queries.yaml`.

Look first: Broker view, with `dgmgrl show configuration` (see the top of this page).

Seen in the lab:

- oracle: `fsfo-failover` (suite `oracle-20261119T153131Z-4ac9423`)

## OracleProtectionDegraded

The primary's protection level is below its protection mode, so the zero-data-loss guarantee no longer holds. Reference: [OracleProtectionDegraded](../reference/oracledb-dg-pack-alerts.md#oracleprotectiondegraded).

Look first: On the primary.

```sql
SELECT protection_mode, protection_level FROM v$database;
```

The protection query of `packs/oracledb-dg/queries.yaml`.

Look first: Broker view, with `dgmgrl show configuration` (see the top of this page).

Seen in the lab:

- oracle: `transport-cut` (suite `oracle-20261119T153131Z-4ac9423`)

## OracleFastStartFailoverObserverMissing

Fast-start failover is enabled but the primary sees no observer, so the broker cannot fail over automatically. Reference: [OracleFastStartFailoverObserverMissing](../reference/oracledb-dg-pack-alerts.md#oraclefaststartfailoverobservermissing).

Look first: On the primary.

```sql
SELECT fs_failover_status, fs_failover_observer_present FROM v$database;
```

The fast-start failover query of `packs/oracledb-dg/queries.yaml`.

Look first: Broker view, with `dgmgrl show configuration` (see the top of this page).

Seen in the lab:

- oracle: `observer-stopped` (suite `oracle-20261119T153131Z-4ac9423`)

## OracleStandbyApplyStopped

The managed recovery process of a standby is gone: redo is received but no longer applied. Reference: [OracleStandbyApplyStopped](../reference/oracledb-dg-pack-alerts.md#oraclestandbyapplystopped).

Look first: On the standby.

```sql
SELECT * FROM v$dataguard_process WHERE role = 'managed recovery';
SELECT * FROM v$archive_gap;
```

The apply query of `packs/oracledb-dg/queries.yaml`; no row from the first statement is the alert's condition.

Seen in the lab:

- oracle: `apply-stopped` (suite `oracle-20261119T153131Z-4ac9423`)

## OracleStandbyLag

Transport or apply lag on a standby is above its limit (300 s unless the lab sets `obenhub.oracledb.standby_lag.limit`). Reference: [OracleStandbyLag](../reference/oracledb-dg-pack-alerts.md#oraclestandbylag).

Look first: On the standby.

```sql
SELECT name, value, datum_time FROM v$dataguard_stats WHERE name IN ('transport lag', 'apply lag');
```

The lag query of `packs/oracledb-dg/queries.yaml`, without the conversion to seconds.

Seen in the lab:

- oracle: `apply-stopped` (suite `oracle-20261119T153131Z-4ac9423`)

## OracleStandbyDataStale

The data the standby's lag is computed from is older than its limit (300 s unless the lab sets `obenhub.oracledb.standby_data_age.limit`): redo has stopped arriving even if the lag value is low. Reference: [OracleStandbyDataStale](../reference/oracledb-dg-pack-alerts.md#oraclestandbydatastale).

Look first: On the standby, then on the primary.

```sql
SELECT name, value, datum_time FROM v$dataguard_stats WHERE name IN ('transport lag', 'apply lag');
SELECT dest_id, destination, status, gap_status FROM v$archive_dest_status
WHERE status <> 'INACTIVE' AND type <> 'UNKNOWN';   -- primary
```

The lag and archive-destination queries of `packs/oracledb-dg/queries.yaml`.

Seen in the lab:

- oracle: `transport-cut` (suite `oracle-20261119T153131Z-4ac9423`)

## OracleRedoDestinationInvalid

An archive destination is not VALID: a remote one means the primary cannot ship redo, the local one means archiving stopped. Reference: [OracleRedoDestinationInvalid](../reference/oracledb-dg-pack-alerts.md#oracleredodestinationinvalid).

Look first: On the primary.

```sql
SELECT dest_id, destination, status, gap_status FROM v$archive_dest_status
WHERE status <> 'INACTIVE' AND type <> 'UNKNOWN';
SELECT dest_id, status, error FROM v$archive_dest WHERE dest_id = 1;
```

The first statement is the destination query of `packs/oracledb-dg/queries.yaml`; the second reads the error text of the local destination as `dest1` does in `lab/oracle/scenarios/archiver-stuck.sh`.

Seen in the lab:

- oracle: `archiver-stuck`, `transport-cut` (suite `oracle-20261119T153131Z-4ac9423`)

## OracleListenerUnreachable

A TCP connect to a listener endpoint failed on every check for a minute; the tcpcheck receiver does no login and no service lookup. Reference: [OracleListenerUnreachable](../reference/oracledb-dg-pack-alerts.md#oraclelistenerunreachable).

Look first: As the oracle user on the listener's host.

```bash
lsnrctl status <listener>
```

`lsnr` in `lab/oracle/scenarios/listener-stopped.sh` (runs `lsnrctl CMD LISTENER_NAME` as the oracle user with the listener's `ORACLE_HOME` and `TNS_ADMIN`).

Seen in the lab:

- oracle: `listener-stopped` (suite `oracle-20261119T153131Z-4ac9423`)

## OracleMonitoringAccountNotOpen

A project monitoring account (`C##OBENHUB_*`) is not OPEN: expired, in grace or locked. An expired password stops only new logins, so collection can continue until the next reconnect. Reference: [OracleMonitoringAccountNotOpen](../reference/oracledb-dg-pack-alerts.md#oraclemonitoringaccountnotopen).

Look first: On the primary.

```sql
SELECT username, account_status FROM dba_users
WHERE username LIKE 'C##OBENHUB\_%' ESCAPE '\' OR username LIKE 'OBENHUB\_%' ESCAPE '\';
```

The account query of `packs/oracledb-dg/queries-primary.yaml`.

Seen in the lab:

- oracle: `password-expired` (suite `oracle-20261119T153131Z-4ac9423`)
- adb: `account-locked` (suite `adb-20261202T022321Z-25a1a8d`)

## OracleInstanceRestarted

The instance of a database, primary or standby, has been up for less than 5 minutes (`oracledb.instance.age`, SYSDATE minus `V$INSTANCE.STARTUP_TIME`). It resolves by itself 5 minutes after the start. It says that a restart happened, not why. Reference: [OracleInstanceRestarted](../reference/oracledb-dg-pack-alerts.md#oracleinstancerestarted).

Look first: On the host of the database.

```sql
SELECT instance_name, startup_time, status, logins FROM v$instance;
SELECT db_unique_name, database_role, open_mode FROM v$database;
```

`STARTUP_TIME`, `STATUS` and `LOGINS` are columns of `V$INSTANCE` (Oracle Database 19c Database Reference, `V$INSTANCE`). Then the alert log of the instance around the start time (`V$DIAG_ALERT_EXT` or the file under the diagnostic destination) for the reason (SHUTDOWN, a crash with an ORA-00600 or ORA-07445 trace, or a broker action after a role change), and `dgmgrl -silent / 'show configuration'` (see the top of this page) for the pair: a restarted standby has to resume redo apply (`OracleStandbyApplyStopped`).

Do not: restart the instance again to "check", or open a restarted standby read write. After a role change by the observer this alert is expected for the old primary.

On a host that changes to or from daylight saving time, an instance started in the hour before a fall-back gives a false alert, and a restart in the 5 minutes before a spring-forward is missed: the age is a difference of two local `DATE` values.

Seen in the lab:

- oracle: `standby-restart` (suite `oracle-20261203T144630Z-60aabc1`)

## OraclePrimaryNotOpenReadWrite

The primary is open, but read only or with logins `RESTRICTED` (`V$INSTANCE.LOGINS`), for 2 minutes: sessions without the `RESTRICTED SESSION` privilege are refused or cannot write. A mounted primary is not this alert but `OracleNoPrimary`. Reference: [OraclePrimaryNotOpenReadWrite](../reference/oracledb-dg-pack-alerts.md#oracleprimarynotopenreadwrite).

Look first: On the primary.

```sql
SELECT d.db_unique_name, d.database_role, d.open_mode, i.logins, i.status
FROM v$database d CROSS JOIN v$instance i;
```

`OPEN_MODE` of `V$DATABASE` and `LOGINS` of `V$INSTANCE` (Oracle Database 19c Database Reference). `LOGINS = RESTRICTED` comes from `ALTER SYSTEM ENABLE RESTRICTED SESSION` or `STARTUP RESTRICT`; `ALTER SYSTEM DISABLE RESTRICTED SESSION` lifts it and does not close or restart anything. Find who set it (the change in the alert log, or `V$SESSION` for the session holding a maintenance job) before lifting it. Read only on a primary: check the broker (`show configuration`) and the alert log for a failed open or a manual `ALTER DATABASE OPEN READ ONLY`.

Do not: restart or close the primary to clear it: with fast-start failover enabled a primary outage makes the observer fail over.

Seen in the lab:

- oracle: `primary-restricted` (suite `oracle-20261203T144630Z-60aabc1`)

The read-only branch is unit test only: opening the lab primary read only means closing it, and fast-start failover would fail over.

## OraclePrimaryForceLoggingOff

Force logging is off on the primary (`V$DATABASE.FORCE_LOGGING` is not `YES`) for 2 minutes. A Data Guard primary is expected to run with force logging (unverified: not re-read). Values other than `YES` (`NO`, `STANDBY NOLOGGING FOR LOAD PERFORMANCE`, `STANDBY NOLOGGING FOR DATA AVAILABILITY`) all fire it, on purpose. Reference: [OraclePrimaryForceLoggingOff](../reference/oracledb-dg-pack-alerts.md#oracleprimaryforceloggingoff).

Look first: On the primary.

```sql
SELECT db_unique_name, database_role, log_mode, force_logging FROM v$database;
```

`LOG_MODE` and `FORCE_LOGGING` are columns of `V$DATABASE` (Oracle Database 19c Database Reference). `ALTER DATABASE FORCE LOGGING` turns it on; find out first who turned it off and whether the pair is meant to run without it.

Do not: restart the primary to clear it; the statement runs with the database open (unverified: not re-read).

Related, `OraclePrimaryArchivelogOff` (critical, same `for`): the primary's `LOG_MODE` is not `ARCHIVELOG` (`NOARCHIVELOG` or `MANUAL`; Data Guard requires `ARCHIVELOG` on the primary, unverified: not re-read). It has no section of its own because the lab cannot induce it (it needs the primary closed and mounted, which fast-start failover treats as a failure: reasoning, not run); it is unit test only, see its [reference entry](../reference/oracledb-dg-pack-alerts.md#oracleprimaryarchivelogoff). The fix is `SHUTDOWN IMMEDIATE`, `STARTUP MOUNT`, `ALTER DATABASE ARCHIVELOG`, `ALTER DATABASE OPEN` in a planned window (unverified in this lab), then a check of the broker configuration (`show configuration`).

Seen in the lab:

- oracle: `primary-no-force-logging` (suite `oracle-20261203T170916Z-863e42c`)

## OracleBlockCorruption

`V$DATABASE_BLOCK_CORRUPTION` lists corrupt blocks (`oracledb.block_corruption.count`, the blocks in its ranges) on a primary or a standby for 2 minutes. The rows come from RMAN reads (backup, `VALIDATE`), so the alert is as current as the last such read (unverified: which other operations fill the view). Reference: [OracleBlockCorruption](../reference/oracledb-dg-pack-alerts.md#oracleblockcorruption).

Look first: On the database that fires.

```sql
SELECT file#, block#, blocks, corruption_type FROM v$database_block_corruption;
```

Columns and the `CORRUPTION_TYPE` values are from the Oracle Database 19c Database Reference, `V$DATABASE_BLOCK_CORRUPTION`. The segment that owns a block is found with `DBA_EXTENTS` (file id, block between `block_id` and `block_id + blocks - 1`); repair with RMAN `RECOVER CORRUPTION LIST` or `RECOVER DATAFILE ... BLOCK ...` from a backup (unverified for this lab: not run). Automatic block media recovery from the standby needs a standby that is open (Active Data Guard); the lab standby is mounted, so it does not repair here (reasoning).

Do not: drop the object to clear the alert before the cause (storage) is known, and do not run `RECOVER` on a datafile of the primary without a backup you have tested.

Seen in the lab:

- oracle: `primary-corrupt-block` (run started `2026-12-04T02:40:18.812Z`, no suite): `RMAN VALIDATE DATAFILE` exits 5 and prints `validate found one or more corrupt blocks`, `V$DATABASE_BLOCK_CORRUPTION` holds 1 block, the alert fires 188 s after the write and resolves 85 s after the revert; the same VALIDATE opens 2 data failures (`V$IR_FAILURE`) and no ADR incident.

## OracleAccountExpiringSoon

An account that Oracle does not maintain (monitoring accounts included, any open container) has a password that expires within 7 days (`oracledb.user.expiry_remaining`, `EXPIRY_DATE` minus `SYSDATE`, from `CDB_USERS`). After the date and its grace period (`PASSWORD_GRACE_TIME` of the profile) a login has to change the password first, so an application behind it usually stops (unverified: from memory, not run in the lab). Reference: [OracleAccountExpiringSoon](../reference/oracledb-dg-pack-alerts.md#oracleaccountexpiringsoon).

Look first: On the primary, from the root.

```sql
SELECT c.name AS container, u.username, u.account_status, u.expiry_date, u.profile
FROM cdb_users u JOIN v$containers c ON c.con_id = u.con_id
WHERE u.oracle_maintained = 'N' AND u.expiry_date IS NOT NULL
ORDER BY u.expiry_date;
```

`ORACLE_MAINTAINED`, `EXPIRY_DATE` and `ACCOUNT_STATUS` are from the Oracle Database 19c Database Reference, `DBA_USERS` (`CDB_USERS` is read from the root with the same columns plus `CON_ID`, read in the lab as `SYSDG`; the Reference page for `CDB_USERS` was not found on 2026-12-04). The date comes from the `PASSWORD_LIFE_TIME` of the account's profile (`DBA_PROFILES`, resource `PASSWORD_LIFE_TIME`). Changing the password with `ALTER USER ... IDENTIFIED BY` starts a new period.

Do not: set `PASSWORD_LIFE_TIME UNLIMITED` on the `DEFAULT` profile to silence the alert; it changes every account that uses it, in the container where it runs.

Seen in the lab:

- oracle: `account-expiring` (suite `oracle-20261204T051638Z-ffb81eb`; detected 662.1 s after the inject, the 10 minute hold included)

## OracleApplicationAccountNotOpen

An application account (not Oracle-maintained, not `C##OBENHUB_*` or `OBENHUB_*`) is expired, in grace or locked by failed logins (`oracledb.application_user.open` 0 with status containing `EXPIRED`, or `LOCKED(TIMED)`). A plain `LOCKED` is not reported, nor `EXPIRED & LOCKED` (an administratively locked account whose password has also expired): it is a deliberate administrative state, and a lockout by failed logins in a profile with `PASSWORD_LOCK_TIME UNLIMITED` reads `LOCKED` too, so it is not seen either (Database Reference, `DBA_USERS`, `ACCOUNT_STATUS`). Reference: [OracleApplicationAccountNotOpen](../reference/oracledb-dg-pack-alerts.md#oracleapplicationaccountnotopen).

Look first: On the primary, from the root.

```sql
SELECT c.name AS container, u.username, u.account_status, u.lock_date, u.expiry_date, u.profile
FROM cdb_users u JOIN v$containers c ON c.con_id = u.con_id
WHERE u.oracle_maintained = 'N' AND u.account_status <> 'OPEN';
```

For a lockout, find the source of the failed logins (the listener log and the application's connection settings) before unlocking; `ALTER USER ... ACCOUNT UNLOCK` clears `LOCKED`, and `LOCKED(TIMED)` clears by itself when `PASSWORD_LOCK_TIME` elapses (Database Reference). In the lab two failed logins (ORA-01017 each) against `FAILED_LOGIN_ATTEMPTS 2`, `PASSWORD_LOCK_TIME 1` gave `LOCKED(TIMED)` with `LOCK_DATE` set (CDB19 19.33, scenario `account-locked`, trial run 2026-12-04 and suite `oracle-20261204T051638Z-ffb81eb`).

Do not: unlock the account before the source of the failed logins is stopped, it is locked again within the same attempts.

Seen in the lab:

- oracle: `account-locked` (suite `oracle-20261204T051638Z-ffb81eb`; `LOCKED(TIMED)` after two ORA-01017 logins, detected 358.1 s after the inject)

## OracleProcessesSaturation

Process slots in use are above 85 % of the `PROCESSES` parameter (critical at 95 %); at the limit a new dedicated server process cannot start. Reference: [OracleProcessesSaturation](../reference/oracledb-dg-pack-alerts.md#oracleprocessessaturation).

Look first: On the primary.

```sql
SELECT current_utilization, limit_value FROM v$resource_limit WHERE resource_name = 'processes';
```

The metric comes from the stock oracledb receiver, not from a pack query; the view is named by `packs/oracledb-dg/dashboards/oracle-dg.json` and queried as `procs_state` in `lab/oracle/scenarios/processes-exhausted.sh`.

Seen in the lab:

- oracle: `processes-exhausted` (suite `oracle-20261119T153131Z-4ac9423`)

## OracleResourceLimitSaturation

One of four `V$RESOURCE_LIMIT` resources, named by the `resource` label (`sessions`, `transactions`, `enqueue_locks`, `dml_locks`), is above 85 % of its limit (critical at 95 %). A resource whose limit is `UNLIMITED` never fires; `PROCESSES` has its own alert, [OracleProcessesSaturation](#oracleprocessessaturation). At the limit the next request for the resource fails: `ORA-00018` (sessions), `ORA-01574` (transactions), `ORA-00053` (enqueue locks), `ORA-00055` (DML locks); the texts are those of `$ORACLE_HOME/rdbms/mesg/oraus.msg` of 19.33 on the lab, and that `ORA-00053` is the error of the `enqueue_locks` row is inferred from the names, not seen. Reference: [OracleResourceLimitSaturation](../reference/oracledb-dg-pack-alerts.md#oracleresourcelimitsaturation).

Look first: On the primary, from the root.

```sql
SELECT resource_name, current_utilization, max_utilization, limit_value
FROM v$resource_limit
WHERE resource_name IN ('sessions', 'transactions', 'enqueue_locks', 'dml_locks');

SELECT NVL(machine, 'unknown') AS machine,
       CASE WHEN type = 'BACKGROUND' THEN '(background)' ELSE NVL(program, 'unknown') END AS program,
       type, COUNT(*) AS sessions
FROM v$session
GROUP BY NVL(machine, 'unknown'),
         CASE WHEN type = 'BACKGROUND' THEN '(background)' ELSE NVL(program, 'unknown') END, type
ORDER BY sessions DESC FETCH FIRST 10 ROWS ONLY;
```

The first query is the alert's source (the stock oracledb receiver, not a pack query). The second groups as the pack's `oracledb.session.count` does (`packs/oracledb-dg/queries-primary.yaml`, top 10 by session count, background sessions one row per machine; the pack breaks ties by machine, program and type). A client that is not among the ten has no series, so a missing series is not a zero count. For `enqueue_locks`, `V$LOCK` names the lock types and holders (`SELECT type, COUNT(*) FROM v$lock GROUP BY type ORDER BY 2 DESC`); the lab scenario holds `UL` locks (`DBMS_LOCK`).

Do not: raise `SESSIONS`, `TRANSACTIONS`, `DML_LOCKS` or `ENQUEUES` before the holder is named; they size memory structures, some need a restart, and a leaking client fills the larger limit too. Do not read a lock on a table as an enqueue lock: a table lock (`TM`) counts in `dml_locks`, not in `enqueue_locks` (measured on the lab, 500 locked tables moved `dml_locks` by 500 and `enqueue_locks` by 1).

In this lab `TRANSACTIONS` and `DML_LOCKS` are `UNLIMITED` (`V$RESOURCE_LIMIT`, read 2026-12-04; the receiver reports the limit as -1, `scraper.go` at v0.164.0 and v0.166.0) and `SESSIONS` (504) cannot be reached with dedicated servers before `PROCESSES` (320), so the `sessions`, `transactions` and `dml_locks` branches are unit tests only. Only `enqueue_locks` (limit 6060) has a scenario.

Seen in the lab:

- oracle: `enqueue-locks-exhausted` (trial run 2026-12-04 from a worktree, no suite, not in `runs.jsonl`): 5827 `DBMS_LOCK` locks taken in 11 s moved `enqueue_locks` from 52 to 5878 of 6060 and `enqueue_resources` from 38 to 5865; the critical alert (`resource=enqueue_locks`, no other resource) was delivered 136.6 s after the inject and resolved 103.4 s after the revert; the `sessions`, `transactions` and `dml_locks` branches are unit tests only

## OracleTablespaceUsageHigh

A tablespace is above 85 % of its limit (critical at 95 %). Reference: [OracleTablespaceUsageHigh](../reference/oracledb-dg-pack-alerts.md#oracletablespaceusagehigh).

Look first: In the container named in the alert.

```sql
SELECT tablespace_name, used_space, tablespace_size FROM dba_tablespace_usage_metrics;
```

The metric comes from the stock oracledb receiver; query form from `lab/oracle/scenarios/tablespace-full.sh` (run there after `ALTER SESSION SET CONTAINER`, `in_pdb` in `lab/oracle/scenarios/lib.sh`). Sizes are in blocks there (the script joins `dba_tablespaces.block_size`).

Seen in the lab:

- oracle: `tablespace-full` (suite `oracle-20261119T153131Z-4ac9423`)

## OracleBlockedSessions

A session has waited more than its limit (120 s unless the lab sets `obenhub.oracledb.lock_wait_age.limit`) for a lock held by another session; the alert does not name the blocker. Reference: [OracleBlockedSessions](../reference/oracledb-dg-pack-alerts.md#oracleblockedsessions).

Look first: On the primary, from the CDB root.

```sql
SELECT sid, blocking_session, wait_class, wait_time_micro / 1000000 AS waiting_s
FROM v$session
WHERE blocking_session IS NOT NULL AND state = 'WAITING' AND wait_class = 'Application';
```

The lock-wait query of `packs/oracledb-dg/queries-primary.yaml`, listing sessions instead of the maximum.

Seen in the lab:

- oracle: `blocking-session` (suite `oracle-20261119T153131Z-4ac9423`)
- adb: `blocking-session` (suite `adb-20261202T022321Z-25a1a8d`)

## OracleInternalError

The alert log of the database recorded an ORA-00600 (internal error) or ORA-07445 (a process died on an exception) in the last 15 minutes; the alert resolves by itself 15 minutes after the last such entry. A LogsQL rule, evaluated by vmalert-logs against VictoriaLogs. Reference: [OracleInternalError](../reference/oracledb-dg-pack-alerts.md#oracleinternalerror).

Look first: The entry in VictoriaLogs (Grafana, the Oracle dashboard's alert-log panel, or Explore), then the trace file and incident it names.

```text
_time:1h service.name:=oracledb service.instance.id:=<db_unique_name> db.response.status_code:in("ORA-00600", "ORA-07445")
```

The filter of the rule in `packs/oracledb-dg/log-rules.yml`. On the database host, as the oracle user, `adrci` with `show incident` lists the incidents the error raised; the first argument in brackets of the ORA-00600 or ORA-07445 line is what Oracle Support asks for. An entry with the text `synthetic obenhub test` was written by the lab scenario, not by the database.

Seen in the lab:

- oracle: `alert-log-internal-error` (suite `oracle-20261129T034125Z-bcbd739`)
