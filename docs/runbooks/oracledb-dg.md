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
- oracle: `planned-switchover` (trial of 2026-12-17, no suite yet)

## OracleTargetAbsent

An expected database has sent no heartbeat (`SELECT 1` through the `sql_query` login, `SYSDG` or the plain `C##OBENHUB_MON` login, every 15 s) for 2 minutes while its Collector is alive: the instance is down, or the Collector's account cannot connect. One alert per database, so both firing means that nothing of the pair answers. Reference: [OracleTargetAbsent](../reference/oracledb-dg-pack-alerts.md#oracletargetabsent).

Look first: On the host of the database, as the oracle user: is the instance running, and since when not?

```bash
pgrep -af "ora_pmon_$ORACLE_SID"
tail -n 100 "$ORACLE_BASE/diag/rdbms/<db_unique_name>/$ORACLE_SID/trace/alert_$ORACLE_SID.log"
```

Then, with the instance up, the role and open mode (`SELECT database_role, open_mode FROM v$database`), and with the instance up and no heartbeat the Collector's log for the ORA code of the failed login.

Order when both databases are down: mount both, open the primary, and only then start the observer, so that nothing can fail over in between; `lab/oracle/scripts/restore-roles.sh` does it for the lab pair (it mounts the primary first). Do not open the standby read write to get a database back before you know why the primary is down.

Seen in the lab:

- oracle: `pair-down` (trial of 2026-12-17, no suite yet)

## OracleNoPrimary

No database of the cluster is PRIMARY and open while the cluster is expected (a database in the inventory whose Collector is alive) or still sends a heartbeat: the primary is lost and nothing has failed over, a failover has not completed, or the old primary is only mounted. Reference: [OracleNoPrimary](../reference/oracledb-dg-pack-alerts.md#oraclenoprimary).

It also fires when the Collector is alive but cannot read any database (monitoring connections lost, network cut), because the heartbeats then stop as they do for a down database. First check whether a primary really is down: `OracleTargetAbsent` firing for every member of the cluster means the cluster is unobservable or down, and the SQL below on each database tells which. It keeps firing when the last database goes down too, next to `OracleTargetAbsent` (once per database); it resolves when a primary is open again, or when the Collector of the cluster stops sending (the Collector pack's alert then). Without an inventory (no `obenhub.expected_target`) it falls back to a heartbeat of the cluster and resolves when the last database stops reporting.

Look first: On each database of the pair.

```sql
SELECT db_unique_name, database_role, open_mode FROM v$database;
```

Look first: Broker view, with `dgmgrl show configuration` and `show fast_start failover` (see the top of this page): is an observer running, and is fast-start failover enabled and synchronized? The broker does not fail over for a primary that was shut down cleanly (Oracle documentation of fast-start failover, unverified here: `pair-down` stops the observer first).

Do not: start a manual failover before the primary's host was looked at; a primary that was only shut down is back with `STARTUP` and loses nothing.

Seen in the lab:

- oracle: `pair-down` (trial of 2026-12-17, no suite yet)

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
- oracle: `redo-gap` (trial of 2026-12-17, no suite yet)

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

## OracleFastStartFailoverNotSynchronized

Fast-start failover is enabled, but the primary reports its status as not `SYNCHRONIZED` for 2 minutes, so the broker will not fail over automatically: it could lose data. Reference: [OracleFastStartFailoverNotSynchronized](../reference/oracledb-dg-pack-alerts.md#oraclefaststartfailovernotsynchronized).

Look first: On the primary.

```sql
SELECT fs_failover_status, fs_failover_current_target, protection_level FROM v$database;
```

The fast-start failover query of `packs/oracledb-dg/queries.yaml`. Look at what fires with it: in the lab it came with `OracleRedoGap` and `OracleProtectionDegraded` (`redo-gap`) and while the old primary was being reinstated after a failover (`fsfo-failover`, see the rule's comment).

Look first: Broker view, with `dgmgrl show configuration` and `show fast_start failover` (see the top of this page).

Seen in the lab:

- oracle: `redo-gap` (trial of 2026-12-17, no suite yet): the `oracledb.fast_start_failover.status` attribute read `UNSYNCHRONIZED` while the standby waited for the hidden archived log.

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

## OracleRedoGap

Redo is missing on a standby: `V$ARCHIVE_GAP` there names archived logs it lacks, or a destination of the primary reports a gap (`V$ARCHIVE_DEST_STATUS.GAP_STATUS`), for a minute. Data Guard fetches missing logs by itself, so a gap that stays means the primary cannot send one: the archived log was moved, deleted or is unreadable. Apply stops at the first missing sequence. Reference: [OracleRedoGap](../reference/oracledb-dg-pack-alerts.md#oracleredogap).

Look first: The missing sequences on the standby, then what the primary has for them.

```sql
SELECT thread#, low_sequence#, high_sequence# FROM v$archive_gap;                              -- standby
SELECT sequence#, name, status, deleted, backup_count FROM v$archived_log WHERE dest_id = 1;   -- primary
SELECT dest_id, status, gap_status, error FROM v$archive_dest_status WHERE dest_id = 2;        -- primary
```

The gap and destination queries of `packs/oracledb-dg/queries.yaml`. Is the file there (`ls -l` on the name)? Moved: move it back under the recorded name. Deleted but backed up: RMAN `RESTORE ARCHIVELOG SEQUENCE n` on the primary (unverified for this alert; `restore-roles.sh` does the same for a reinstate). Lost: the standby has to be rolled forward from the primary (`RECOVER STANDBY DATABASE FROM SERVICE`) or rebuilt (unverified, not run in the lab).

Do not: run `CROSSCHECK` with `DELETE EXPIRED` on the primary while a log is missing; it would drop the record of the file you are looking for (RMAN behaviour, not run in the lab). The lab's managed backup runs both after every job (`lab/oracle/files/rman-backup.sh`).

Seen in the lab:

- oracle: `redo-gap` (trial of 2026-12-17, no suite yet)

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
- oracle: `planned-switchover` (trial of 2026-12-17, no suite yet)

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

## OraclePluggableDatabaseNotOpen

A pluggable database of the open primary is mounted, in `MIGRATE` mode or restricted for 3 minutes, and it was open somewhere in this cluster within the last 7 days. The instance itself is open, so the alerts about the database stay quiet. While the PDB is closed its sessions are gone and the signals read from inside it (accounts, tablespaces, jobs and objects) go silent. Reference: [OraclePluggableDatabaseNotOpen](../reference/oracledb-dg-pack-alerts.md#oraclepluggabledatabasenotopen).

Look first: On the primary, as `SYSDBA` in the root.

```sql
SELECT name, open_mode, restricted, open_time FROM v$pdbs;
SELECT time, cause, type, status, message, action FROM pdb_plug_in_violations WHERE name = '<PDB>' ORDER BY time;
SELECT con_name, instance_name, state, restricted FROM dba_pdb_saved_states;
```

Then the alert log around `open_time` or around the time the alert started, for the `ALTER PLUGGABLE DATABASE` that was run and any error of the open.

- `MOUNTED`: somebody closed it, or it was not opened after a restart or a role change. `ALTER PLUGGABLE DATABASE <PDB> OPEN;` opens it. `ALTER PLUGGABLE DATABASE <PDB> SAVE STATE;` is meant to keep it open across restarts of this instance; that a PDB without a saved state is mounted after a restart is not confirmed word for word against the Oracle documentation, and no restart was run.
- `RESTRICTED = YES`: opened with `RESTRICTED`, or opened with plug-in violations, which limits it to users with `RESTRICTED SESSION` (19c Multitenant Administrator's Guide, "Administering PDBs"): read `PDB_PLUG_IN_VIOLATIONS`. After the cause is gone, close it and open it again.
- `MIGRATE`: an upgrade or a maintenance step is using it. Find out who runs it before doing anything.
- Closed on purpose, or being restored: silence the alert.

To connect to a PDB without an administrative privilege the PDB must be open (same guide). An application gets `ORA-01109` from a closed PDB and `ORA-01035` from a restricted one (19c, run below; the first also on Oracle Database Free 26ai, 2026-11-02).

Do not: restart the instance or fail over to open one PDB.

Not seen: a PDB left `READ ONLY` by mistake (it is open, so it counts as open); a PDB that was never read as open (created and not yet opened, or closed since before the monitoring started); a PDB closed for more than 7 days, where the alert resolves although nothing changed; a dropped or unplugged PDB; a PDB that is not open on a standby; any PDB while the whole instance is restricted (`OraclePrimaryNotOpenReadWrite` speaks then). With an Active Data Guard standby that keeps the PDB open, the history does not expire: the 7 days do not hold there and the alert stays (reasoned from the rule, not run). Two databases without `obenhub.cluster.name` share the history by PDB name; the pack asks for a unique cluster name. The saved state is not read by the pack: the plain monitoring login cannot select `DBA_PDB_SAVED_STATES`.

Seen in the lab:

- oracle: `pdb-closed` (suite `oracle-20261231T061539Z-f2f5a5c`, delivered after 224 s; an application login got ORA-01109 while the PDB was closed and ORA-01035 while it was restricted; the tablespace and application user series of the PDB were gone meanwhile)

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
- oracle: `primary-corrupt-block` (trial of 2026-12-17 from a worktree, no suite yet): the same, alert 195 s after the start and resolved 72 s after the revert started.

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

An application account (not Oracle-maintained, not `C##OBENHUB_*` or `OBENHUB_*`) is expired, in grace, locked by failed logins, or newly locked (`oracledb.application_user.open` 0). Three cases, told apart by the status in the summary (Database Reference, `DBA_USERS`, `ACCOUNT_STATUS`):

- `EXPIRED` or `EXPIRED(GRACE)`, without a lock: reported as long as it holds.
- `LOCKED(TIMED)`, the lockout by failed logins with a `PASSWORD_LOCK_TIME` that has not elapsed: reported as long as it holds.
- `LOCKED`, alone or with `EXPIRED`: reported only when the account was `OPEN` at some time in the last 24 hours. A lock that has stood for a day is taken as decided, so the alert resolves by itself while the account stays locked. An account created locked, or already locked at the first sample, is never reported. A lock that happens during a collection gap of more than 24 hours is not seen.

`LOCKED` without `(TIMED)` is an `ALTER USER ... ACCOUNT LOCK`, or a lockout by failed logins in a profile with `PASSWORD_LOCK_TIME UNLIMITED` (Database Reference), or a lock for inactivity (`INACTIVE_ACCOUNT_TIME`; that it reads plain `LOCKED` is assumed). A job that locks many accounts (a security script, a patch step on accounts the dictionary does not mark as Oracle-maintained) gives one alert per account. An account that something still tries to log in to is also `OracleLockedAccountLogins`. Reference: [OracleApplicationAccountNotOpen](../reference/oracledb-dg-pack-alerts.md#oracleapplicationaccountnotopen).

Look first: On the primary, from the root.

```sql
SELECT c.name AS container, u.username, u.account_status, u.lock_date, u.expiry_date, u.profile
FROM cdb_users u JOIN v$containers c ON c.con_id = u.con_id
WHERE u.oracle_maintained = 'N' AND u.account_status <> 'OPEN';
```

For a plain `LOCKED`, the unified audit trail has who locked it and when (policy `ORA_SECURECONFIG`, enabled by default in the lab's databases; `OBJECT_NAME` is the account). No such row means the lock came from failed logins, from inactivity, or from before the trail's oldest record:

```sql
SELECT con_id, event_timestamp_utc, dbusername, os_username, userhost, client_program_name, sql_text
FROM cdb_unified_audit_trail
WHERE action_name = 'ALTER USER' AND object_name = 'APP_USER'
  AND event_timestamp_utc >= SYS_EXTRACT_UTC(SYSTIMESTAMP) - INTERVAL '2' DAY
ORDER BY event_timestamp_utc;
```

For a lockout, find the source of the failed logins (the unified audit trail, the query under `OracleFailedLoginsHigh`, and the application's connection settings) before unlocking; `ALTER USER ... ACCOUNT UNLOCK` clears `LOCKED`, and `LOCKED(TIMED)` clears by itself when `PASSWORD_LOCK_TIME` elapses (Database Reference). In the lab two failed logins (ORA-01017 each) against `FAILED_LOGIN_ATTEMPTS 2`, `PASSWORD_LOCK_TIME 1` gave `LOCKED(TIMED)` with `LOCK_DATE` set (CDB19 19.33, scenario `account-locked`, trial run 2026-12-04 and suite `oracle-20261204T051638Z-ffb81eb`).

Do not: unlock the account before the source of the failed logins is stopped, it is locked again within the same attempts.

Seen in the lab:

- oracle: `account-locked` (suite `oracle-20261204T051638Z-ffb81eb`; `LOCKED(TIMED)` after two ORA-01017 logins, detected 358.1 s after the inject)
- oracle: `account-lock-transition` (added 2026-12-31, no run on record yet)
- oracle: `locked-account-login` (added 2026-12-31, no run on record yet)

## OracleLockedAccountLogins

More than 10 logins to one existing, locked account were refused with ORA-28000 in the last 15 minutes (warning, 5 minute hold; `obenhub.oracledb.locked_logons.limit` overrides the threshold; 10 is the project's own figure, an assumption: a client that retries once a minute makes 15). The usual cause is a changed password: one client still sends the old one, that locks the account, and every later try is refused. `oracledb.user.logon.failed.count` (class `locked`) is one series per account: the refused logins of all machines together, from the unified audit trail, labelled with the machine that has the most of them. `oracledb.user.logon.failed.machine.count` says how many machines there were, and `oracledb.user.lock.age` is the seconds since `LOCK_DATE` (`queries-slow.yaml`, which has the sources, the bound and the cost; read every 5 minutes on the primary). The trail records such a login with `RETURN_CODE` 28000 (measured on CDB19 19.33, `PDB19`, 2026-12-31: 6 refused logins, 6 records, each with the client host; not measured on 26ai).

Only names that are accounts now are labels; a name that was typed wrong, which may be a password, never is. A client that retries less often (10 or fewer in 15 minutes) is not reported. When the busiest machine changes (a new pod), the count can show the larger of the last two readings for one interval of the 5 minute tier, while the machine named is the one of the newest reading.

What is cut: per class, only the 20 accounts with the most refusals have a series, so a 21st locked account is not alerted, and of the machines of an account only the busiest is named. All of them, for the alert's own window:

```sql
SELECT con_id, dbusername, return_code, userhost, COUNT(*) AS n
FROM cdb_unified_audit_trail
WHERE action_name = 'LOGON' AND return_code IN (28000, 2391)
  AND event_timestamp_utc >= SYS_EXTRACT_UTC(SYSTIMESTAMP) - INTERVAL '15' MINUTE
GROUP BY con_id, dbusername, return_code, userhost
ORDER BY dbusername, n DESC;
```

Reference: [OracleLockedAccountLogins](../reference/oracledb-dg-pack-alerts.md#oraclelockedaccountlogins).

Look first: on the primary, from the root, with the account's name in place of `APP_USER`.

```sql
SELECT con_id, username, account_status, lock_date, profile FROM cdb_users WHERE username = 'APP_USER';
SELECT con_id, userhost, client_program_name, os_username, return_code, COUNT(*) AS n, MIN(event_timestamp_utc) AS first_utc, MAX(event_timestamp_utc) AS last_utc
FROM cdb_unified_audit_trail
WHERE action_name = 'LOGON' AND return_code <> 0 AND dbusername = 'APP_USER'
  AND event_timestamp_utc >= SYS_EXTRACT_UTC(SYSTIMESTAMP) - INTERVAL '1' DAY
GROUP BY con_id, userhost, client_program_name, os_username, return_code
ORDER BY first_utc;
```

The ORA-01017 rows before the first ORA-28000 name the client that locked the account. Stop it or give it the current password, then unlock (`ALTER USER ... ACCOUNT UNLOCK`) if the account is to be used; a `LOCKED(TIMED)` account opens by itself after `PASSWORD_LOCK_TIME` and is locked again if the client still runs. If an administrator locked the account on purpose (the `ALTER USER` query under `OracleApplicationAccountNotOpen`), leave it locked and stop the client.

Do not: unlock the account before the client with the old password is stopped, or set `FAILED_LOGIN_ATTEMPTS UNLIMITED` to end the lockouts.

Seen in the lab:

- oracle: `locked-account-login` (added 2026-12-31, no run on record yet)

## OracleUserSessionsNearLimit

The sessions of one account in one container are above 85 % of `SESSIONS_PER_USER` of its profile (warning, 10 minute hold; `obenhub.oracledb.user_sessions_ratio.limit` overrides the share; 0.85 is the project's own figure, an assumption: with a limit of 10 it fires at 9). At the limit the next login of the account fails with ORA-02391 while the sessions it has keep working. The series (`oracledb.user.session.count` and `.limit`, `queries-primary.yaml`) exist for accounts that Oracle does not maintain, whose limit is a number above 1 (`DEFAULT` takes the limit of the `DEFAULT` profile of the container; `UNLIMITED` has no series), in a container with `RESOURCE_LIMIT` `TRUE`, the 19c default ([RESOURCE_LIMIT](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/RESOURCE_LIMIT.html); [CREATE PROFILE](https://docs.oracle.com/en/database/oracle/oracle-database/19/sqlrf/CREATE-PROFILE.html)), at most 20 accounts, the highest share first. Sessions are counted on the connected instance; that the limit is per instance on RAC is an assumption, and parallel execution servers are left out on the assumption that they do not count.

A limit of 1 has no series and never raises this alert: one session, the normal state of such an account, is 100 % of it, so it would be reported for being in use and take one of the 20 places from a pool. This also holds when a limit is lowered to 1 under an account that has more sessions: its series end and an alert that was firing resolves, although every new login is refused. A login it is refused is still counted (`oracledb.user.logon.failed.count`, class `session_limit`, on the dashboard; class `other` of `OracleFailedLoginsHigh`). With small limits only the full limit is above 85 %: 2 of 2, or 3 of 3.

A pool that stands at its limit by design is not reported for ever: an account that was above the share at every 5 minute step of the past day is left out, unless the audit trail records a login of it refused with ORA-02391 in that day. It records none for this rule when the policy `ORA_LOGON_FAILURES` is off, when the Collector's login may not read the trail, or when the account is not among the 20 with the most refusals (the query under `OracleLockedAccountLogins` shows the trail itself). An hour without the pool, a Collector gap or a new deployment starts that day again. A leak that nobody repairs, with no refusal on record, is silent after a day. Reference: [OracleUserSessionsNearLimit](../reference/oracledb-dg-pack-alerts.md#oracleusersessionsnearlimit).

Look first: in the container, with the account's name in place of `APP_USER`.

```sql
SELECT machine, program, module, status, COUNT(*) AS sessions, MIN(logon_time) AS oldest_logon, MAX(last_call_et) AS longest_since_last_call_s
FROM v$session
WHERE type = 'USER' AND username = 'APP_USER'
GROUP BY machine, program, module, status
ORDER BY sessions DESC;
SELECT u.profile, p.limit FROM dba_users u JOIN dba_profiles p ON p.profile = u.profile AND p.resource_name = 'SESSIONS_PER_USER' WHERE u.username = 'APP_USER';
```

Many `INACTIVE` sessions with old calls from one host point to a pool that does not give connections back; many `ACTIVE` ones to work that piles up behind something slow or a lock. Repair the client, or raise the limit of the profile (`ALTER PROFILE ... LIMIT SESSIONS_PER_USER n`, which changes it for every account of the profile) after checking `processes` (`OracleProcessesSaturation`).

Do not: kill sessions without knowing whose they are, or set the limit `UNLIMITED` to make the alert go away.

Seen in the lab:

- oracle: `user-session-limit` (added 2026-12-31, no run on record yet)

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

- oracle: `enqueue-locks-exhausted` (suite `oracle-20261204T175409Z-2e8777e`): 5829 `DBMS_LOCK` locks taken in 4 s moved `enqueue_locks` from 50 to 5879 of 6060 and `enqueue_resources` from 37 to 5866; the critical alert (`resource=enqueue_locks`, no other resource) was detected 138.8 s after the inject and resolved 117.6 s after the revert; the `sessions`, `transactions` and `dml_locks` branches are unit tests only

## OracleTablespaceUsageHigh

A tablespace is above 85 % of its limit (critical at 95 %). Reference: [OracleTablespaceUsageHigh](../reference/oracledb-dg-pack-alerts.md#oracletablespaceusagehigh).

Look first: In the container named in the alert.

```sql
SELECT tablespace_name, used_space, tablespace_size FROM dba_tablespace_usage_metrics;
```

The metric comes from the stock oracledb receiver; query form from `lab/oracle/scenarios/tablespace-full.sh` (run there after `ALTER SESSION SET CONTAINER`, `in_pdb` in `lab/oracle/scenarios/lib.sh`). Sizes are in blocks there (the script joins `dba_tablespaces.block_size`).

Temporary tablespaces are covered, with a delay. `DBA_TABLESPACE_USAGE_METRICS` listed a fixed 20 MB temporary tablespace that is not the default one (`LAB_TEMP`, scenario `temp-exhausted`) with its real usage, 2432 of 2560 blocks while a sort held it, so the alert fired as critical; but the view listed it only 155 s, 294 s and 460 s after the create in three trials (the undo trial listed `LAB_UNDO` at about 150 s), while `V$SORT_SEGMENT` held the 2432 blocks within seconds, so the alert lags a sort by up to a few minutes (unverified: the refresh cadence of the view). A 20 MB tablespace read at most 0.95 (2432 of 2560 blocks); the explanation, the 128 blocks of the file header, is an inference. The default `TEMP` read 0 used blocks idle and, with autoextend to 32 GiB, cannot reach the threshold in the lab; its usage under load was not measured.

Look first, temporary space: in the container named in the alert, who holds it.

```sql
SELECT tablespace_name, used_blocks, total_blocks, current_users FROM v$sort_segment;

SELECT u.tablespace, s.username, u.sql_id, u.segtype, u.blocks
FROM v$tempseg_usage u
LEFT JOIN v$session s ON s.saddr = u.session_addr AND s.serial# = u.session_num AND s.con_id = u.con_id
ORDER BY u.blocks DESC FETCH FIRST 10 ROWS ONLY;
```

The second query is the pack's `oracledb.temp_segment.usage` (`packs/oracledb-dg/queries-primary.yaml`: top 10 by bytes per container, user, `SQL_ID` and tablespace, read from the root; a consumer outside the top 10 has no series, so a missing series is not a zero). `SQL_ID` names the statement in `V$SQL`. A scheduler job created by `SYS` for another schema shows `SYS` as the user (lab read). A full temporary tablespace in a resumable session is also [OracleResumableSuspended](#oracleresumablesuspended), at once rather than after the view refreshes.

Do not, temporary space: add tempfiles before the consumer is named. Do not use `DBA_TEMP_FREE_SPACE` for a ratio on an autoextending tablespace: its `TABLESPACE_SIZE` was three times the tempfile size in `CDB_TEMP_FILES` in the lab (unexplained).

Undo: the view lists undo tablespaces with real blocks (a fixed 20 MB undo tablespace read 2560 of 2560 during `ORA-30036`), but it seems to count expired extents as used (inference), so a small fixed-size undo tablespace can sit near full when healthy; read `DBA_UNDO_EXTENTS` by `STATUS` (`ACTIVE`, `UNEXPIRED`, `EXPIRED`) before adding space.

Seen in the lab:

- oracle: `tablespace-full` (suite `oracle-20261119T153131Z-4ac9423`)
- oracle: `temp-exhausted` (suite `oracle-20261205T014239Z-a6f8e66`): LAB_TEMP 2432 of 2560 blocks, OracleTablespaceUsageHigh critical detected 537.0 s after the inject (the view's first series came 414 s after the create)
- oracle: `undo-exhausted` (suite `oracle-20261205T014239Z-a6f8e66`): LAB_UNDO 2560 of 2560, OracleTablespaceUsageHigh critical detected 146.3 s after the inject

## OracleResumableSuspended

A statement of a resumable session (`ALTER SESSION ENABLE RESUMABLE`, or `RESUMABLE_TIMEOUT` other than 0) hit a space allocation error and has been suspended for a minute: `ORA-01653` (table or index), `ORA-01652` (temporary), `ORA-30036` (undo), `ORA-01654`, `ORA-01650` and the like. It waits for space until its timeout and then fails. `oracledb.resumable.suspended` (`packs/oracledb-dg/queries-primary.yaml`, `CDB_RESUMABLE` joined to `V$SESSION`) is one series per open container, 0 when nothing is suspended; the error text is free text and is not a label. This is the one alert that covers a full undo or temporary tablespace of a PDB when the session is resumable; a session that is not resumable just fails and nothing says so (see [OracleSnapshotTooOld](#oraclesnapshottooold) for the undo errors that do reach the alert log). Reference: [OracleResumableSuspended](../reference/oracledb-dg-pack-alerts.md#oracleresumablesuspended).

Look first: On the primary, from the CDB root.

```sql
SELECT c.name AS container, r.session_id, r.status, r.error_number, r.error_msg, r.suspend_time, r.timeout, r.sql_text
FROM cdb_resumable r
JOIN v$session s ON s.sid = r.session_id AND s.con_id = r.con_id
JOIN v$containers c ON c.con_id = r.con_id
WHERE r.status = 'SUSPENDED';
```

The pack query counts these rows. The join to `V$SESSION` drops a duplicate: a suspension of a PDB session shows twice in `CDB_RESUMABLE` from the root, once with the PDB's `CON_ID` and once with `CON_ID` 1 (lab read, 2026-12-04). The same event is in the alert log as `statement in resumable session '<name>' was suspended due to` followed by the error. Add the space the error names (`ORA-01653`, `ORA-01652`, `ORA-30036` name the tablespace or undo) and the statement resumes by itself.

Do not: kill the session before reading the statement, the work done so far is kept while it waits and lost when it is killed or its timeout passes. Do not read the count as the number of failures: nothing has failed yet.

Seen in the lab:

- oracle: `temp-exhausted` (suite `oracle-20261205T014239Z-a6f8e66`): suspended 13 s after resumable mode was enabled, with ORA-01652; the alert delivered 147.0 s after the inject (1 minute hold); the run resolved 85.5 s after the revert
- oracle: `undo-exhausted` (suite `oracle-20261205T014239Z-a6f8e66`): suspended after 7 s with ORA-30036, the alert delivered 206.3 s after the inject

## OracleSnapshotTooOld

A query failed with `ORA-01555` (snapshot too old) in the last 15 minutes: the undo it needed was overwritten. A LogsQL rule over the alert log, evaluated by vmalert-logs; it resolves by itself 15 minutes after the last entry. Oracle 19c writes one failed query as two entries with the code (`PDB19(3):ORA-01555 caused by SQL statement below (SQL ID: ..., Query Duration=20 sec, SCN: ...)` and `Errors in file ...: ORA-01555: snapshot too old: rollback segment number ... too small`), plus the statement in an entry of its own, so the count in the alert is entries, not queries. Reference: [OracleSnapshotTooOld](../reference/oracledb-dg-pack-alerts.md#oraclesnapshottooold).

Look first: The entries in VictoriaLogs (Grafana, Explore), then the alert log itself.

```text
_time:1h service.name:=oracledb service.instance.id:=<db_unique_name> db.response.status_code:=ORA-01555
```

```sql
-- in the container named in the entry (PDB19(3): means CON_ID 3)
SELECT begin_time, undotsn, maxquerylen, ssolderrcnt, nospaceerrcnt, unxpblkreucnt, expblkrelcnt FROM v$undostat ORDER BY begin_time DESC FETCH FIRST 6 ROWS ONLY;
SHOW PARAMETER undo_retention
```

The log filter is the rule in `packs/oracledb-dg/log-rules.yml`. `V$UNDOSTAT` read from the CDB root lists the root's rows only, also as `SYS`; the rows of a PDB (`SSOLDERRCNT`, `NOSPACEERRCNT`) are visible inside that PDB only, which is why the pack reads the alert log and has no metric for them. Compare `MAXQUERYLEN` and the `Query Duration` of the entry with `UNDO_RETENTION`.

Do not: raise `UNDO_RETENTION` first. A fixed-size undo tablespace reuses unexpired undo when it needs space regardless of the retention (the lab reproduced `ORA-01555` with `UNDO_RETENTION` 900 in a 20 MB undo tablespace within a minute), so a larger retention helps only with room to keep it. Do not expect `ORA-30036` here: it is not written to the alert log when the statement is not resumable (lab read), so there is no `OracleUndoSpaceExhausted`; a resumable session is covered by [OracleResumableSuspended](#oracleresumablesuspended) and a fixed-size undo tablespace that is full by [OracleTablespaceUsageHigh](#oracletablespaceusagehigh).

Seen in the lab:

- oracle: `undo-exhausted` (suite `oracle-20261205T014239Z-a6f8e66`): the reader got ORA-01555 on the first attempt (45 s), the alert was delivered 138.7 s after the inject and the run resolved 796.3 s after the revert (15 minutes after the last entry); ORA-30036 without resumable mode: 0 new alert log lines, V$UNDOSTAT of PDB19 read 1 and 75 inside the PDB and 0 rows from the root

## OracleBlockedSessions

A session has waited more than its limit (120 s unless the lab sets `obenhub.oracledb.lock_wait_age.limit`) for a lock held by another session; the alert does not name the blocker. Reference: [OracleBlockedSessions](../reference/oracledb-dg-pack-alerts.md#oracleblockedsessions).

Look first: the lock records in VictoriaLogs (LogsQL), where the Collector reads them ([lock records](https://github.com/msavdert/obenhub/blob/main/packs/oracledb-dg/README.md#lock-records)).

```text
_time:15m service.name:=oracledb oracledb.lock.role:* | sort by (_time desc) | fields _time, service.instance.id, _msg, db.query.text, db.namespace, oracledb.lock.object_id
```

One run writes its rows with one `_time`, every 30 s and only while a wait is older than 10 s; `blocker` rows block somebody and wait for nobody, at most 10 of them and 10 `waiter` rows, and `oracledb.lock.truncated:="true"` means the run left sessions out. A waiter names its blocker (`oracledb.blocking.blocker.sid`) and the session at the head of the chain (`.root_sid`). With `oracledb.lock.statement:="previous"` the text is the last statement of a session that runs nothing now, not necessarily the one that took the lock. The text has its literals and numbers masked. A blocker on another RAC instance has no row of its own, and no record does not prove there is no wait (a short one, or a Collector without the query or its grant).

The records do not name the table. `oracledb.lock.object_id` is an object id of the container in `db.namespace` (`none` for a wait that is not on a row or a table lock):

```sql
ALTER SESSION SET CONTAINER = <db.namespace>;
SELECT owner, object_name, object_type FROM dba_objects WHERE object_id = <oracledb.lock.object_id>;
```

Without the records: On the primary, from the CDB root.

```sql
SELECT sid, blocking_session, wait_class, wait_time_micro / 1000000 AS waiting_s
FROM v$session
WHERE blocking_session IS NOT NULL AND state = 'WAITING' AND wait_class = 'Application';
```

The lock-wait query of `packs/oracledb-dg/queries-primary.yaml`, listing sessions instead of the maximum. The records also list waits of other classes (never Idle).

Seen in the lab:

- oracle: `blocking-session` (suite `oracle-20261119T153131Z-4ac9423`)
- adb: `blocking-session` (suite `adb-20261202T022321Z-25a1a8d`)

## OracleLongTransaction

The oldest open transaction of a container is older than its limit (1800 s warning and 3600 s critical unless the lab sets `obenhub.oracledb.transaction_age.limit`; the defaults are choices of this project, not from a source). The alert names the container, not the session. An open transaction holds its row locks and its undo, which cannot be overwritten until it commits or rolls back (unverified: the 19c documentation was not read for this); it is the cause of `OracleBlockedSessions` for whoever waits on its rows and of undo growth. `oracledb.transaction.oldest_age` (`packs/oracledb-dg/queries-primary.yaml`) is `SYSDATE` minus `V$TRANSACTION.START_DATE` of the oldest transaction per open container, 0 when none; the only exclusions are the transactions of RMAN and Data Pump sessions. Reference: [OracleLongTransaction](../reference/oracledb-dg-pack-alerts.md#oraclelongtransaction).

Look first: On the primary, from the CDB root (`CON_ID` is the container).

```sql
SELECT t.con_id, s.sid, s.serial#, s.username, s.machine, s.program, s.status, s.last_call_et,
       t.start_time, t.used_ublk, t.used_urec, s.sql_id, s.prev_sql_id
FROM v$transaction t
LEFT JOIN v$session s ON s.taddr = t.addr AND s.con_id = t.con_id
ORDER BY t.start_date;
```

`STATUS` INACTIVE with a large `LAST_CALL_ET` is a session that did its work and never committed (an application that forgot, a tool with autocommit off): the alert is for that case. `STATUS` ACTIVE is a transaction that is still working; `OracleLongActiveCall` may fire as well. `SQL_ID` is the running statement, `PREV_SQL_ID` the last one (read the text in `V$SQL`). A row with no session is a transaction whose session is gone and is being rolled back (reasoning, not seen in the lab); `USED_UBLK` falling between two reads says so. Distributed (XA, two-phase) transactions are counted like any other (not tried).

Do not: kill the session before reading `USED_UBLK` and `USED_UREC`. Killing rolls the transaction back, and the rollback of a large one can take about as long as the work took (a rule of thumb, not sourced: unverified); whether a killed session lingers while that rollback runs was not tried. Ask the owner to commit or roll back when it is an application.

Seen in the lab:

- oracle: `long-transaction` (suite `oracle-20261205T103025Z-203126e`): one PDB19 session inserted a row and stayed idle (INACTIVE, `SQL*Net message from client`); with the lab limits 60 s and 180 s the warning was delivered 143 s and the critical 263 s after the transaction opened, `OracleLongActiveCall` did not fire, and the run resolved 127.5 s after the revert

## OracleLongActiveCall

A user session has been inside one call for longer than the limit (3600 s warning and 14400 s critical unless the lab sets `obenhub.oracledb.active_call_age.limit`; the defaults are choices of this project, not from a source). `oracledb.call.oldest_active_age` (`packs/oracledb-dg/queries-primary.yaml`) is the highest `LAST_CALL_ET` of a `V$SESSION` row with `TYPE` USER and `STATUS` ACTIVE per open container, 0 when none. Left out: background sessions, RMAN and Data Pump sessions, Oracle's automated maintenance tasks (`ACTION` like `ORA$AT_%`, run by the scheduler as SYS in the maintenance window; measured 2026-12-05 in `V$SESSION` for a manual run: `MODULE` DBMS_SCHEDULER, `ACTION` ORA$AT_OS_MANUAL_101; for the scheduled runs the `ACTION` is inferred from their job names ORA$AT_OS_OPT_SY_* in `CDB_SCHEDULER_JOB_RUN_DETAILS`, 75 to 90 s long, not seen in `V$SESSION`; an application scheduler job is still counted), the project's own receivers (`SYSDG` and `C##OBENHUB_*`), and a session that is waiting in the Idle wait class right now, such as `DBMS_SESSION.SLEEP` (`PL/SQL lock timer`): that call is asleep, not working. A session that waits for a lock or for space counts. The SQL_ID is not a label. Reference: [OracleLongActiveCall](../reference/oracledb-dg-pack-alerts.md#oraclelongactivecall).

Look first: On the primary, from the CDB root.

```sql
SELECT s.con_id, s.sid, s.serial#, s.username, s.machine, s.program, s.module, s.last_call_et,
       s.state, s.wait_class, s.event, s.sql_id, s.blocking_session, t.used_ublk
FROM v$session s
LEFT JOIN v$transaction t ON t.addr = s.taddr AND t.con_id = s.con_id
WHERE s.type = 'USER' AND s.status = 'ACTIVE'
ORDER BY s.last_call_et DESC;

SELECT sql_id, elapsed_time / 1000000 AS elapsed_s, cpu_time / 1000000 AS cpu_s, sql_text FROM v$sql WHERE sql_id = '<sql_id>';
```

`WAIT_CLASS` keeps the class of the last wait when `STATE` is not WAITING (lab read: a running RMAN channel showed `WAITED SHORT TIME` with `System I/O`, and a CPU loop showed `WAITED SHORT TIME` with the Idle class of its login), so read `STATE` with it. A long call that is a batch job doing what it should is not a fault: compare with what it ran yesterday before acting.

Do not: kill a session that has `USED_UBLK` above a few thousand blocks without reading the table above first (the rollback may take as long as the call has run, unverified), and do not read the age as CPU time: the session may be waiting on I/O or a lock.

Seen in the lab:

- oracle: `long-active-call` (suite `oracle-20261205T103025Z-203126e`): one PDB19 session ran a CPU loop as a single call, with an RMAN `sql` command running the same loop for 200 s beside it; with the lab limits 60 s and 180 s the warning was delivered 148 s and the critical 268 s after the call started, `OracleLongTransaction` did not fire, the RMAN session (ACTIVE in the root, `LAST_CALL_ET` sampled up to 199 s) kept `oracledb.call.oldest_active_age` of `CDB$ROOT` at 0 and no alert carried that container (18 root samples), and the run resolved 113.4 s after the revert

## OracleRedoLogSwitchRateHigh

A redo thread switched its online redo log more often than the limit (12 an hour unless the lab sets `obenhub.oracledb.log_switch_rate.limit`; the default is a choice of this project, not from a source; the lab records 120, which is 2.2x the busiest non-storm half hour measured on 2026-12-05, 27 switches or 54 an hour). `oracledb.redo_log.switch.rate` (`packs/oracledb-dg/queries-primary.yaml`) is the number of `V$LOG_HISTORY` rows of the current incarnation with `FIRST_TIME` in the last 30 minutes times 2, per thread, 0 when none, so above 12 an hour means 7 or more switches in half an hour; the history is in the control file, so the figure is the same after an instance restart, and a `RESETLOGS` does not reset it (the sequence number does; rows of an earlier incarnation are not counted). A database that is not a primary returns no series. It lags one switch: the log that is open is not in the history yet. Every switch is a checkpoint and an archived log to ship to the standby. Reference: [OracleRedoLogSwitchRateHigh](../reference/oracledb-dg-pack-alerts.md#oracleredologswitchratehigh).

Look first: On the primary.

```sql
SELECT TO_CHAR(first_time, 'YYYY-MM-DD HH24:MI') AS minute, COUNT(*) AS switches
FROM v$log_history WHERE first_time > SYSDATE - 1 / 24 GROUP BY TO_CHAR(first_time, 'YYYY-MM-DD HH24:MI') ORDER BY 1;

SELECT group#, thread#, sequence#, bytes / 1048576 AS mb, members, status, archived FROM v$log;
SHOW PARAMETER archive_lag_target
```

An evenly spaced run (one switch every N seconds exactly) is a job or `ARCHIVE_LAG_TARGET`, not redo volume: look for `ALTER SYSTEM SWITCH LOGFILE` in the jobs and in `V$SESSION`. A switch that follows the load is a redo volume that the groups are too small for; the sessions that write it are in `V$SESSTAT` (statistic `redo size`) joined to `V$SESSION`.

Do not: resize or add redo groups on the primary without the same change on the standby's standby redo logs (the standby redo logs should match the size of the online logs, from memory of the Data Guard Concepts guide, unverified), and do not set `ARCHIVE_LAG_TARGET` to quiet the alert, it adds switches.

Seen in the lab:

- oracle: `redo-switch-storm` (suite `oracle-20261206T011053Z-0cbe5b2`): one short sysdba session per switch forced 102 switches in 568 s (about one every 5.6 s, the slowest 4.5 s) on the CDB19 primary with fast-start failover on; the 30 minute rate series peaked at 198 an hour, the warning (lab limit 120) was delivered 563 s after the start, and the scenario's last alert resolved 1525 s after the stop (the rate window is 30 minutes); standby transport and apply lag stayed 0 s and `OracleRedoArchivalRequired` did not fire (`archived.count` never below 2). An earlier trial that ran the loop as one PL/SQL call also fired `OracleLongActiveCall` (the session was one long call), which is why the scenario starts one short session per switch

## OracleRedoNoArchivedGroup

Every online redo log group of a thread that is not current is still waiting for the archiver (`V$LOG.ARCHIVED` NO) for 2 minutes, so the next log switch hangs, and every session that commits behind it. `oracledb.redo_log.archived.count` (`packs/oracledb-dg/queries-primary.yaml`) counts the non-current groups that are archived; 0 means none is. It stays quiet while one non-current group is archived, even if the next group to be reused is not (a narrow case: the archiver works oldest first). The 2 minutes are a choice of this project, not from a source. A group that is ACTIVE (the checkpoint has not moved past it) but archived does not raise it: an idle DBWR completes the checkpoint at once, a slow one is [OracleRedoCheckpointNotComplete](#oracleredocheckpointnotcomplete). The first design alerted on ACTIVE groups and fired on a healthy idle lab primary for 9 minutes after one RMAN `backup archivelog all` (suite `oracle-20261205T211734Z-ead11bc`, `backup-failed`), which a nightly archivelog backup would repeat. Reference: [OracleRedoNoArchivedGroup](../reference/oracledb-dg-pack-alerts.md#oracleredonoarchivedgroup).

Look first: On the primary.

```sql
SELECT group#, thread#, sequence#, status, archived, first_time FROM v$log ORDER BY sequence#;
SELECT dest_id, status, error FROM v$archive_dest WHERE status <> 'INACTIVE';
SELECT space_limit / 1048576 AS limit_mb, space_used / 1048576 AS used_mb, space_reclaimable / 1048576 AS reclaimable_mb FROM v$recovery_file_dest;
```

`ARCHIVED` NO on every non-current group: the archiver is behind or stuck (`ORA-16038`, `ORA-19809`, the recovery area, a destination that is gone); the alert log then says `All online logs need archiving`, see [OracleRedoArchivalRequired](../reference/oracledb-dg-pack-alerts.md#oracleredoarchivalrequired). Free the archive destination first and the archiver resumes by itself.

Do not: add groups as the first move, they fill up the same way. Do not clear an unarchived log (`ALTER DATABASE CLEAR UNARCHIVED LOGFILE`): it makes the log unusable for recovery and for the standby (from memory of the 19c SQL Language Reference, unverified).

Seen in the lab:

- oracle: `archiver-stuck` (suite `oracle-20261206T011053Z-0cbe5b2`): with `DB_RECOVERY_FILE_DEST_SIZE` lowered in memory from 20 GiB to 3.9 GiB (6.1 GiB in use) ARCH failed with ORA-19809 for 199 s; the alert was delivered 167 s after the injection, after `OracleRedoDestinationInvalid` (122 s) and `OracleRedoArchivalRequired` (130 s), and the last of the three resolved 820 s after the limit was restored; transport and apply lag stayed 0 s. `backup-failed` in the same suite (one RMAN `backup archivelog all` that fails) did not fire it, where the first design did

## OracleRedoCheckpointNotComplete

The alert log recorded more than 40 times in 15 minutes that LGWR could not switch into the next online redo log group because a checkpoint had not completed. A LogsQL rule over the alert log, evaluated by vmalert-logs; the 40 is a choice of this project (the highest sliding 15 minute count outside the storm trials was 19 in the lab's week of history, 15 in the 2026-12-05 suite window, the storm trials reached 99 and 94), and it resolves when the count of the last 15 minutes is back to 40 or below, not a fixed time after the last entry. 19c writes one entry, without an ORA code, so the rule matches the text:

```text
Thread 1 cannot allocate new log, sequence 42
Checkpoint not complete
  Current log# 2 seq# 41 mem# 0: /u02/oradata/CDB19/redo02.log
```

(read in the CDB19 alert log, 232 entries 2026-11-30 to 2026-12-05). `Private strand flush not complete` after the same first line is another wait and does not count. Reference: [OracleRedoCheckpointNotComplete](../reference/oracledb-dg-pack-alerts.md#oracleredocheckpointnotcomplete).

Look first: The entries in VictoriaLogs, then the groups.

```text
_time:1h service.name:=oracledb service.instance.id:=<db_unique_name> "Checkpoint not complete" | stats by (_time:5m) count() entries
```

```sql
SELECT group#, sequence#, status, archived FROM v$log ORDER BY sequence#;
SELECT target_mttr, estimated_mttr, ckpt_block_lag FROM v$instance_recovery;
SELECT name, value FROM v$sysstat WHERE name IN ('redo size', 'background checkpoints completed', 'DBWR checkpoints');
```

Sessions wait in `log file switch (checkpoint incomplete)` while this happens. The remedies are the usual ones for the cause (general practice, not read in a source here, unverified): faster storage for the datafiles, more `DB_WRITER_PROCESSES`, or larger or more groups (on the standby's standby redo logs as well); read which one from what `V$INSTANCE_RECOVERY` and the I/O say, not from this alert.

Do not: lower `FAST_START_MTTR_TARGET` or `LOG_CHECKPOINT_INTERVAL` to a value that makes DBWR write more without checking the I/O first, and do not resize the groups of the primary alone.

Seen in the lab:

- oracle: `redo-switch-storm` (suite `oracle-20261206T011053Z-0cbe5b2`): the same storm (102 switches in 568 s on the CDB19 primary) wrote 98 `Checkpoint not complete` entries to VictoriaLogs (highest non-storm sliding count 19 in a week, read 2026-12-05); the alert (more than 40 in 15 minutes) was delivered 345 s after the start, and the scenario's last alert resolved 1525 s after the stop

## OracleRedoArchivalRequired

The alert log recorded `Cannot allocate log, archival required` in the last 15 minutes: every online redo log group is waiting to be archived and the database stops accepting changes until one is. A LogsQL rule over the alert log, evaluated by vmalert-logs; any one entry fires it and it resolves 15 minutes after the last entry. One entry, without an ORA code of its own (read in the CDB19 alert log on 2026-12-01, the `archiver-stuck` run):

```text
ORACLE Instance CDB19 - Cannot allocate log, archival required
Thread 1 cannot allocate new log, sequence 67
All online logs need archiving
Examine archive trace files for archiving errors
```

The entries before it name the cause (`ORA-16038`, `ORA-19809` and `Stuck archiver condition declared`); `ORA-00257` is what ordinary sessions get and did not appear in the alert log. Reference: [OracleRedoArchivalRequired](../reference/oracledb-dg-pack-alerts.md#oracleredoarchivalrequired).

Look first: The entries before the alert, then the destination.

```text
_time:1h service.name:=oracledb service.instance.id:=<db_unique_name> ("archival required" OR "Stuck archiver" OR ORA-16038 OR ORA-19809)
```

```sql
SELECT dest_id, status, error FROM v$archive_dest WHERE status <> 'INACTIVE';
SELECT space_limit / 1048576 AS limit_mb, space_used / 1048576 AS used_mb, space_reclaimable / 1048576 AS reclaimable_mb FROM v$recovery_file_dest;
SELECT group#, sequence#, status, archived FROM v$log ORDER BY sequence#;
```

Free the destination (recovery area limit, a full disk, a backup that deletes archived logs) and the archiver resumes by itself; [OracleRedoNoArchivedGroup](#oracleredonoarchivedgroup) and the redo destination alerts usually fire with it.

Do not: clear an unarchived log or add groups as the first move (see OracleRedoNoArchivedGroup).

Seen in the lab:

- oracle: `archiver-stuck` (suite `oracle-20261206T011053Z-0cbe5b2`): with `DB_RECOVERY_FILE_DEST_SIZE` lowered in memory the alert was delivered 130 s after the injection, 7 s after `OracleRedoDestinationInvalid`; the last of the scenario's three alerts resolved 820 s after the restore; no unexpected alert, and after the 18 minute settle the next scenario (`backup-failed`) started clean

## OracleInternalError

The alert log of the database recorded an ORA-00600 (internal error) or ORA-07445 (a process died on an exception) in the last 15 minutes; the alert resolves by itself 15 minutes after the last such entry. A LogsQL rule, evaluated by vmalert-logs against VictoriaLogs. Reference: [OracleInternalError](../reference/oracledb-dg-pack-alerts.md#oracleinternalerror).

Look first: The entry in VictoriaLogs (Grafana, the Oracle dashboard's alert-log panel, or Explore), then the trace file and incident it names.

```text
_time:1h service.name:=oracledb service.instance.id:=<db_unique_name> db.response.status_code:in("ORA-00600", "ORA-07445")
```

The filter of the rule in `packs/oracledb-dg/log-rules.yml`. On the database host, as the oracle user, `adrci` with `show incident` lists the incidents the error raised; the first argument in brackets of the ORA-00600 or ORA-07445 line is what Oracle Support asks for. An entry with the text `synthetic obenhub test` was written by the lab scenario, not by the database.

Seen in the lab:

- oracle: `alert-log-internal-error` (suite `oracle-20261129T034125Z-bcbd739`)

## OraclePrivateMemoryExhausted

A process failed with `ORA-04030` (out of process memory: the operating system or a per-process limit) or `ORA-04036` (the PGA of the instance or of a PDB passed `PGA_AGGREGATE_LIMIT`, the largest consumers were interrupted) in the last 15 minutes. A LogsQL rule over the alert log, warning, one alert per code (label `code`: 4030 or 4036); it resolves by itself 15 minutes after the last entry. Reference: [OraclePrivateMemoryExhausted](../reference/oracledb-dg-pack-alerts.md#oracleprivatememoryexhausted).

Look first: The entry and its trace file, then the processes that hold private memory.

```text
_time:1h service.name:=oracledb service.instance.id:=<db_unique_name> _msg:~"ORA-0?(4030|4036)([^0-9]|$)"
```

```sql
SELECT p.spid, s.username, s.module, ROUND(p.pga_used_mem/1048576) AS used_mb, ROUND(p.pga_max_mem/1048576) AS max_mb
  FROM v$process p LEFT JOIN v$session s ON s.paddr = p.addr ORDER BY p.pga_used_mem DESC FETCH FIRST 10 ROWS ONLY;
SELECT name, ROUND(value/1048576) AS mb FROM v$pgastat WHERE name IN ('total PGA allocated', 'maximum PGA allocated', 'aggregate PGA auto target');
```

`ORA-04036` is raised at the limit, so look at `PGA_AGGREGATE_LIMIT` (CDB19: 2 GB, `PGA_AGGREGATE_TARGET` 768 MB) before the session; SYS and background processes other than job queue processes are not terminated by it (Database Reference 19c). `ORA-04030` can also mean the host is out of memory (`free -m`) or a per-process limit is reached. The other `ORA-04xxx` codes of the lab are not alerts: `ORA-04022` (nowait request had to wait for a dictionary object lock) appears in the lab inside scheduler job entries that start with `ORA-27366` (job `LAB_TEMP_SORT`; assumption: written during worktree trials of `temp-exhausted`, their timestamps match no row of `runs.jsonl`), `ORA-04020`, `04021`, `04028` and `04045` are library cache lock and recompilation errors (19c Error Messages); none of them matches these rules.

A limit that is set in a PDB ends the session with `ORA-04036` on the client too, but when almost all of the process's PGA is application memory the trace says "Not creating incident for ORA-04036 error as application usage of PGA is at or above threshold" and "97% of process PGA usage is in application categories" and the alert log gets no entry: this alert does not see it (lab trial, 2026-12-06; the session waits in `acknowledge over PGA limit` first). Ask the application for the client error, and look at `V$SESSION` waits and `V$PGASTAT` of that PDB.

Do not: raise `PGA_AGGREGATE_LIMIT` to make the error go away before you know which session needs the memory; it protects the host.

Seen in the lab:

- oracle: `private-memory-exhausted` (suite `oracle-20261207T053106Z-2badb76`; the first design with a PDB19-only limit is described in the lab README): one non-SYS lab user of PDB19 filled a PL/SQL collection (1320 steps, total PGA 728 MB before) until the instance limit (2 GB, unchanged) ended its call, `ORA-04036` reached the client and, with an incident, the alert log on the first attempt (in every lab breach so far: 2 hand runs, the earlier trial runs and this suite run; not guaranteed, the scenario repeats once when the entry is missing), the alert was delivered 135.4 s after the injection and resolved 896.7 s after the revert started (15 minutes after the entry); total PGA 718 MB after the revert, transport and apply lag 0 s. The scenario also refuses a PDB19 that sets its own limit or another process above 200 MB of PGA, re-sizes the allocation before every attempt and holds the call 30 s as a safeguard. `OracleDiagIncidentNew` is allowed with it (the entry carries an incident; it fired with it in the trial of 2026-12-05). ORA-04030 was not produced (no safe way: it needs the host or a per-process limit, not tried)

## OracleCommitLatencyHigh

More than half of the `log file sync` waits of the last 5 minutes took 32 ms or more (unless the lab sets `obenhub.oracledb.commit_latency.limit`), with at least 300 waits in the window and a hold of 3 minutes. A commit waits for LGWR to write its redo to the online log and, on a `SYNC` standby, for the standby's write; the wait is the commit latency every session feels. The series are the cumulative per-bucket counters `oracledb.wait_event.bucket.waits` (`V$EVENT_HISTOGRAM`, bucket bound in `oracledb.wait.shorter_than`, `+Inf` for all waits; the sql_query receiver cannot send a histogram) and the rule takes `1 - increase(bound 32) / increase(+Inf)`. A histogram and not the mean because the commit latency of a database is its tail; Oracle's Data Guard guidance says the `log file sync` average is deceptive (read only through a search summary, the page itself did not load: unverified). The 32 ms bound, the share of one half and the gate of 300 waits (an idle database has a few slow commits) are choices of this project; no 19c manual read for this rule gives a figure. The 19c Reference describes `V$EVENT_HISTOGRAM` buckets as "waits of duration < num that are not included in any smaller bucket" and `CON_ID` 0 as instance-wide. Reference: [OracleCommitLatencyHigh](../reference/oracledb-dg-pack-alerts.md#oraclecommitlatencyhigh).

Look first: On the primary, whether the local redo write or the standby is slow.

```sql
SELECT event, total_waits, ROUND(time_waited_micro / total_waits / 1000, 1) AS avg_ms
FROM v$system_event
WHERE event IN ('log file sync', 'log file parallel write', 'SYNC Remote Write', 'LNS wait on SENDREQ', 'LGWR any worker group');
SELECT wait_time_milli, wait_count FROM v$event_histogram WHERE event = 'log file sync' ORDER BY 1;
```

`log file parallel write` slow as well: the storage of the redo logs (check the host disk metrics and where the online logs are). `log file parallel write` fast and `SYNC Remote Write` slow: the standby's write or the network (see the transport rules of this pack). The dashboard panels "Time in waits by wait class" and "Top 10 wait events by time" show where else the time goes.

Do not: move to `COMMIT WRITE NOWAIT` or `COMMIT_WAIT=NOWAIT` to quiet the alert: it changes durability (committed transactions can be lost at a crash), not the cause.

Seen in the lab:

- oracle: `slow-redo-and-reads` (suite `oracle-20261207T053106Z-2badb76`): LGWR and its workers capped at 20 write IOPS on the `/u02` device, three sessions committing: over 260 s `log file sync` averaged 131.6 ms over 5027 waits (98.2 % at 32 ms or more, 34.2 % at 128 ms or more), `log file parallel write` 64.2 ms. The same load with no throttle for 10 minutes (lab run of 2026-12-06, 83 commit waits a second): mean 32.3 ms over 50476 waits, 38.2 % at 32 ms or more, 3.6 % at 64 ms or more, 0.28 % at 128 ms or more, `log file parallel write` 13.0 ms: the lab's baseline share (38 %) is below the rule's one half, but not by much (a SYNC standby on a slow disk). `OracleCommitLatencyHigh` was delivered 270.3 s after the start and resolved 339.6 s after the revert started (the 5 minute window); transport and apply lag stayed 0 s, the guard did not release (`guard_releases` 0).

## OracleSingleBlockReadSlow

The average `db file sequential read` of the last 5 minutes was above 10 ms (unless the lab sets `obenhub.oracledb.single_block_read_latency.limit`, in seconds), with at least 300 reads in the window and a hold of 3 minutes. The figure is the increase of `oracledb.wait_event.time` over the increase of `oracledb.wait_event.waits` for the event (`V$SYSTEM_EVENT`, instance-wide). 10 ms is Oracle's: "Most systems are performing satisfactorily if latency is fewer than 10 milliseconds" (19c Database 2 Day + Performance Tuning Guide, Monitoring Real-Time Database Performance, "Monitoring I/O", read 2026-12-06). The event includes reads that the operating system's page cache serves (CDB19 runs `filesystemio_options` none), which pull the mean down, so a slow disk behind a hot cache can stay quiet; the bucket series of the dashboard panel show the tail. Upstream `oracledb.io.single_block.read.latency` reads `V$SYSMETRIC` (a metric view, ADR 0010 decision 1) and is not enabled. Reference: [OracleSingleBlockReadSlow](../reference/oracledb-dg-pack-alerts.md#oraclesingleblockreadslow).

Look first: On the primary, which files are slow and whether the storage is saturated.

```sql
SELECT event, total_waits, ROUND(time_waited_micro / total_waits / 1000, 2) AS avg_ms
FROM v$system_event WHERE event IN ('db file sequential read', 'db file scattered read', 'direct path read');
SELECT file#, small_read_reqs, ROUND(small_read_servicetime / NULLIF(small_read_reqs, 0) / 1000, 2) AS avg_ms FROM v$iostat_file WHERE filetype_name = 'Data File' ORDER BY small_read_servicetime DESC FETCH FIRST 10 ROWS ONLY;
```

(`V$IOSTAT_FILE` column names from memory of the 19c Reference, unverified.) A rise with no change in the storage is usually a statement that now reads many more blocks: compare the User I/O class of the dashboard and the busiest statements in `V$SQLSTATS` (`DISK_READS`).

Do not: grow the buffer cache before you know whether the slow reads are the storage or the volume.

Seen in the lab:

- oracle: `slow-redo-and-reads` (suite `oracle-20261207T053106Z-2badb76`): two sessions reading random rows of a cold 160 MB table under a read cap of 20 IOPS: `db file sequential read` averaged 25.6 ms over 1490 waits in 260 s; the same sessions with no cap (the 10 minute run above) averaged 1.74 ms over 1161 waits (most blocks come from the operating system's cache or the buffer cache). Delivered 255.2 s after the start (`OracleCommitLatencyHigh` at 270.3 s); the last alert resolved 339.6 s after the revert started (`OracleCommitLatencyHigh`).

## OracleResourceManagerThrottling

Sessions of one container spent, over the last 5 minutes, more than half a second per second (unless the lab sets `obenhub.oracledb.resource_manager_wait.limit`) waiting on `resmgr:cpu quantum`, summed over the consumer groups of the container, with a hold of 5 minutes. That wait is the Resource Manager holding a session back on purpose because the active plan gives its group less CPU than it wants (`V$RSRC_CONSUMER_GROUP.CPU_WAIT_TIME`, "cumulative amount of time that sessions waited for CPU on the resmgr: cpu quantum wait event because of resource management", 19c Database Reference); it is not a lack of CPU on the host. The alert carries the container, the plan in force and the Job Scheduler window that enabled it (`none` when a user set it).

Tell the plan apart first, from the labels of the alert or the dashboard panel "Resource Manager: CPU wait per consumer group, with the active plan":

- `DEFAULT_MAINTENANCE_PLAN` with a window named `*_WINDOW` (`MONDAY_WINDOW`, `SATURDAY_WINDOW`): the default maintenance window, started by the scheduler, usually in the root and in the PDBs; the group is `ORA$AUTOTASK`, the automatic maintenance tasks (statistics, space advisor) are held back by design and that is the plan doing its job. Look at the window's duration and whether the tasks end in it. Throttled tasks that do not finish are a reason to resize the window or the plan, not to disable the Resource Manager.
- Any other plan with window `none`: somebody set `resource_manager_plan` (the PDB's own parameter, or the root's), and the group named in the panel is the one held back. Whose is it, and is the limit intended?
- A CDB plan (the root's row): its limits are on PDBs, not consumer groups (`V$RSRC_PDB`); a group in the root throttled under a CDB plan is the root's own sessions.

Look first: which plan and window are in force, which groups wait, and which sessions are in them.

```sql
SELECT con_id, name, is_top_plan, cpu_managed FROM v$rsrc_plan;
SELECT con_id, name, ROUND(cpu_wait_time / 1000) AS wait_s, ROUND(consumed_cpu_time / 1000) AS cpu_s FROM v$rsrc_consumer_group ORDER BY cpu_wait_time DESC;
SELECT con_id, name, window_name, enabled_by_scheduler, start_time, end_time FROM v$rsrc_plan_history ORDER BY sequence# DESC, con_id FETCH FIRST 10 ROWS ONLY;
SELECT con_id, resource_consumer_group, COUNT(*) FROM v$session WHERE type = 'USER' GROUP BY con_id, resource_consumer_group;
SELECT window_name, resource_plan, active, next_start_date, duration FROM dba_scheduler_windows ORDER BY next_start_date;
```

`DBA_SCHEDULER_WINDOWS.ACTIVE` is not the plan in force: on the lab on 2026-12-06 `SUNDAY_WINDOW` was `ACTIVE` while `V$RSRC_PLAN_HISTORY` and `V$RSRC_PLAN` showed no maintenance plan in any container, so read the history. A PDB's counters restart from 0 when its plan changes ("Statistics in V$RSRC_CONSUMER_GROUP are reset when a PDB changes its resource plan"), which the alert's `increase` does not count as time. The plan name is a label of the alert, so a plan change while the throttling goes on resolves the old plan's alert and starts the new one with a fresh 5 minute hold (unit test in `packs/oracledb-dg/tests/oracledb-dg-sessions-and-redo.yml`).

Do not: set `RESOURCE_MANAGER_PLAN` of the root or a PDB to empty or to `ORA$INTERNAL_CDB_PLAN` in a hurry to end the wait without knowing why the plan was set; and do not read the alert as a lack of CPU (see the host CPU alerts for that). A PDB plan that has CPU directives with no CDB plan makes Resource Manager enable `DEFAULT_CDB_PLAN` in the root by itself (19c Database Reference, `RESOURCE_MANAGER_PLAN`), so a plan set in one PDB is visible in the root's row of the panel.

Seen in the lab:

- oracle: `resource-manager-throttling` (suite `oracle-20261207T053106Z-2badb76`; the earlier trial of 2026-12-06 passed on its second attempt, the first failed in its revert on ORA-29368, fixed): a PDB19-only plan `LAB_RM_PLAN` (`LAB_RM_GROUP` `utilization_limit` 10, `OTHER_GROUPS` 50) set with `SCOPE = MEMORY`, three sessions mapped by module in 15 s CPU calls: the group's `CPU_WAIT_TIME` was 53.0 s 45 s after the plan was enabled, the container averaged 1.03 s of CPU wait per second over 491 s (in the trial the sessions used about 1.4 CPUs of 4; the 10 % cap was not seen, and the 1.5 CPU OS quota of the burner unit is close to that figure, so whether Resource Manager or the OS quota limited them is unverified; `cpu_count` is 4 in the root and in PDB19), the alert was delivered 487.5 s after the start with plan `LAB_RM_PLAN` and window `none` named, resolved 68.5 s after the revert started. The root's current plan went `ORA$INTERNAL_CDB_PLAN` to `DEFAULT_CDB_PLAN` while the PDB plan was on and back after, its parameter stayed empty; lag 0 s. Before the trial `SUNDAY_WINDOW` had enabled `DEFAULT_MAINTENANCE_PLAN` in the root and PDB19 after an instance restart at 14:44 (the series showed it with the window name; nothing was throttled, `ORA$AUTOTASK` waited 0 ms); the window was closed with `DBMS_SCHEDULER.CLOSE_WINDOW` in the root and in PDB19 to get a baseline, which ends its maintenance plan until the next window. The burner unit's `ExecStopPost` safety net (plan set back when the shell dies) was not exercised in the suite or in any trial. The suite run started with no window open (`window_closed` null), and so did the run of suite `oracle-20261209T094632Z-0d3d95f` (alert 490.3 s, resolved 86.4 s). The automatic close ran in suite `oracle-20261209T040415Z-b0e6972` (that suite stopped later at another scenario; this run passed): at 08:17Z the `TUESDAY_WINDOW` of `PDB19` was open (its scheduler time zone is `PST8PDT`, the root's `Etc/UTC`, read 2026-12-09, so its 22:00 is 06:00 UTC in winter), the scenario closed it (`window_closed` `PDB19:TUESDAY_WINDOW`), the container averaged 0.95 s of CPU wait per second over 518 s, the alert was delivered 533.2 s after the start and resolved 71.8 s after the revert started. Before that it was evidenced by a trial run on 2026-12-06 23:40Z (before the per-container guard of the pre-flight was added; worktree, no suite) with `SUNDAY_WINDOW` opened by hand in the root and in PDB19 beforehand: the scenario closed both (`window_closed` `root:SUNDAY_WINDOW,PDB19:SUNDAY_WINDOW`), the container averaged 1.03 s of CPU wait per second over 488 s, the alert was delivered 493.3 s after the injection and resolved 69.7 s after the revert started.

## OracleTMLockContention

Sessions of the instance spent, over the last 5 minutes, more than half a second per second (unless the lab sets `obenhub.oracledb.tm_wait.limit`) waiting on `enq: TM - contention`, with a hold of 5 minutes: on average at least one session in two is waiting for a table lock all the time. A TM enqueue is a lock on a table (`V$EVENT_NAME`, wait class Application: 19c Database Reference, [V$EVENT_NAME](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/V-EVENT_NAME.html), read on the lab's CDB19; the counter itself is [V$SYSTEM_EVENT](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/V-SYSTEM_EVENT.html)). The usual cause is a foreign key without an index on the child table: "The database acquires a full table lock on the child table when no index exists on the foreign key column of the child table, and a session modifies a primary key in the parent table (for example, deletes a row or modifies primary key attributes) or merges rows into the parent table" (19c Database Concepts, "Locks and Unindexed Foreign Keys", read 2026-12-07 through a page fetch; the page names no lock mode). Other causes: DDL against a table that has uncommitted DML, `LOCK TABLE`, and bitmap indexes (assumptions from general Oracle knowledge, not read for this page). The series is instance-wide (`V$SYSTEM_EVENT` has `CON_ID` 0), so the alert names the instance, not the container.

The inventory is the metric `oracledb.foreign_key.unindexed.count` and the panel "Foreign keys without an index, per container and owner": enabled foreign keys whose columns are not the first columns of any index of the child table, per container and owner, Oracle-maintained schemas left out, read every 5 minutes (`queries-slow.yaml`). A count above 0 for the owner whose tables are blocked is the finding; it is not an alert of its own, because an unindexed foreign key whose parent key is never changed is harmless ("The only exception is when the matching unique or primary key is never updated or deleted", same page) and a permanent count would be a permanent alert.

Look first: who waits, on which table, and who holds it; then which keys of that owner have no index.

```sql
SELECT s.sid, s.con_id, s.blocking_session, s.event, BITAND(s.p1, 65535) AS mode_requested, s.p2 AS object_id, ROUND(s.wait_time_micro / 1000000) AS waited_s
FROM v$session s WHERE s.event = 'enq: TM - contention';
SELECT owner, object_name FROM cdb_objects WHERE con_id = :con_id AND object_id = :object_id;
```

(Columns of `V$SESSION`: 19c Database Reference, [V$SESSION](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/V-SESSION.html); `CDB_OBJECTS` is the `CDB_` form of [DBA_OBJECTS](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/DBA_OBJECTS.html), the same columns plus `CON_ID` by the usual convention, not stated on that page. `P1` of an enqueue wait holds the lock type in the high bytes and the requested mode in the low two bytes, `P2` the object id: the lab trial read mode 4 and the child table's object id this way; the encoding is from general Oracle knowledge, unverified in a manual.) The keys without an index of one owner, in the container of the table (the test of the inventory, listing the keys instead of counting them):

```sql
SELECT f.owner, f.table_name, f.constraint_name
FROM (
  SELECT k.owner, k.table_name, k.constraint_name
  FROM dba_constraints k
  WHERE k.constraint_type = 'R' AND k.status = 'ENABLED' AND k.owner = :owner AND k.table_name NOT LIKE 'BIN$%'
) f
WHERE (f.owner, f.constraint_name) NOT IN (
  SELECT m.owner, m.constraint_name
  FROM (
    SELECT cc.owner, cc.constraint_name, ic.index_owner, ic.index_name, COUNT(*) AS hit, MAX(cc.n) AS n
    FROM (
      SELECT x.owner, x.constraint_name, x.table_name, x.column_name,
             COUNT(*) OVER (PARTITION BY x.owner, x.constraint_name) AS n
      FROM dba_cons_columns x WHERE x.owner = :owner
    ) cc
    JOIN dba_ind_columns ic ON ic.table_owner = cc.owner AND ic.table_name = cc.table_name
         AND ic.column_name = cc.column_name AND ic.column_position <= cc.n
    GROUP BY cc.owner, cc.constraint_name, ic.index_owner, ic.index_name
  ) m
  WHERE m.hit = m.n
)
ORDER BY f.table_name, f.constraint_name;
```

This list form gave 43 rows for `SYS` and 8 for `SYSTEM` in the root of the lab's CDB19 as `SYSDG` (2 s each), the same counts as a second, correlated formulation of the test and as the inventory query's per-owner counts with the Oracle-maintained filter off (`obenhub-runs/t2g4/m2.log`, `m7.log`); it reads the `DBA_` views of the container you are connected to ([DBA_CONSTRAINTS](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/DBA_CONSTRAINTS.html), [DBA_CONS_COLUMNS](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/DBA_CONS_COLUMNS.html), [DBA_IND_COLUMNS](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/DBA_IND_COLUMNS.html), 19c Database Reference). The decision whether to add an index is the application owner's: an index costs space and DML time on the child, and a key whose parent is never changed does not need one.

Do not: kill a session before you know whose it is. The blocker is the session with the open transaction on the child table, and `OracleLongTransaction` and `OracleBlockedSessions` name the same session. An index created during the incident is a change to the application's schema (assumption, not tested: building it can itself wait for the open transactions on the table).

Seen in the lab:

- oracle: `tm-lock-unindexed-fk` (suite `oracle-20261207T123136Z-78f1d17`, again in suite `oracle-20261209T201542Z-af26038` after the rewrite of the foreign-key query: alert 425.2 s, resolved 322.7 s; the trials of 2026-12-07 from a worktree passed too): in `PDB19` the owner `LAB_TM_OWNER` (no authentication) with a parent table of 10 rows and a child table of 3 rows joined by a foreign key without an index; one session updated a child row and kept the transaction open, three sessions deleted parent rows that have no child and waited on `enq: TM - contention`, requested mode 4 on the child table's object id (read from `V$SESSION`, P1 and P2). `V$SYSTEM_EVENT` showed 3 waits and 1223.3 s at the alert and 3 waits and 1319.3 s 450 s into the run, with the three sessions still waiting: the time of waits that were still running was already credited (one run, other events not measured; the 19c page for the view says nothing on it). The alert was delivered 415.7 s after the start and resolved 324.0 s after the revert started (the 5 minute window). The inventory series for `LAB_TM_OWNER` in `PDB19` read 1, first sample 249 s after the tables were created in the trial (the 5 minute receiver), and no other owner had a series. The same load also fired `OracleBlockedSessions` (132 s after the start in the trial), `OracleLongTransaction` (147 s) and `OracleLongActiveCall` (162 s), which the scenario allows: they are the same session pair seen from other signals. Lag 0 s before, during and after, no collector error.

## OracleCursorMutexContention

Sessions of the instance spent, over the last 5 minutes, more than half a second per second (unless the lab sets `obenhub.oracledb.cursor_mutex_wait.limit`) waiting on `cursor: pin S wait on X`, with a hold of 5 minutes: on average at least one session in two is waiting all the time for a cursor that another session holds exclusively. The event is in wait class Concurrency with parameters `idn`, `value` and `where` (`V$EVENT_NAME`, read on the lab's CDB19; 19c Database Reference, [V$EVENT_NAME](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/V-EVENT_NAME.html), whose page lists the columns, not the events); the counter is [V$SYSTEM_EVENT](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/V-SYSTEM_EVENT.html). By its name a session waits for a shared pin on a cursor that another session holds exclusively; that reading is inferred from the name and from the lab runs below, not from a manual (the page for the view lists columns, not events). Other cursor and mutex events (`cursor: pin S`, `cursor: pin X`, `cursor: mutex S`, `cursor: mutex X`, `library cache: mutex X`) are not read by the alert: in the lab run below they gained 0.0 to 0.1 s while `cursor: pin S wait on X` gained 37 s, and `library cache: mutex X` has an idle baseline of up to 0.14 s per second on the lab's CDB19.

Look first: which statements, and who waits.

```sql
SELECT s.con_id, s.sid, s.sql_id, s.event, ROUND(s.wait_time_micro / 1000000, 1) AS waited_s, s.blocking_session
FROM v$session s WHERE s.event = 'cursor: pin S wait on X';
SELECT sql_id, version_count, loaded_versions, invalidations, loads, parse_calls, executions, SUBSTR(sql_text, 1, 60) AS text
FROM v$sqlarea WHERE con_id = :con_id AND sql_id = :sql_id;
```

(Columns: 19c Database Reference, [V$SESSION](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/V-SESSION.html) and [V$SQLAREA](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/V-SQLAREA.html); `INVALIDATIONS` is the "Total number of invalidations over all the child cursors".) A statement whose `INVALIDATIONS` grows by many per minute is being invalidated and rebuilt: in the lab the waits appeared while statistics were gathered with `NO_INVALIDATE => FALSE` every second, but the hot statement itself showed 0 invalidations in the third run, so the cause is not established; other DDL on the tables may do the same (unverified: in a lab test `COMMENT ON TABLE`, `GRANT`, `REVOKE` and three `ALTER TABLE` forms left `INVALIDATIONS` at 0, only `DBMS_STATS.GATHER_TABLE_STATS(..., no_invalidate => FALSE)` raised it to 1, `obenhub-runs/t2g5/m4-exp.log`). A statement with many versions makes every parse slower: see OracleHighCursorVersionCount.

Do not: purge or flush the shared pool to "clear" it. A flush forces every session to hard parse everything at once, which can only add to the waits. `DBMS_SHARED_POOL.PURGE` of one cursor (flag `C`, address and hash from `V$SQLAREA`) is what the lab scenario uses for its own two statements, and it is still a hard parse for the next execution.

Seen in the lab:

- oracle: `cursor-contention` (suite `oracle-20261209T094632Z-0d3d95f`, figures at the end of this item; before it three trial runs of 2026-12-07 from a worktree, the first reported `OracleLongActiveCall` as unexpected and is now allowed; the figures below are from the third trial): in `PDB19` the owner `LAB_CUR_OWNER` (no authentication) with one 10-row table; three sessions executed in a loop one statement of 500 `UNION ALL` branches while a fourth gathered statistics on its table with `NO_INVALIDATE => FALSE` once a second. `V$SYSTEM_EVENT` for `cursor: pin S wait on X` went from 3380 waits and 2223.0 s before the run to 4557 and 2792.5 s at the alert: 569.5 s in the 701 s between the two readings, about 0.8 s per second (4 sessions on 4 CPUs); the second run read 1066.8 s in 880 s, about 1.2 s per second, so the rate varies by half between runs. A manual 40 s run with the same load gave 5 loads and 5 invalidations of the executed statement, 65 waits and 37.0 s, with `library cache lock` at 16.9 s beside it (`m4-exp.log`). In the third run the executed statement had 1 load, 0 invalidations and 48 executions at the alert (about 16 per session in 12 minutes), while at the revert the recursive statistics statements of the lab module (`SQL Analyze`, an `opt_param` query) had 1878 and 579 invalidations; which cursor the waiters wait for was not established, and the executed statement was not in `V$SQLAREA` any more when the revert listed the lab rows (not examined). The mechanism is inferred, not measured. The alert was delivered 560 s after the start (458 s and 476 s in the two earlier runs, from the delivered alert timestamps) and resolved 172 s after the revert started (193 s in the second run). The same load made `OracleLongActiveCall` fire (each session runs one PL/SQL block as one call), which the scenario allows. A run of four sessions that only made 48 versions of a statement did not move the event (+0.04 s). Lag 0 s before, during and after, no collector error. In the suite run (instance restarted since the trials) the event went from 13 waits and 0.2 s before the run to 1661 and 830.6 s at the alerts, about 0.9 s per second over the roughly 945 s from the start; the executed statement had 2 loads, 1 invalidation and 161 executions at the alert; the mutex alert was delivered 519.8 s after the start and the version alert 939.8 s, resolved 187.3 s and 262.3 s after the revert started; the revert purged 25 lab rows of `V$SQLAREA`, none failed; no unexpected alert, lag 0 s, no collector error.

## OracleHighCursorVersionCount

The statement with the most child cursors in a container has more than 100 versions (unless the lab sets `obenhub.oracledb.sql_version_count.limit`), for 10 minutes: `oracledb.sql.max_version_count`, the highest `VERSION_COUNT` of `V$SQLAREA` per container, read every 5 minutes (`queries-slow.yaml`). `VERSION_COUNT` is the "Number of child cursors that are present in the cache under this parent" ([V$SQLAREA](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/V-SQLAREA.html), 19c Database Reference). A child is added when the session that runs the statement does not match an existing one; `V$SQL_SHARED_CURSOR` says why, one column per reason, set to Y for the reason that applies ("explains why a particular child cursor is not shared with existing child cursors. Each column identifies a specific reason why the cursor cannot be shared", [V$SQL_SHARED_CURSOR](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/V-SQL_SHARED_CURSOR.html)): two of the columns are `OPTIMIZER_MISMATCH` (the optimizer environment differs) and `BIND_MISMATCH` (the bind metadata differs); the page lists the others. The reasons are not metrics: there are dozens of columns and the answer is for one statement, so the queries below are the way in.

```sql
SELECT con_id, sql_id, version_count, loaded_versions, invalidations, executions, SUBSTR(sql_text, 1, 80) AS text
FROM v$sqlarea WHERE version_count > 100 ORDER BY version_count DESC FETCH FIRST 10 ROWS ONLY;
SELECT * FROM v$sql_shared_cursor WHERE con_id = :con_id AND sql_id = :sql_id;
```

The second query returns one row per child with a `Y` or `N` in each reason column; count the `Y` per column to find the reason that makes the versions (a `SELECT` over `UNPIVOT` of the columns of your release does it; the columns differ between releases, so this page does not list them). Cost of the inventory query on the lab's CDB19 (about 2800 cursors): 0.05 to 0.16 s; on a large shared pool it was not measured (unverified).

Cause and fix belong to the application: sessions that run the same statement with different optimizer settings, bind variable lengths or languages, or a cursor that is never shared. Cursors are not removed by an alert and do not go away until they age out of the shared pool or are purged, so a warning that stays is a finding, not an incident; raise `obenhub.oracledb.sql_version_count.limit` if the application legitimately keeps more.

Do not: set `CURSOR_SHARING` or any parameter during an incident to make the number go down. The lab scenario creates its versions with a session parameter (`optimizer_index_cost_adj`), which is a legal reason for a new child.

Seen in the lab:

- oracle: `cursor-contention` (same runs): one session executed one statement 120 times under `optimizer_index_cost_adj` 1 to 120: `V$SQLAREA` `VERSION_COUNT` 120, `LOADED_VERSIONS` 120, and `V$SQL_SHARED_CURSOR` showed `OPTIMIZER_MISMATCH = Y` on 119 of the 120 children and `BIND_MISMATCH = Y` on none (the first child has nothing to mismatch). It took 0.4 s. `oracledb.sql.max_version_count` read 120 for `PDB19` (the 5 minute receiver) and at most 7 for the other containers in the last hour; the alert was delivered 694.6 s after the start (878.0 s and 880.8 s in the two earlier runs: the 5 minute sample the 10 minute hold waits for falls differently each time), and resolved 262.1 s after the revert started. The revert purges the lab cursors with `DBMS_SHARED_POOL.PURGE`, flag `C`, one row at a time. The rows it takes are the `V$SQLAREA` rows of the two marked statements plus every row of module `lab-cursor` or parsing schema `LAB_CUR_OWNER`; it found 4 (the versions statement, the block that made the versions, and two recursive statistics statements of the gathers), purged 4, 0 failed, and 0 matched afterwards, which is the check that no lab cursor was left. An earlier version looked for the two marked statements only and left the recursive ones in the shared pool (4 found by a pre-flight after the second run, purged by hand). The shared pool as a whole is never flushed.

## OracleSequenceContention

Sessions of the instance spent, over the last 5 minutes, more than half a second per second (unless the lab sets `obenhub.oracledb.sequence_wait.limit`) waiting on `row cache lock` and `enq: SQ - contention` together, with a hold of 5 minutes: on average at least one session in two is waiting all the time. `row cache lock` is "The session is trying to get a data dictionary lock" with the parameters `cache id`, `mode` and `request` (19c Database Reference, Descriptions of Wait Events, "row cache lock", read 2026-12-08 through a page fetch; the entry gives no wait class, `V$EVENT_NAME` on the lab's CDB19 says Concurrency); `enq: SQ - contention` is in wait class Configuration there (`V$EVENT_NAME`, lab read 2026-12-08; the page entry for it was not seen in the part of the page that was read, so what it waits for is inferred from the name: the enqueue of sequence number allocation, unverified). The counter is [V$SYSTEM_EVENT](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/V-SYSTEM_EVENT.html) and the series is instance-wide, so the alert names the instance, not the container. `row cache lock` is any dictionary cache lock: the alert fits a sequence only when the waiters' cache id is the one of `dc_sequences`, which is 13 in `V$ROWCACHE` on the lab's CDB19 (read 2026-12-08; the number is release specific, look it up by name).

The oracledb receiver of contrib v0.166.0 has no sequence metric (`receiver/oracledbreceiver/metadata.yaml` at that tag, read 2026-12-08), so the inventory is a `sql_query` of the slow tier. It is the pair of metrics `oracledb.sequence.nocache.count` and `oracledb.sequence.small_cache.count` and the panel "Sequences with no cache or a small cache, per container": sequences of the container with `CACHE_SIZE` 0 and with 1 to 19 (the `CREATE SEQUENCE` default is 20: 19c SQL Language Reference, [CREATE SEQUENCE](https://docs.oracle.com/en/database/oracle/oracle-database/19/sqlrf/CREATE-SEQUENCE.html), read 2026-12-08 through a page fetch), Oracle-maintained schemas left out, read every 5 minutes (`queries-slow.yaml`). It is not an alert of its own: a NOCACHE sequence can be deliberate and costs nothing until many sessions call it, and a count that stays above 0 would be a permanent alert. `CACHE_SIZE` is the "Number of sequence numbers to cache" ([ALL_SEQUENCES](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/ALL_SEQUENCES.html), the page `DBA_SEQUENCES` points to). The metrics have no owner or sequence name attribute (both are chosen by the operator, unbounded, ADR 0009); the query below names them.

Look first: who waits, on which cache, and which sequences are small.

```sql
SELECT s.con_id, s.sid, s.event, s.p1 AS cache_id, r.parameter AS cache_name, s.sql_id, ROUND(s.wait_time_micro / 1000000, 1) AS waited_s
FROM v$session s LEFT JOIN v$rowcache r ON r.cache# = s.p1 AND r.subordinate# IS NULL
WHERE s.state = 'WAITING' AND s.event = 'row cache lock';
SELECT sequence_owner, sequence_name, cache_size, order_flag, last_number
FROM dba_sequences
WHERE cache_size < 20 AND sequence_owner IN (SELECT username FROM dba_users WHERE oracle_maintained = 'N')
ORDER BY cache_size, sequence_owner, sequence_name;
```

(Columns: 19c Database Reference, [V$SESSION](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/V-SESSION.html) (`STATE = 'WAITING'`: the session is waiting now; otherwise `EVENT` and `P1` describe its last wait), [DBA_SEQUENCES](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/DBA_SEQUENCES.html), which points to ALL_SEQUENCES for the columns, [DBA_USERS](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/DBA_USERS.html) (`ORACLE_MAINTAINED`), [V$ROWCACHE](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/V-ROWCACHE.html) (`CACHE#`, `PARAMETER`) and [V$EVENT_NAME](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/V-EVENT_NAME.html) (`PARAMETER1`); on the lab's CDB19 `CACHE#` 13 is `dc_sequences` and has no subordinate row, and `PARAMETER1` of `row cache lock` is `cache id` (lab read), so `P1` of the wait is the cache id. The first statement is run in the root and sees every container; the second runs in the container of the sequences, and `SQL_ID` of the waiter names the statement that calls `NEXTVAL`.)

The fix is the application owner's: `ALTER SEQUENCE ... CACHE n` is a change to the application's schema (assumption, not tested: it needs no downtime). A larger cache loses the cached numbers at an instance failure ("If a system failure occurs, then all cached sequence values that have not been used in committed DML statements are lost", 19c SQL Language Reference, CREATE SEQUENCE), so a sequence that must not skip is a design decision, not a tuning one.

Do not: raise the cache of a sequence during an incident without the owner (the numbers it skips are gone for good), and do not read the alert as proof of a sequence: check the cache id first.

Seen in the lab:

- oracle: `sequence-contention` (suite `oracle-20261209T094632Z-0d3d95f`, figures at the end of this item; the figures below are from the trial run of 2026-12-08 from a worktree, with `mise run check` running on the same box): in `PDB19` the owner `LAB_SEQ_OWNER` (no authentication) with one NOCACHE sequence and one with a cache of 5; three bequeath sysdba sessions called `NEXTVAL` of the NOCACHE sequence in 10 s PL/SQL calls for 475 s (about 266490 calls in total, from LAST_NUMBER, which may be one above the calls; 561 per second; the first manual run, below, made about 1900 per second on an idle box, so the call rate varies by a factor of three between runs). `V$SYSTEM_EVENT` for `row cache lock` went from 328514 waits and 345.9 s before the run to 530673 and 1198.8 s at the alert, 853 s in the 445 s between the two readings, about 1.9 s per second for three sessions; the sampled waiters (2 of 3) showed cache id 13, `dc_sequences` in `V$ROWCACHE`. `enq: SQ - contention` had no row in `V$SYSTEM_EVENT` at any of the three readings. The alert was delivered 440.3 s after the start and resolved 279.2 s after the revert started (the 5 minute window); no other alert was delivered (`OracleLongActiveCall` stayed quiet: every call lasts 10 s). The inventory series for `PDB19` read 1 NOCACHE and 1 small cache sequence (peak 1 and 1, against 0 and 0 in `DBA_SEQUENCES` before) and the other containers' sum stayed 0. The load wrote 177.8 MB of redo in 475 s (0.37 MB per second, one 200 MB log switch); lag 0 s before and after, at most 1 s during; no collector error. Before the scenario, two manual runs of the load (150 s and 25 s, same day, idle box) gave the same event: 302195 calls in about 157 s, `row cache lock` +296.7 s (about 1.9 s per second), every sampled waiter on cache id 13 (2 or 3 of the 3 sessions at each of 10 samples 15 s apart), 200.6 MB of redo in 157 s (1.28 MB per second), a host load average of 1.89 in the last sample (2.15 at the 135 s sample; 4 CPUs, `CPUQuota` 300 %), the longest `LAST_CALL_ET` 10 s; `row cache mutex` went from 973 waits and 3.85 s to 16864 and 99.8 s (0.6 s per second; its idle baseline was at most 0.021 s per second, the maximum 5 minute rate over the 3 days before the trials) and is not read by the alert. The rule's expression evaluated on the stored series of the first manual run 20 s after it ended read 0.994. In the suite run (host load average 0.26 before) the sessions made about 870097 calls in 472 s (from LAST_NUMBER, about 1840 per second, close to the manual run on an idle box), `row cache lock` went from 5 waits and 0.02 s to 795896 and 828.0 s at the alert (about 1.9 s per second over the 440 s to the alert), 2 sessions waited on cache id 13 at the alert, `enq: SQ - contention` again had no row, the inventory peaked at 1 and 1 with the other containers at 0, the load wrote 578 MB of redo (3 log switches), the alert was delivered 440.1 s after the start and resolved 296.5 s after the revert started; no unexpected alert, lag 0 s, no collector error.

## OracleOpenCursorsNearLimit

The user session of a container with the most open cursors holds more than 90 percent (unless the lab sets `obenhub.oracledb.open_cursors_ratio.limit`) of `open_cursors` for 5 minutes: `oracledb.session.cursor.open.max`, the highest `opened cursors current` of any user session of the container (`V$SESSTAT`), divided by `oracledb.session.cursor.limit`, the `open_cursors` in force for it (the PDB's own value in `V$SYSTEM_PARAMETER`, else the instance's), both read every 15 s (`queries-primary.yaml`). `OPEN_CURSORS` "specifies the maximum number of open cursors (handles to private SQL areas) a session can have at once" and is "Modifiable in a PDB: Yes" ([OPEN_CURSORS](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/OPEN_CURSORS.html), 19c Database Reference, read 2026-12-09 as page text), so the limit is per session and per container and the signal is the maximum over sessions, never the sum. The session is not a label (ADR 0009); the query below names it. The receiver's `oracledb.cursor.open` (off by default) is the sum over the whole instance, with no maximum and no limit, so it cannot show this. The 0.9 default and the 5 minute hold are project choices (no Oracle figure); the PDB-row branch of the limit (a PDB with its own `open_cursors`) was not exercised, the lab's PDB19 has none.

Measured on the lab's CDB19 (2026-12-09, `obenhub-runs/t2g8/m3-sample1.log`, `m5-session.log`): 250 `DBMS_SQL` cursors, opened and parsed with the handles dropped, took one PDB19 session from 5 to 255 `opened cursors current`, and with `open_cursors` 300 the session got `ORA-01000` on its 300th extra cursor, when the count read 301 (296 after closing 5): the count includes cursors the session's own PL/SQL holds, so a ratio of 1 is the failure. `V$OPEN_CURSOR` listed those cursors as `OPEN-RECURSIVE` (283 of the statement `select 1 from dual`, `rb1.log`) and 1 `OPEN` cursor, which is the 284 `opened cursors current` read; the cached ones listed (`SESSION CURSOR CACHED`, `PL/SQL CURSOR CACHED`, 3 of the 5 rows printed) were not part of that count (inferred from those five rows, not tested further).

Look first: which session, and what it holds.

```sql
SELECT s.con_id, s.sid, s.serial#, s.username, s.machine, s.program, t.value AS open_cursors
FROM v$sesstat t
JOIN v$statname n ON n.statistic# = t.statistic# AND n.name = 'opened cursors current'
JOIN v$session s ON s.sid = t.sid AND s.type = 'USER'
ORDER BY t.value DESC FETCH FIRST 5 ROWS ONLY;
SELECT o.cursor_type, o.sql_id, COUNT(*) AS cursors, MAX(SUBSTR(o.sql_text, 1, 40)) AS sql_text
FROM v$open_cursor o WHERE o.sid = :sid AND o.con_id = :con_id
GROUP BY o.cursor_type, o.sql_id ORDER BY cursors DESC FETCH FIRST 10 ROWS ONLY;
```

(Columns: 19c Database Reference, [V$SESSTAT](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/V-SESSTAT.html) (`CON_ID` is the container of the session; the statistic is found by name through [V$STATNAME](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/V-STATNAME.html)), [V$SESSION](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/V-SESSION.html) and [V$OPEN_CURSOR](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/V-OPEN_CURSOR.html) ("lists cursors that each user session currently has opened and parsed, or cached"; `CURSOR_TYPE`, `SQL_ID`, `SQL_TEXT`), read 2026-12-09 as page text; both statements were run read-only on the lab's CDB19 while the scenario's session held 284 cursors, `rb1.log`.) One `SQL_ID` with hundreds of cursors is the leak: the application opens a cursor per call and never closes it.

The fix belongs to the application: close the cursor (a statement handle, a `REF CURSOR`, a `DBMS_SQL` cursor) when the call is done. Raising `open_cursors` only moves the failure; it is a parameter change that a PDB can also hold on its own, decided by the owner.

Do not: raise `open_cursors` or kill the session during an incident without the owner (a pool that holds cursors on purpose would reopen them); and do not read the number as memory use: the session in the lab held 284 cursors with 3.4 MB of PGA (`trial1.log`), so the alert is about the ORA-01000 ceiling, not about memory.

Memory series of the same group without an alert in the lab, read on the dashboard: `oracledb.pga.allocated` against `oracledb.pga.limit` (`OraclePGANearLimit`, unit tests only), `oracledb.pga.over_allocation.count` (`OraclePGAOverAllocation`, unit tests only), the PGA of the user sessions and the limit in force per container, the free memory and size of each SGA pool, SGA resize operations and the hard parse rate. The pack README has the table of what covers what and why a rule was not written for each of the rest.

Seen in the lab:

- oracle: `open-cursors-exhausted` (suite `oracle-20261210T041516Z-84a6604`: alert 357.4 s after the start, resolved 97.3 s after the revert started; figures below from the trial run 2026-12-10 from a worktree): one bequeath sysdba session of `PDB19` opened 284 `DBMS_SQL` cursors (95 percent of `open_cursors` 300, asked for; 284 read by the database and by the receiver) and held them with 45 s `dbms_session.sleep` calls (`LAST_CALL_ET` 4 s at the alert, PGA 3.4 MB); `oracledb.session.cursor.open.max` of `PDB19` read 284 against a limit of 300, the other containers at most 0.0067 of theirs, the instance-wide `opened cursors current` went from 118 to 402 and the PGA allocated from 682 to 675 MB with the over allocation count unchanged at 22. The alert was delivered 362.8 s after the start (the 5 minute hold plus about a minute for the first sample, the evaluation and the group wait), no other alert fired, and it resolved 116.0 s after the revert started (the unit stopped, the session ended, the gauge read 0 afterwards). Nothing was created in the database, so there is nothing to drop; the pair was healthy and the lags 0 before, during and after (`trial1.log`, `new-rows.jsonl`).

## OracleParallelDowngradedToSerial

In every 5 minute window for 10 minutes, more than 5 executions (unless the lab sets `obenhub.oracledb.parallel_serial_downgrade.limit`) were requested in parallel and ran serial: the increase of `oracledb.parallel_operations_downgraded_to_serial`, the receiver's reading of the `V$SYSSTAT` statistic `Parallel operations downgraded to serial`, summed over the containers. The statistic is "Number of times parallel execution was requested but execution was serial because of insufficient parallel execution servers" ([Statistics Descriptions](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/statistics-descriptions-2.html), 19c Database Reference, read 2026-12-10 as page text); the four partial downgrades (1 to 25, 25 to 50, 50 to 75, 75 to 99 percent) have the same cause and are on the dashboard only (panel 45), because a statement that got most of its servers is a graceful degradation. [V$PX_PROCESS_SYSSTAT](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/V-PX_PROCESS_SYSSTAT.html) says that when `Servers HWM` equals `PARALLEL_MAX_SERVERS` and "Parallel operations downgraded to serial" is large, raising the parameter can raise throughput; it gives no figure, so the limit of 5 and the 10 minute hold are project choices (assumption). The receiver at contrib v0.166.0 has the metric (off by default, enabled in the pack's `otelcol.yaml`), so there is no custom SQL (ADR 0003).

Measured on the lab (2026-12-10, `obenhub-runs/t2g9/m1.log`, `m2.log`, `m11-after.log`, `m12-a1.log`): `V$CON_SYSSTAT` has the statistic per container, and the root's counter also moved while a `PDB19` session ran parallel statements (+4 for two statements, 535 against 288 of `PDB19` in the scenario's window; cause not established, unverified), so the alert's number is the instance total, larger than the container that runs the statements. In `increase()` a series that first appears counts from 0, so a Collector restart with a non-zero counter makes the increase true for up to 5 minutes; the 10 minute hold keeps that from firing.

Look first: which statements are parallel, how many servers exist and are busy, and what the parameters say.

```sql
SELECT statistic, value FROM v$px_process_sysstat WHERE statistic IN ('Servers In Use', 'Servers Available', 'Servers Highwater');
SELECT name, value FROM v$parameter WHERE name IN ('parallel_max_servers', 'parallel_degree_policy', 'parallel_servers_target');
SELECT s.con_id, s.sid, s.username, s.sql_id, ps.req_degree, ps.degree
FROM v$px_session ps JOIN v$session s ON s.sid = ps.qcsid AND ps.sid = ps.qcsid;
```

(Columns: 19c Database Reference, [V$PX_PROCESS_SYSSTAT](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/V-PX_PROCESS_SYSSTAT.html), [V$PX_SESSION](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/V-PX_SESSION.html), [PARALLEL_MAX_SERVERS](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/PARALLEL_MAX_SERVERS.html) ("Modifiable in a PDB: Yes") and [PARALLEL_DEGREE_POLICY](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/PARALLEL_DEGREE_POLICY.html), read 2026-12-10 as page text. The first two statements were run read-only on the lab's CDB19, `m1.log` and `m2.log`; the third was not run.) `Servers Available` is the started servers that are idle (in the lab 80 after the scenario's servers finished, with `Servers In Use` 0, `m6-probe.log`), so `Servers Available` at 0 and `Servers Highwater` equal to `parallel_max_servers` while the alert fires is the shortage; with `parallel_degree_policy` AUTO statements are queued instead of downgraded, so the alert is for MANUAL and LIMITED.

The fix is the owner's: fewer concurrent parallel statements, a lower requested degree, or a higher `parallel_max_servers` (modifiable with `ALTER SYSTEM`, and in a PDB). Each server is a process with its own PGA (`m3.log`: the 8 idle servers of the lab held 1.4 to 13.8 MB of allocated PGA each, of which 1.1 to 2.4 MB used; `fixB1-mem.log`: starting 72 more raised the servers' allocated PGA from 43 to 162 MB in total and the host's `MemAvailable` fell by 361 MB), so raising it is a memory decision.

Do not: raise `parallel_max_servers` during an incident without the owner, and do not read the alert as a fault of the statements: the first thing to learn is who asked for the degree.

Seen in the lab:

- oracle: `parallel-downgrade` (suite `oracle-20261210T191557Z-67b8016`: alert 695.5 s after the start, resolved 354.5 s after the revert started; figures below from the trial run 2026-12-10 from a worktree): in `PDB19` the schema-only user `LAB_PAR_OWNER` with a table of 1000 rows and a function that sleeps; one bequeath sysdba session ran `/*+ parallel(t 80) */` statements (80 is `parallel_max_servers`, read, never changed) that each held all 80 servers for about 7 s (80 of 80 `IN USE` at the alert, 0 of 80 after the revert) and two sessions ran `/*+ parallel(t 8) */` queries every 2 s, which got no server and ran serial: `V$CON_SYSSTAT` of `PDB19` went from 1160 to 1810 downgrades to serial at the alert, the receiver's 5 minute increase read 288 for `PDB19` and 535 for the other containers (the root). The alert was delivered 678.3 s after the start (the 10 minute hold plus about a minute for the first true evaluation) and resolved 384.6 s after the revert started (the 5 minute window plus the group wait); no other alert fired (the instance's retries stood at 166 throughout), and the lags were 0 before, during and after (`trial3.log`, `new-rows.jsonl`). The user was dropped; the 80 idle servers fell to the 10 of a quiet instance between 4 and 5.5 minutes after the last parallel statement ended (a later manual run with a poll every minute: 80 at 12:43:50, 10 at 12:44:50, the statement ended about 12:39:25, `fixB2-px-shrink.log`; `m13-after.log` read 0 in use of 10 after the trial; the idle time is the instance's own and was not looked up, unverified). Two earlier runs were not the evidence: the first (`trial1.log`) was started while a Collector restart and a manual test still kept the 5 minute increase true, which shortened the hold, and its assertion that the other containers stay at 0 was wrong; the second (`trial2.log`) was cut at 10:43:14 by the core's default detection timeout (600 s) while the alert was still pending; the ALERTS series shows it pending from 10:33:30 and firing from 10:43:30, 16 s later (`fixB4-alerts-trial2.log`).

## OracleSchedulerJobFailed

A Scheduler job of an application owner had a run that failed in the last hour, and the series stayed for 10 minutes: `oracledb.scheduler.job.failed_runs` is the number of rows of `CDB_SCHEDULER_JOB_RUN_DETAILS` with `STATUS` `FAILED` and `LOG_DATE` in the last hour, per container, owner and job, read every 5 minutes (`queries-slow.yaml`; the `CDB_` form of [DBA_SCHEDULER_JOB_RUN_DETAILS](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/ALL_SCHEDULER_JOB_RUN_DETAILS.html), 19c Database Reference, whose page says the `DBA_` view has the columns of the `ALL_` view). Oracle-maintained owners (the automatic maintenance tasks and the jobs Oracle installs) are left out with `CDB_USERS.ORACLE_MAINTAINED`, at most the 20 most recent jobs per container have a series, and a `STOPPED` run is not counted: [ALL_SCHEDULER_JOB_LOG](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/ALL_SCHEDULER_JOB_LOG.html) lists `SUCCEEDED`, `FAILED` and `STOPPED` as the values for a run, and the Administrator's Guide (19c, "Monitoring Job State with Events Raised by the Scheduler") raises `job_stopped` for "a call to STOP_JOB", an act of a person or program. The alert resolves when the last failed run is older than an hour (plus the staleness of the series), not when the job succeeds again. A job whose `LOGGING_LEVEL` is `OFF` may write no run details (unverified), and then this alert cannot see it.

Look first: which runs failed and with what error.

```sql
SELECT log_id, log_date, owner, job_name, status, error#, additional_info, errors
FROM dba_scheduler_job_run_details
WHERE status = 'FAILED' AND log_date > SYSTIMESTAMP - INTERVAL '1' DAY
ORDER BY log_id DESC;
SELECT owner, job_name, state, enabled, failure_count, max_failures, retry_count, next_run_date FROM dba_scheduler_jobs WHERE owner = :owner AND job_name = :job_name;
```

(Columns of [ALL_SCHEDULER_JOB_RUN_DETAILS](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/ALL_SCHEDULER_JOB_RUN_DETAILS.html) and [ALL_SCHEDULER_JOBS](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/ALL_SCHEDULER_JOBS.html), read as `DBA_` views in the container of the job: connect to the PDB, or add `CON_ID` through the `CDB_` views from the root.) `ERROR#` and `ERRORS` hold what the job raised; the owner of the job fixes the action, not the DBA. A job that keeps failing goes `BROKEN` after `max_failures` (OracleSchedulerJobBroken); a job created with the default `auto_drop` TRUE is dropped instead once the Scheduler disables it (`auto_drop` TRUE "causes a job to be automatically dropped after it has completed or has been automatically disabled", and "A job is disabled when it has failed `max_failures` times", 19c PL/SQL Packages and Types Reference, DBMS_SCHEDULER, CREATE_JOB), and then only this alert and the run details remain (on 19.33 a job with the default `auto_drop` TRUE and `max_failures` 2 was still listed as `BROKEN` 55 s after it broke, read once in the lab on 2026-12-12; whether it is dropped later was not watched, unverified).

Do not: re-run the job from the alert without reading the error, and do not drop a failed job that the application expects.

Seen in the lab:

- oracle: `scheduler-job-failing` (trial 2026-12-12 on CDB19 19.33, rules and Collector configuration deployed from a worktree; the first of two trials failed only on a missing helper function of the scenario script, its alerts were right): in `PDB19` the schema-only user `LAB_SCHED_OWNER` (`CREATE JOB` only) owned `LAB_SCHED_FAIL` (raises ORA-20001 every minute, `max_failures` 3) and `LAB_SCHED_LONG` (sleeps 2400 s, `max_run_duration` 60 s). `LAB_SCHED_FAIL` failed three times in 125 s. The alert was delivered 695 s after the start in the second trial (the first trial: all three alerts together after 902.9 s) and resolved 594.2 s after the revert started (first trial 611.2 s). `failed_runs` peaked at 6: the three failed runs of the first trial, same owner and job names, were still in the run details of the last hour (the dropped user's runs stay in the log), so the pre-flight now refuses a second run within an hour of the last one.

## OracleSchedulerJobBroken

A job of an application owner is `BROKEN`: `oracledb.scheduler.job.broken` is 1 for a row of `CDB_SCHEDULER_JOBS` whose `STATE` is `BROKEN`, or whose `FAILURE_COUNT` has reached a non-zero `MAX_FAILURES` ([ALL_SCHEDULER_JOBS](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/ALL_SCHEDULER_JOBS.html): `STATE` lists `BROKEN`, `MAX_FAILURES` is the "number of times the job will be allowed to fail before being marked broken"), for 10 minutes. The Scheduler has disabled the job ("The job has been disabled and has changed to the BROKEN state because it exceeded the number of failures defined by the max_failures job attribute", Administrator's Guide, `job_broken`): it does not run again until it is enabled. In the lab `STATE` read `BROKEN`, `ENABLED` FALSE, `FAILURE_COUNT` 3 and `RUN_COUNT` 3 together after the third failure; whether `FAILURE_COUNT` at `MAX_FAILURES` ever shows another `STATE` was not seen (unverified); the condition is there for it. A job disabled by hand is not counted while its `FAILURE_COUNT` is below a non-zero `MAX_FAILURES`; one disabled by hand at or over the limit is counted by the second condition (not tried, unverified).

Look first: the failed runs and the state of the job (the queries of OracleSchedulerJobFailed), then fix the cause. After the fix:

```sql
EXEC DBMS_SCHEDULER.ENABLE(:owner || '.' || :job_name);
```

(The failure count is reset by the Scheduler when the job is enabled again or runs successfully: not checked in the lab, unverified.)

Do not: raise `max_failures` or set it to 0 to silence the alert; a job that fails forever and retries is worse than a broken one.

Seen in the lab:

- oracle: `scheduler-job-failing` (trial 2026-12-12 on CDB19 19.33, rules and Collector configuration deployed from a worktree; the first of two trials failed only on a missing helper function of the scenario script, its alerts were right): in `PDB19` the schema-only user `LAB_SCHED_OWNER` (`CREATE JOB` only) owned `LAB_SCHED_FAIL` (raises ORA-20001 every minute, `max_failures` 3) and `LAB_SCHED_LONG` (sleeps 2400 s, `max_run_duration` 60 s). `LAB_SCHED_FAIL` read `STATE` `BROKEN`, `ENABLED` FALSE, `FAILURE_COUNT` 3, `MAX_FAILURES` 3 and `RUN_COUNT` 3 after its third failure (125 s). The alert was delivered 995 s after the start in the second trial (902.9 s in the first), 5 minutes after `OracleSchedulerJobFailed` of the same run, resolved 594.2 s after the revert started.

## OracleSchedulerJobRunningLong

A job of an application owner has run longer than its own `MAX_RUN_DURATION`, or, when it has none, longer than 4 hours (unless the lab sets `obenhub.oracledb.scheduler_job_run.limit`, seconds), for 10 minutes: `oracledb.scheduler.job.elapsed` is `ELAPSED_TIME` of [DBA_SCHEDULER_RUNNING_JOBS](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/ALL_SCHEDULER_RUNNING_JOBS.html) in seconds ("Elapsed time since the Scheduler job was started") and `oracledb.scheduler.job.max_run_duration` the job's `MAX_RUN_DURATION` ([ALL_SCHEDULER_JOBS](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/ALL_SCHEDULER_JOBS.html)), 0 when it has none. The Scheduler does not stop the job at that time: it raises the `job_over_max_dur` event, which "is always enabled" (Administrator's Guide), so the alert is the only sign. A job has a series only while it runs and has reached its own maximum, or 900 s when it has none (a floor of the query, three collections), and a job that started and ended between two collections is never seen. The 4 hour default is a project choice (assumption, no Oracle figure).

Look first: what the session of the job waits for, then decide whether to wait or to stop it.

```sql
SELECT r.owner, r.job_name, r.session_id, r.elapsed_time, r.cpu_used, j.max_run_duration
FROM dba_scheduler_running_jobs r JOIN dba_scheduler_jobs j ON j.owner = r.owner AND j.job_name = r.job_name;
SELECT sid, serial#, status, event, wait_class, sql_id, last_call_et FROM v$session WHERE sid = :session_id;
```

(Columns: [ALL_SCHEDULER_RUNNING_JOBS](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/ALL_SCHEDULER_RUNNING_JOBS.html), [V$SESSION](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/V-SESSION.html). A job that only sleeps does not fire `OracleLongActiveCall`: its session shows `USERNAME` SYS, the owner only in `SCHEMANAME`, and the wait class Idle (`PL/SQL lock timer`), which that query leaves out; a job that works instead of sleeping was not tried, unverified.) `DBMS_SCHEDULER.STOP_JOB` ends the run; the run is logged `STOPPED`, which OracleSchedulerJobFailed does not count. In the lab `STOP_JOB(..., TRUE)` on a job that sleeps (`DBMS_SESSION.SLEEP`) left the job slave's session in `V$SESSION` (the run was `STOPPED` and the job no longer in `DBA_SCHEDULER_RUNNING_JOBS` after 15 s, the session was still there and blocked `DROP USER` with ORA-01940): `ALTER SYSTEM KILL SESSION` ended it (one job, 2026-12-12; a job that works was not tried).

Do not: stop a job that is deliberately long (a nightly batch) without its owner; set `MAX_RUN_DURATION` on such a job so that the alert measures what the owner expects.

Seen in the lab:

- oracle: `scheduler-job-failing` (trial 2026-12-12 on CDB19 19.33, rules and Collector configuration deployed from a worktree; the first of two trials failed only on a missing helper function of the scenario script, its alerts were right): in `PDB19` the schema-only user `LAB_SCHED_OWNER` (`CREATE JOB` only) owned `LAB_SCHED_FAIL` (raises ORA-20001 every minute, `max_failures` 3) and `LAB_SCHED_LONG` (sleeps 2400 s, `max_run_duration` 60 s). `LAB_SCHED_LONG` was not stopped at 60 s: `oracledb.scheduler.job.elapsed` peaked at 943 s with `max_run_duration` 60. The alert was delivered 995 s after the start in the second trial (902.9 s in the first) and resolved 594.2 s after the revert started (first trial: 596 s for this alert, 611.2 s for the last of the three). No `OracleLongActiveCall` fired, no series of another owner appeared, the Collector log had no error-level line, lag stayed 0 (logs `obenhub-runs/t3g1/trial1.log` and `trial2.log`).

## OracleUnusableIndex

An index of an application owner, or a partition or subpartition of one, has `STATUS` `UNUSABLE` and has had it for 10 minutes: `oracledb.index.unusable.count` is the number of unusable entries of one index (the index itself in `CDB_INDEXES`, each unusable partition in `CDB_IND_PARTITIONS`, each unusable subpartition in `CDB_IND_SUBPARTITIONS`), per container, owner and index, read every 5 minutes (`queries-slow.yaml`; the `CDB_` forms of [DBA_INDEXES](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/DBA_INDEXES.html), [DBA_IND_PARTITIONS](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/DBA_IND_PARTITIONS.html) and [DBA_IND_SUBPARTITIONS](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/DBA_IND_SUBPARTITIONS.html), 19c Database Reference, whose pages say their columns are those of the `ALL_` views). Oracle-maintained owners are left out with `CDB_USERS.ORACLE_MAINTAINED`, at most 20 indexes per container have a series (ordered by owner and index name), and the alert is per primary database: the mounted standby cannot read the `CDB_` views (ORA-01219) and no receiver reads it.

What it costs, measured on 19c in the lab (`skip_unusable_indexes` TRUE, the default): a query that could use an unusable non-unique index runs with a full table scan and raises no error, so the only sign is time (the plan went from `INDEX RANGE SCAN` to `TABLE ACCESS FULL`); an `INSERT` and a `DELETE` on a table whose unique (primary key) index is unusable fail with ORA-01502, and an `UPDATE` of a column that is in no index did not (`m2.log`). A unique index that is unusable therefore stops the application's writes, a non-unique one slows its reads.

Look first: which indexes, and why.

```sql
SELECT owner, index_name, table_name, status, partitioned FROM dba_indexes WHERE status = 'UNUSABLE' AND owner NOT IN (SELECT username FROM dba_users WHERE oracle_maintained = 'Y');
SELECT index_owner, index_name, partition_name, status FROM dba_ind_partitions WHERE status = 'UNUSABLE';
SELECT index_owner, index_name, subpartition_name, status FROM dba_ind_subpartitions WHERE status = 'UNUSABLE';
SELECT name, value FROM v$parameter WHERE name = 'skip_unusable_indexes';
```

(Read in the container of the index: connect to the PDB, or add `CON_ID` through the `CDB_` views from the root. A partitioned index has `STATUS` `N/A` in `DBA_INDEXES`; its state is in the two partition views.) The cause in the lab was `ALTER TABLE ... MOVE` without `UPDATE INDEXES`, which made the primary key index and a non-unique one unusable together (`m2.log`); a partition operation without `UPDATE INDEXES` or a failed rebuild are other possible causes that the lab did not try (unverified). After the cause is clear:

```sql
ALTER INDEX owner.index_name REBUILD;
ALTER INDEX owner.index_name REBUILD PARTITION partition_name;
ALTER INDEX owner.index_name REBUILD SUBPARTITION subpartition_name;
```

(Each form made the lab's index, partition or subpartition usable again, `m7.log`; `REBUILD ONLINE` was used for the non-unique index. The next collection no longer has the series, the alert resolves after the 10 minute window.) Do not set `skip_unusable_indexes` to FALSE to find the queries that need the index: it turns every such query into an error.

Do not: rebuild a large index in the business day without a plan (an offline rebuild blocks writes to the table, unverified here); a bulk load that sets indexes unusable on purpose is an exception the alert cannot know, so rebuild straight after it.

Seen in the lab:

- oracle: `invalid-objects-unusable-index` (trial 2026-12-13 on CDB19 19.33, rules and Collector configuration deployed from a worktree, suite mode (a smoke run, `suite` null in its row; in suite `oracle-20261213T070318Z-de057d4` the alert was delivered 851.0 s after the start and resolved 596.6 s after the revert started): in `PDB19` the schema-only user `LAB_INV_OWNER` owned `ITEMS` (5000 rows) with the primary key index `ITEMS_PK` and the non-unique `ITEMS_CODE_IX`; `ALTER TABLE ITEMS MOVE` without `UPDATE INDEXES` made both `UNUSABLE` (3.9 s inject) and an `INSERT` then failed with ORA-01502. The alert was delivered 775.4 s after the start (one alert per index; the 5 minute receiver and the 10 minute hold) and resolved 595.8 s after the revert started; `oracledb.index.unusable.count` peaked at 1 for each index, no series of another owner appeared, the Collector log had no error-level line, lag stayed 0 (`trial1.log`).)

## OracleInvalidObjects

An application owner has objects with `STATUS` `INVALID` that were not recompiled for an hour (info): `oracledb.object.invalid.count` is the number of such objects per container, owner and object type (`PROCEDURE`, `VIEW`, `PACKAGE BODY` and so on), read every 5 minutes from `CDB_INVALID_OBJECTS` (`queries-slow.yaml`; [DBA_INVALID_OBJECTS](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/DBA_INVALID_OBJECTS.html), 19c Database Reference: it "describes all invalid objects in the database" and leaves out old versions of object types), the rule sums the types of one owner. `CDB_OBJECTS` with `STATUS = 'INVALID'` was the alternative; on the lab's data the two cost the same, and the invalid-objects view is the one that is defined for this purpose (`p1d-cost-populated.log`). Oracle-maintained owners are left out by the owner, not by the `ORACLE_MAINTAINED` column of the object: objects that someone created in `SYS` or `AUDSYS` carry `N` (713 and 31 in the lab, `p1f.log`) and would otherwise be counted. A series is one owner and one type, never one object, so the alert names the owner, and the dashboard the type; the objects are in the query below.

Severity is info, the lowest tier, on purpose: Oracle recompiles an invalid object the next time it is used, so an invalid object is not by itself a fault. In the lab, a procedure and a view whose column was dropped turned `INVALID` at once and stayed so after a call and a select had failed (ORA-06550 with PLS-00905 and ORA-04063, `m2.log`); after the column was added again the procedure stayed `INVALID` until it was compiled, and the view until it was selected (`m7.log`). A lasting invalid object is therefore a compile error or a missing dependency, which a person has to fix; the hour is a project choice (assumption: a deployment recompiles its objects well within an hour).

Look first: which objects and what the compiler says.

```sql
SELECT owner, object_name, object_type, status, last_ddl_time FROM dba_invalid_objects WHERE owner NOT IN (SELECT username FROM dba_users WHERE oracle_maintained = 'Y') ORDER BY owner, object_type, object_name;
SELECT owner, name, type, line, text FROM dba_errors WHERE owner = :owner AND name = :object_name ORDER BY sequence;
```

(Read in the container of the object: connect to the PDB, or add `CON_ID` through the `CDB_` views from the root. `DBA_ERRORS` holds the compile error of the last compilation: `ORA-00904: "EXTRA": invalid identifier` for the lab objects.) After the cause is fixed, compile the object (`ALTER PROCEDURE owner.name COMPILE`, `ALTER VIEW owner.name COMPILE`, `ALTER PACKAGE owner.name COMPILE BODY`) or let `UTL_RECOMP` do the schema; the lab's procedure was `VALID` after `ALTER PROCEDURE ... COMPILE` (`m7.log`).

Do not: grant or create objects to make an error go away without reading `DBA_ERRORS`, and do not treat an invalid object that nobody uses as an incident: drop it with its owner's agreement.

Seen in the lab:

- oracle: `invalid-objects-unusable-index` (trial 2026-12-13 on CDB19 19.33, same run as above: after `ALTER TABLE ITEMS DROP COLUMN EXTRA` the procedure `ITEMS_EXTRA_SUM` and the view `ITEMS_V` of `LAB_INV_OWNER` were `INVALID`, and still `INVALID` after a call (ORA-06550, PLS-00905) and a select (ORA-04063); `DBA_ERRORS` read `ORA-00904: "EXTRA": invalid identifier`. `oracledb.object.invalid.count` was 1 for `PROCEDURE` and 1 for `VIEW`, and the rule had the owner pending in the first trial (suite mode does not wait for the hour hold). In the second trial (`INVALID_FIRE=1`, which waits for the hour) `OracleInvalidObjects` was delivered 3755.6 s after the start (`OracleUnusableIndex` 756 s after the start in the same run) and resolved 611.0 s after the revert started; no other alert fired, the Collector log had no error-level line and lag stayed 0 (`trial2.log`).)

## OracleGuaranteedRestorePointOld

The oldest guaranteed restore point of a container is older than 86400 seconds (warning, 10 minute hold; `obenhub.oracledb.restore_point_age.limit` overrides the threshold, and the 120 seconds the lab uses is recorded only in the lab's `lab/oracle/mon/vmalert/inventory.yml`, not in the pack): `oracledb.restore_point.guaranteed.oldest_age` is the age in seconds of the oldest `V$RESTORE_POINT` row with `GUARANTEE_FLASHBACK_DATABASE` `YES` per database and container (`CDB` is a restore point of the whole CDB, `CON_ID` 0), read every 15 seconds on both databases (`queries.yaml`; the series is absent when there is none). The restore point keeps the flashback logs it needs: "Files in the fast recovery area are not eligible for deletion or reuse if they are required to satisfy a guaranteed restore point", and when nothing can be deleted "the database performs as if it has encountered a disk full condition" (19c Backup and Recovery User's Guide, "Using Flashback Database and Restore Points"). The space it ties up is `oracledb.restore_point.guaranteed.storage` (the sum of `STORAGE_SIZE`) against `oracledb.recovery_area.limit` (dashboard panels; no alert of its own, `OracleRecoveryAreaFull` compares the use with the limit and `OracleArchiverStuck` reports the stalled archiver after the fact).

What the lab measured (19.33, `FLASHBACK_ON` YES, 20 GB recovery area; `m1b.log` to `m2.log` and the trials of obenhub-runs/t3g4): `STORAGE_SIZE` was 200 MB at the creation, before any change, and 400 MB after a 50 MB table was updated, in steps of one 200 MB flashback log; the recovery area use rose by about 390 MB in a run. Oracle attributed the figure to one of two restore points, so only the sum means something. A restore point created on the primary appears on the standby within seconds as `NAME_PRIMARY`, a normal one (`GUARANTEE_FLASHBACK_DATABASE` NO, storage 0, Data Guard Concepts 10.7), which this signal does not count. After `DROP RESTORE POINT` the flashback log files and the recovery area use did not fall within 5 minutes in the trial (8 files and 13217 MB before and after); the logs stay until they age out of `DB_FLASHBACK_RETENTION_TARGET` (here 1440 minutes; inferred, not measured to the end). A guaranteed restore point without `FLASHBACK_ON` was not measured (the lab has it on); the guide says its logging starts at the first change of a block after the creation.

Look first: which restore points, how old, how much space.

```sql
SELECT con_id, name, guarantee_flashback_database, time, ROUND(storage_size / 1048576) AS mb, replicated FROM v$restore_point ORDER BY time;
SELECT ROUND(space_limit / 1048576) AS limit_mb, ROUND(space_used / 1048576) AS used_mb, ROUND(space_reclaimable / 1048576) AS reclaimable_mb FROM v$recovery_file_dest;
SELECT file_type, percent_space_used, percent_space_reclaimable FROM v$recovery_area_usage;
```

(Read from the root; a PDB restore point has its PDB's `CON_ID`. On a standby read the same view: a restore point there that is not `REPLICATED` was created on the standby, for example by a test; a snapshot standby is converted back with Flashback Database, and that it holds a guaranteed restore point of its own is from memory, unverified.) If the upgrade or test it protected is done, drop it as a user with `SYSDG`, `SYSBACKUP` or `SYSDBA` (a guaranteed CDB restore point needs one of them granted commonly, SQL Language Reference, DROP RESTORE POINT):

```sql
DROP RESTORE POINT restore_point_name;
```

Do not: drop one that a running upgrade, a patch window or a test still relies on (a flashback to it is then no longer possible), and do not raise the recovery area size to make the alert quiet: the logs grow with every changed block until the restore point is dropped.

Seen in the lab:

- oracle: `guaranteed-restore-point` (trial 2 on 2026-12-14 on CDB19 19.33, rules and Collector configuration deployed from a worktree, suite mode, a smoke run: `suite` is null in its row; the alert was not waited for, `GRP_FIRE=1` does that and was not run): a restore point `LAB_GRP_<time>` created in the root with a 50 MB table of the schema-only user `LAB_GRP_OWNER` in `PDB19` updated after it; the three series (container `CDB`, count 1, storage 419430400 bytes) were read back 52.5 s after the start, the age grew from 14 to 44 s in 30 s, `OracleGuaranteedRestorePointOld` was pending exactly once at the lab limit of 120 s and never firing, the standby had only the replicated normal restore point and no series, the lag stayed 0 s, and the pending state ended 103 s after the restore point was dropped. Trial 1 of the same day failed in the revert on a check of the flashback log count that the first version of the scenario had (`trial1.log`); the check was removed. `stby_rp` (the scenario's read of the standby's restore points) was changed after both trials, because under `pipefail` it returned an empty string for no rows (tested with a stub, not live), and the net timer's exit-code form and the pre-flight validation of the recovery area figures were written after them too, so suite `oracle-20261214T211412Z-2a2f68a` was the first live run of the current script and passed: series read 48.6 s after the start (storage 209715200 bytes, the age grew from 10 to 40 s in 30 s), pending exactly once and never firing, no standby series, lag 0 s, pending state ended 92 s after the drop. Repeated runs: each run leaves about 390 MB of flashback logs that stayed after the drop (inferred to leave with the 24 hour retention target, not measured to the end), and the pre-flight refuses with under 4096 MB free (6873 MB free after trial 2), so about the 7th run within a day refuses itself, fail-closed.

## OracleSessionIdleLong

An application session of a container has been idle for more than 86400 seconds (info, 10 minute hold; `obenhub.oracledb.session_idle.limit` overrides the threshold, and the 60 seconds the lab uses is recorded only in the lab's `lab/oracle/mon/vmalert/inventory.yml`, not in the pack): `oracledb.session.idle.oldest_age` is the longest `V$SESSION.LAST_CALL_ET` of a `TYPE` `USER` session with `STATUS` `INACTIVE` or `SNIPED` per open container (0 when none), and `oracledb.session.idle.count` is how many there are, read every 5 minutes on the primary (`queries-slow.yaml`; [V$SESSION](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/V-SESSION.html): for an inactive session the value is the time since it became inactive). Left out: Oracle-maintained users (`SYS`, `SYSTEM`, `SYSDG`), the Data Guard transport sessions (user `PUBLIC`, which has no `CDB_USERS` row), the project's own `C##OBENHUB_` and `OBENHUB_` users, RMAN and Data Pump. A DBA's own `SYS` or `SYSTEM` session that has been idle for a week is therefore not counted, nor is any session of an account Oracle marks as maintained (whether the public accounts of ORDS or APEX carry that flag was not read: unverified). Parallel execution server sessions are not excluded and were not measured (unverified). The standby is not read: its log transport and recovery sessions show `LAST_CALL_ET` of 65412 seconds and growing in the lab (`p2-standby.log` of obenhub-runs/t3g8), which would read as idle for more than a day; what the primary-only read misses is an idle application session on a read-only open standby (the lab's standby is mounted).

An idle session holds a server process and its PGA. The usual cause is a client or connection pool that never closes what it opens; the sessions then pile up until `OracleResourceLimitSaturation` (sessions, processes) fires, and this alert comes days earlier. It is info because one idle session breaks nothing. If the session holds an open transaction (undo, row locks), `OracleLongTransaction` is the alert that matters, and it fires whether or not the session is idle.

Look first: which sessions, whose, and whether they hold a transaction.

```sql
SELECT s.con_id, s.sid, s.serial#, s.username, s.status, s.last_call_et, s.machine, s.program, s.module, s.logon_time, CASE WHEN s.taddr IS NULL THEN 'no' ELSE 'yes' END AS open_txn
FROM v$session s
WHERE s.type = 'USER' AND s.status IN ('INACTIVE', 'SNIPED') AND s.last_call_et > 86400
ORDER BY s.last_call_et DESC;
SELECT profile, resource_name, limit FROM cdb_profiles WHERE resource_name = 'IDLE_TIME' ORDER BY con_id, profile;
SELECT name, value FROM v$parameter WHERE name = 'resource_limit';
```

(Read from the root: every container, `CON_ID` says which. The profile's `IDLE_TIME`, in minutes, ends a session that stays idle past it, but only "the next time" its client makes a call (CREATE PROFILE, 19c SQL Language Reference): until then the session is `SNIPED`, still a process, and still counted here. `RESOURCE_LIMIT` must be `TRUE` for the profile limit to apply (CREATE PROFILE, SQL Language Reference); the lab has it `TRUE` and no application user with an `IDLE_TIME`, `p1-primary.log`.) Close the client or pool first; if the session is abandoned, end it from the root with `ALTER SYSTEM KILL SESSION 'sid,serial#' IMMEDIATE` (`IMMEDIATE` rolls back its transaction, SQL Language Reference, ALTER SYSTEM); a lasting fix is `IDLE_TIME` in the user's profile or a pool that closes idle connections.

Do not: kill a `SYS`, `SYSDG` or `PUBLIC` session you did not identify (the observer and the transport sessions are meant to be idle), or set a short `IDLE_TIME` for a user whose application keeps a connection open between rare jobs on purpose.

Seen in the lab:

- oracle: `idle-session` (two trials on 2026-12-15 from a worktree on CDB19 19.33, Collector and rules deployed from it, logs `trial1.log` and `trial2.log` under `obenhub-runs/t3g8`, not in git; both passed, smoke runs, `suite` null; suite `oracle-20261215T212039Z-2363d47`: series read 204.7 s after the start, pending state ended 287 s after the session was stopped): a login of the lab user `LAB_IDLE8_OWNER` in `PDB19` that runs one statement and stays idle, held through a named pipe. Trial 1 (suite mode): the series was read back 276.3 s after the start (count 1, sampled idle time 241 s, `V$SESSION.LAST_CALL_ET` 275 s at the read), `OracleSessionIdleLong` was pending exactly once at the lab limit of 60 s and not firing, `CDB$ROOT` read 0 and 0, the standby had no series, the series read 0 again 267 s after the stop and the pending state ended 292 s after it. Trial 2 (`IDLE8_FIRE=1`): the series after 213.2 s (idle time 175 s), the alert delivered as firing 832.5 s after the start and as resolved 297.4 s after the revert. Lag 0 0 throughout, no Collector error-level lines.

## OracleFailedLoginsHigh

More than 100 failed logins were recorded in the last 15 minutes in one container (warning, 5 minute hold; `obenhub.oracledb.failed_logins.limit` overrides the threshold, and the 40 the lab uses is recorded only in the lab's `lab/oracle/mon/vmalert/inventory.yml`, not in the pack; 100 is the project's own figure, an assumption: the 19c pages read for this alert give no count, and no benchmark was read). `oracledb.logon.failed.count` is the number of `LOGON` records with a non-zero `RETURN_CODE` in the unified audit trail ([UNIFIED_AUDIT_TRAIL](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/UNIFIED_AUDIT_TRAIL.html), 19c Database Reference) whose `EVENT_TIMESTAMP_UTC` is within 15 minutes of the sample, per open container and class (`bad_credentials` ORA-01017, `locked` ORA-28000, recorded on CDB19 19.33 in a trial of 2026-12-31, `expired` ORA-28001, `other`), read every 5 minutes on the primary (`queries-slow.yaml`, which has the sources and the cost); a container open in `RESTRICTED` mode has no series, which is not the same as no failures. The records come from the predefined policy `ORA_LOGON_FAILURES`, enabled by default in a new 19c database ([Security Guide, "Auditing Activities with the Predefined Unified Audit Policies"](https://docs.oracle.com/en/database/oracle/oracle-database/19/dbseg/auditing-activities-predefined-unified-audit-policies.html)); the project does not enable, change or disable any audit policy (ADR 0010, decision 4). If an administrator disabled the policy there are no records and the series read 0, which looks like "no failed logins": check `SELECT policy_name, failure FROM audit_unified_enabled_policies`.

The count is a sliding window, so one failure shows in three consecutive samples (a burst of failures within seconds is above the limit in three, or in two when a sample falls inside the burst; failures spread over minutes are counted as they stand in the window), and the sum of the classes is what the alert compares. The project's own logins (`C##OBENHUB_*`, `OBENHUB_*`, the Collector's) are not counted, so password guessing against those accounts is not seen by this alert: a Collector that cannot log in is `OracleMonitoringAccountNotOpen` and the collection alerts, and its retries would otherwise fill this count. The lab's own background (`SYS` ORA-01031 from the observer's `dgmgrl`, ORA-01017 with no user name from the pair) peaked, over its whole trail, at 29 in one sliding 15 minutes in `CDB$ROOT` (2026-12-01, while the pair was set up) and at 24 in `fsfo-failover` runs; the lab limit of 40 is above both (`obenhub-runs/t3g7/r1/i1.log`). Difference from `OracleApplicationAccountNotOpen`: that alert reads the state of one account (`LOCKED(TIMED)`, `EXPIRED`) and sees a lockout after two attempts; this one sees volume, including failures that lock nothing (`FAILED_LOGIN_ATTEMPTS UNLIMITED`, unknown user names, many accounts a few times each).

Look first: who, from where, which code. `oracledb.logon.failed.count` has no user, host or program label (ADR 0009); the trail has them.

```sql
SELECT con_id, dbusername, userhost, client_program_name, return_code, COUNT(*) AS n, MIN(event_timestamp_utc) AS first_utc, MAX(event_timestamp_utc) AS last_utc
FROM cdb_unified_audit_trail
WHERE action_name = 'LOGON' AND return_code <> 0
  AND event_timestamp_utc >= SYS_EXTRACT_UTC(SYSTIMESTAMP) - INTERVAL '30' MINUTE
GROUP BY con_id, dbusername, userhost, client_program_name, return_code
ORDER BY n DESC;
SELECT policy_name, enabled_option, entity_name, success, failure FROM audit_unified_enabled_policies;
```

(Read from the root with an account that may read the trail: the Collector's `SYSDG` login can, without any role, because `SYSDG` holds `SELECT ANY DICTIONARY` (`p4-primary-sysdg.log`, `p6-sysdg-privs.log` of obenhub-runs/t3g7); ADR 0010 lists the item as "needs AUDIT_VIEWER"; on this lab it does not, because `SYSDG` reads the trail through `SELECT ANY DICTIONARY` (measured: no role in `SESSION_ROLES`, 47328 rows read). A monitoring user that connects without `SYSDG` needs a grant: `deploy/oracle/monitoring-user.sql` gives `C##OBENHUB_MON` `SELECT` on `AUDSYS.CDB_UNIFIED_AUDIT_TRAIL` only, not the role `AUDIT_VIEWER` (which also gives `EXECUTE` on `DBMS_AUDIT_UTIL`, Security Guide, ref/dbseg_audsys.txt lines 140 to 144); the failed-logins query ran with that one grant on the Free 26ai image of `deploy/test/oracle-test.sh` (2026-12-19; on 19c not tested), and the grant exposes every audit record, SQL text and bind values included. The mounted standby cannot be read, ORA-01219, and failed logins against a standby that is not writable go to operating system files, so the primary-only collection does not see them.) A single user name with ORA-01017 from one client is a wrong or stale password (an application, a script, a monitoring agent: fix the secret); many user names or hosts is guessing, so block the source at the listener or network and look at what the successful logins of the same host did; an empty `DBUSERNAME` is a login whose name was never given or recognised, check the program and host. ORA-28001 is an expired password: reset it. ORA-28000 is a locked account: `OracleLockedAccountLogins` names it when it is tried more than 10 times in 15 minutes, `OracleApplicationAccountNotOpen` when the lock is new or timed. The audit records are not purged by this project: `DBMS_AUDIT_MGMT.CLEAN_AUDIT_TRAIL` is the owner's decision, and a purge that empties the trail inside the window hides failures.

Do not: raise `FAILED_LOGIN_ATTEMPTS` or set it `UNLIMITED` to make a lock go away, or enable more audit policies on the strength of this alert (a policy change is a separate decision).

Seen in the lab:

- oracle: `failed-logins` (trials on 2026-12-16 from a worktree on CDB19 19.33, Collector and rules deployed from it, logs `trial2.log`, `trial2-attempt1.log` and `p3/trial.log` under `obenhub-runs/t3g7`, not in git; smoke runs, `suite` null; suite `oracle-20261216T163536Z-1bfb12e`: 15 failures read 228.8 s after the start, alert not pending): a lab user `LAB_FL7_USER` in `PDB19` on a profile with `FAILED_LOGIN_ATTEMPTS UNLIMITED`, wrong-password logins from the observer VM through the listener. Suite mode, run on the final script (15 logins in 16 s): 15 rows with `RETURN_CODE` 1017 in the trail 17 s after the first login (0.44 s after the last in a separate 3-login read), the account stayed `OPEN`, the next sample, taken about 235 s after the last login (09:39:47, the 5 minute interval; read back at 09:40:24), read `bad_credentials` 15 for `PDB19` and 0 for the other classes, `CDB$ROOT` 0, the standby no series, `OracleFailedLoginsHigh` not pending at the lab limit of 40. The `FL7_FIRE=1` trial (50 logins in 54 s; run before the audit fixes to the script, not repeated on the final one): the first sample that read 50 (08:29:25, 59 s after the last login) was seen 147 s after the scenario's start, the alert was delivered as firing 461.4 s after the start and as resolved 596.3 s after the revert, when the failures had left the 15 minute window (sample 08:44, resolved 08:45); afterwards the series read 0 for both containers, only `Watchdog` was active, and the user and profile were gone, but the 115 audit rows of the user stay in the trail. Attempt 1 of trial 2 failed in the scenario's own check (it counted the rows of trial 1 too: the same user name, a 2 hour look-back; fixed), and its 50 failures, with no scenario running, still produced the alert: firing 5 minutes after the first sample that read 50.

## Stale optimizer statistics

The alert `OracleStaleStatistics` (reference entry: [oracledb-dg-pack-alerts](../reference/oracledb-dg-pack-alerts.md#oraclestalestatistics); no scenario waits for it, so this section is not its `runbook_url`) fires when an application owner has tables whose optimizer statistics are stale and have been for 26 hours (info): `oracledb.table.stats_stale.count` is the number of such tables per container and owner, read every 5 minutes from `CDB_TAB_STATISTICS` (`queries-slow.yaml`; [DBA_TAB_STATISTICS](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/DBA_TAB_STATISTICS.html), 19c Database Reference, whose columns are those of ALL_TAB_STATISTICS). Oracle-maintained owners are left out with `CDB_USERS.ORACLE_MAINTAINED`. A table counts once even if several of its partitions are stale: the view has a row per table, partition and subpartition, and in the lab a partition was stale while the table row was not (2100 distinct rows of 9000 updated, all in one partition of 3000, 70 percent of it: partition `YES`, table `NO`, `m1.log`), so the query counts a table stale when any of its rows is. The alert is per primary database: the mounted standby cannot read the `CDB_` views and no receiver reads it.

Stale means more than `STALE_PERCENT` of the rows changed since the last gather: the default is 10 (SQL Tuning Guide, "Gathering Optimizer Statistics", and `DBMS_STATS.GET_PREFS` in the lab), and in the lab 499 and 500 updated rows of 5000 were `NO` and 501 was `YES` (`m1.log`). No flush is needed in 19c: the SQL Tuning Guide says that since 12.2 the views are obtained from disk and memory, and the lab read `STALE_STATS` `YES` before any call of `DBMS_STATS.FLUSH_DATABASE_MONITORING_INFO` (`m1.log`). A table is stale between two runs of the automatic statistics job (the lab: a job in each maintenance window, weeknights 22:00 for 4 hours and weekends 06:00 for 20 hours in the Scheduler's time zone PST8PDT, which is 06:00 and 14:00 UTC, about one job every 4 hours inside the long window, `p2.log`, `p3.log`, `p4.log`), so the alert holds 26 hours: a table that is still stale after a day has been through a job and is outside it. The hold is a project choice (assumption). It is per owner, not per table: an owner with several busy tables that go stale in turn (volatile tables go stale quickly, SQL Tuning Guide) can stay above 0 for 26 hours while the job keeps gathering them; compare the tables in the first query below and the operations in `DBA_OPTSTAT_OPERATIONS` over time before concluding that the job fails. vmalert in the lab has no `-remoteRead.url`, so a restart of vmalert starts the 26 hours again (inferred from the flags in `lab/mon/compose.base.yaml`, unverified).

Two more series are on the dashboard and have no alert: `oracledb.table.stats_missing.count` (tables with `LAST_ANALYZED` NULL, a new or empty table has none until the first gather, a global temporary table that was never gathered has none: a new one was measured with `LAST_ANALYZED` NULL, `m2.log`; whether gathered statistics on it count was not tested) and `oracledb.table.stats_locked_stale.count` (stale and `STATTYPE_LOCKED` set). A locked stale table is the case the job will not fix: `DBMS_STATS` says procedures that work on many objects skip a locked one and a single-table gather raises an error (`LOCK_SCHEMA_STATS`, 19c PL/SQL Packages and Types Reference); in the lab a schema-wide gather with `GATHER AUTO` left a locked stale table alone and gathered the tables without statistics, and `GATHER_TABLE_STATS` on it failed with ORA-20005 (`m1.log`). That the automatic job does the same is inferred, not measured. It has no alert of its own because a lock is a deliberate choice (the SQL Tuning Guide lists locking as a way to keep statistics of a volatile table from changing); a locked stale table is also counted by `oracledb.table.stats_stale.count`, so it fires `OracleStaleStatistics` after the same 26 hours, and the alert is the place to decide whether the lock is still wanted.

Look first: which tables, and why the job did not gather them.

```sql
SELECT owner, table_name, partition_name, object_type, last_analyzed, stale_stats, stattype_locked FROM dba_tab_statistics WHERE stale_stats = 'YES' AND owner NOT IN (SELECT username FROM dba_users WHERE oracle_maintained = 'Y') ORDER BY owner, table_name, partition_position;
SELECT table_owner, table_name, partition_name, inserts, updates, deletes, timestamp FROM dba_tab_modifications WHERE table_owner = :owner;
SELECT client_name, status FROM dba_autotask_client WHERE client_name = 'auto optimizer stats collection';
SELECT job_name, job_status, job_start_time, job_duration FROM dba_autotask_job_history WHERE client_name = 'auto optimizer stats collection' ORDER BY job_start_time DESC FETCH FIRST 10 ROWS ONLY;
SELECT operation, target, status, start_time FROM dba_optstat_operations WHERE target LIKE '%"OWNER"%' ORDER BY start_time DESC FETCH FIRST 20 ROWS ONLY;
SELECT DBMS_STATS.GET_PREFS('STALE_PERCENT', :owner, :table_name) FROM dual;
```

(Read in the container of the table: connect to the PDB, or use the `CDB_` views from the root. `AUTO_TASK_STATUS` `ON` is the 19c high-frequency task, off by default: with it on, stale tables are gathered every 15 minutes and this alert would rarely fire.) A `STATTYPE_LOCKED` value means the lock; `DBMS_STATS.UNLOCK_TABLE_STATS(owner, table)` removes it, and gather afterwards (`DBMS_STATS.GATHER_TABLE_STATS` or `GATHER_SCHEMA_STATS` with `OPTIONS => 'GATHER AUTO'`). A failed or missing job shows in `DBA_AUTOTASK_JOB_HISTORY` and `DBA_AUTOTASK_CLIENT`; a window that is too short for the job shows as a job that does not reach the table. The next collection no longer has the series, the pending state ends after the 10 minute window.

Do not: gather statistics on a large table in the business day without a plan (it is a full or sampled read of the table, unverified here), and do not unlock statistics somebody locked on purpose without asking: first see why (a volatile table whose plan is stable with the locked values).

Seen in the lab:

- oracle: `stale-statistics` (trial 2026-12-13 on CDB19 19.33, rules and Collector configuration deployed from a worktree, a smoke run: `suite` is null in its row; in suite `oracle-20261213T200812Z-e306862` the series were read 234.1 s after the start and the pending state ended 587.7 s after the revert started): in `PDB19` the schema-only user `LAB_STALE_OWNER` owned `ORD` and `LCK` (5000 rows each, gathered; `LCK` locked), `NOSTAT` (100 rows, never gathered); 600 rows of `ORD` and 2500 of `LCK` were then updated and the dictionary read `STALE_STATS` `YES` for both within 2 s with no flush (`LCK` `STATTYPE_LOCKED` `ALL`, `NOSTAT` `STALE_STATS` NULL). The first collection read the series 285.3 s after the start: stale 2, missing 1, locked and stale 1; `OracleStaleStatistics` was pending exactly once for the owner (no series from the standby, none of another owner) and its pending state ended 584 s after the drop (583.6 s from the revert, the same 10 minute window as the other slow-receiver alerts). No alert was delivered, the Collector log had no error-level line, lag stayed 0, and the automatic job did not touch the tables (3 statistics operations on them before and after; a window, `SUNDAY_WINDOW`, was open and the last job had started at 14:00 UTC) (`trial1.log`). The 26 hour hold is proven by the unit tests, not by a run.

## Top SQL and statements with several plans

Not an alert (ADR 0010 tier 2, group 7): two signals read when someone asks "which statement is expensive" or "did a plan change". No rule reads them: several plans for one statement are by design where adaptive cursor sharing is used ("The adaptive cursor sharing feature enables a single statement that contains bind variables to use multiple execution plans", 19c SQL Tuning Guide, [Adaptive Cursor Sharing](https://docs.oracle.com/en/database/oracle/oracle-database/19/tgsql/improving-rwp-cursor-sharing.html), read 2026-12-09 through a page fetch), so a gauge of them would stay above 0 on a healthy database, and the top statements are a log stream of a signal at stability development (ADR 0009 decision 3). This section is the only runbook section that is not an alert; `scripts/check-alert-docs.py` lists it as such.

Several plans: `oracledb.sql.multi_plan.count` (SQL_IDs with two or more distinct `PLAN_HASH_VALUE`s among their child cursors) and `oracledb.sql.max_plan_count` (the most plans of one SQL_ID) per container, from `V$SQL` every 5 minutes (`queries-slow.yaml`), dashboard panel "Statements with more than one plan". `PLAN_HASH_VALUE` is the "Numeric representation of the current SQL plan for this cursor" ([V$SQL](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/V-SQL.html), 19c Database Reference, same read). Oracle-maintained parsing schemas are left out (on the lab's CDB19 17 SQL_IDs of `SYS` had several plans and none of any other schema) and so are children with plan hash 0. The value falls back when the child cursors age out of the shared pool, not when the plan flips back. The metric has no statement attribute (ADR 0009); the query below names the statements, `DBMS_XPLAN.DISPLAY_CURSOR` shows each plan, and `V$SQL.IS_BIND_SENSITIVE` and `IS_BIND_AWARE` say whether adaptive cursor sharing made them.

Top SQL: the receiver's `db.server.top_query` events in VictoriaLogs (`event_name:="db.server.top_query"`), panel "Top SQL of the primary". Every 5 minutes up to 20 records, one per cursor: `oracledb.sql_id`, `oracledb.child_number`, `oracledb.plan_hash_value`, `db.namespace` (the container) and the deltas since the previous collection of `oracledb.executions`, `oracledb.elapsed_time` (seconds), `oracledb.cpu_time` and `oracledb.buffer_gets`, and the obfuscated text. What the receiver does and the grants it needs are in the pack README; two things matter when reading it: a cursor is reported from the collection after the one that first saw it, and the SQL it runs has no `ORDER BY`, so on an instance with more than 1000 active cursors in one interval the ranking is over an arbitrary 1000 (not tested). The pack's own queries and the receiver's are among the records.

Look first: which statements have several plans, and how they differ (root, all containers).

```sql
SELECT con_id, sql_id, COUNT(DISTINCT plan_hash_value) AS plans, COUNT(*) AS children, MAX(parsing_schema_name) AS schema
FROM v$sql WHERE plan_hash_value <> 0 GROUP BY con_id, sql_id HAVING COUNT(DISTINCT plan_hash_value) > 1 ORDER BY plans DESC FETCH FIRST 10 ROWS ONLY;
SELECT child_number, plan_hash_value, is_bind_sensitive, is_bind_aware, is_shareable, executions, ROUND(elapsed_time / GREATEST(executions, 1) / 1000) AS ms_per_exec, buffer_gets
FROM v$sql WHERE con_id = :con_id AND sql_id = :sql_id ORDER BY child_number;
SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY_CURSOR(:sql_id, :child_number, 'BASIC +PREDICATE'));
```

Then compare `ms_per_exec` of the children: a plan with a much higher cost per execution than the other is the finding; equal costs are adaptive cursor sharing doing its job. A statement that ran well and now does not has its history in `V$SQLSTATS` or the AWR (Diagnostics Pack: not read by this pack, ADR 0010 Context), not here. For the top statements, in VictoriaLogs: `event_name:="db.server.top_query" oracledb.sql_id:=<id> | sort by (_time)` gives the elapsed time per collection and the plan hash it ran with.

(Columns: [V$SQL](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/V-SQL.html), `PLAN_HASH_VALUE`, `IS_BIND_AWARE` ("Indicates whether the cursor is bind aware (Y) or not (N)"), `ELAPSED_TIME` in microseconds, 19c Database Reference, read 2026-12-09 through a page fetch; `DBMS_XPLAN.DISPLAY_CURSOR` was run on the lab's CDB19 for the scenario's statement.)

Do not: gather statistics, flush the shared pool or set `CURSOR_SHARING` to make the number go down; a SQL plan baseline or a profile is a change to the application's tuning, decided by its owner.

Seen in the lab:

- oracle: `sql-plan-change` (suite `oracle-20261209T201542Z-af26038`: record of the self-join 529 s after the load started, 42 executions, 108.6 s elapsed, 4.86 million buffer gets, rank 1 of 20, the next 3.2 s in `CDB$ROOT`, so the rewritten foreign-key query no longer competes; figures below from the trial run of 2026-12-09 from a worktree; no alert expected): in `PDB19` one bind statement of the lab user `LAB_PLAN_OWNER` ran eight times (`Y,Y,N,N,N,Y,N,N`) and got three child cursors, two plan hashes (1267816077 and 3252824010) and two bind-aware children; 330 s later `oracledb.sql.multi_plan.count` of `PDB19` was 1 (0 before) and `oracledb.sql.max_plan_count` 2 (0 before), the other containers unchanged (sum of the counts 0, at most 1 plan: `0|1`), and back to 0 for `PDB19` after the cursors were purged; a self-join of the same table, run with a 6 s pause after each execution, produced a `db.server.top_query` record of 39 executions, 116.4 s elapsed and 4.62 million buffer gets of its sql_id in `PDB19`, rank 1 of 20 (the next, 17.0 s, was the pack's own foreign-key query, rewritten since and now 0.06 to 0.32 s per execution in the lab, `packs/oracledb-dg/queries-slow.yaml`), with the obfuscated text (`a.id <= ?`) and no plan attribute.

## OracleTablespaceOffline

At least one tablespace of a container has `STATUS` `OFFLINE` in `CDB_TABLESPACES` (warning, 10 minute hold). The series is `oracledb.tablespace.not_online.count` from `queries-primary.yaml`, read every 15 seconds on the primary only: the number of tablespaces per container whose status is `OFFLINE` or `READ ONLY` (attribute `oracledb.tablespace.status`), no series when every tablespace is `ONLINE`. `READ ONLY` is reported and not alerted (a normal state of archive and transportable tablespaces; panel only). The tablespace name is not a label (ADR 0009), the alert is per container; the query below names them.

Why a custom query (ADR 0003 asks for the stock metric first): measured on 2026-12-15 on CDB19 19.33 (`obenhub-runs/t3g5/m1a.log`, `m1c.log`), a tablespace that is `OFFLINE` or `READ ONLY` has null `USED_SPACE` and `TABLESPACE_SIZE` in `CDB_TABLESPACE_USAGE_METRICS` (128 and 640 blocks while online), and the stock `oracledb` receiver (contrib v0.166.0 `scraper.go`) parses `USED_SPACE` before it records the state and skips the tablespace, so `oracledb.tablespace.status` has no series for the states this alert is about. The receiver logged `failed to parse int64 for OracledbTablespaceSizeUsage` once per 30 second scrape while the lab tablespace was offline or read only (5 lines in the trial, `p10-receiver-errors.log`): the same cause also stops the usage metrics of that tablespace, which `OracleTablespaceUsageHigh` reads. An upstream candidate.

Limits to know: the mounted standby cannot read the `CDB_` views (ORA-01219, measured for group 2), so the tablespace status is the primary's only. The standby's own view is the file: for the lab file the standby's `V$DATAFILE` showed `RECOVER` / `UNKNOWN` for the new file right after the create and, after the offline, `RECOVER` in trial 1 and `ONLINE` / `UNKNOWN` in trial 2 (`trial1.log`, `trial2.log`), so `oracledb.datafile.not_online.count` on the standby reads 1 for a new file whatever the primary does and is no offline signal there; it is a panel, not an alert (why a new file is `RECOVER` on the mounted standby was not read). A closed PDB is not listed by `CDB_TABLESPACES` (unverified).

Look first: which tablespaces, in which container, and whether their files need recovery.

```sql
SELECT con_id, tablespace_name, status, contents FROM cdb_tablespaces WHERE status <> 'ONLINE';
SELECT file#, status, enabled, name FROM v$datafile WHERE status NOT IN ('ONLINE', 'SYSTEM');
SELECT file#, online_status, error FROM v$recover_file;
```

Bring it back with `ALTER TABLESPACE name ONLINE;` in the right container (an `OFFLINE NORMAL` one needs no recovery; a file listed in `V$RECOVER_FILE` needs it first, and `OracleDatafileNeedsRecovery` is then critical). Do not bring a tablespace online that a restore or a transport is working on.

Datafiles against `DB_FILES` (`OracleDatafilesNearLimit`, reference entry [OracleDatafilesNearLimit](../reference/oracledb-dg-pack-alerts.md#oracledatafilesnearlimit); no scenario fires it, `DB_FILES` is static): the datafile signals are in the header of the query in `queries.yaml`. Measured on 2026-12-15: a datafile added to `PDB19` got the file number 100 (then 101, 102, 103 in the next runs: numbers are not reused and not the lowest free ones), so the highest number read 103 and 104 of 200 in the two trials while the lab file existed and 12 once it is dropped; the rule takes the larger of the count and the highest number, which is the stricter reading of the 19c `DB_FILES` page (its minimum is "the largest among the absolute file numbers"), and whether ORA-00059 follows the number or the count was not tried.

Seen in the lab:

- oracle: `tablespace-offline` (trial 2 on 2026-12-15 on CDB19 19.33, rules and Collector configuration deployed from a worktree, suite mode, a smoke run: `suite` is null in its row; suite `oracle-20261215T212039Z-2363d47`: series read 87.5 s after the start, pending state and series ended 96 s after the tablespace was dropped; trial 1 failed on a wrong check of the script, a one-minute window that still saw the pending state; `TS5_FIRE=1` was not run): the datafile series read one more file in `PDB19` on both databases (12 files, `DB_FILES` 200, ratio 0.06, highest number 104), the `OFFLINE` count was read 81.5 seconds after the start of the injection (`seconds_to_detect`: the net timer, the create, the datafile checks and the `OFFLINE NORMAL` statement are inside that figure; the time from the statement alone was not logged), the rule was pending exactly once and never fired, the `READ ONLY` count was read, the offline series and the pending state ended after the tablespace left `OFFLINE`, and 88 seconds after the drop the pending state and the series were gone; the datafile was gone on both VMs and the pair healthy, lag 0 / 0.

## SYSAUX and audit trail size

No alert reads these series (ADR 0010 tier 3, group 6; panels 70 to 74 of the Oracle dashboard). SYSAUX filling up is the tablespace case that `OracleTablespaceUsageHigh` already covers per container (`oracledb.tablespace_size.usage` against `oracledb.tablespace_size.limit`, label `tablespace_name` `SYSAUX`), and neither the Administrator's Guide nor the Security Guide gives a size at which an audit trail is too large, so a threshold would be invented. What the pack adds is which occupant holds the space and how big the unified audit trail is, read every 5 minutes on the primary (`queries-slow.yaml`):

- `oracledb.sysaux.occupant.usage`, bytes per container and occupant (`oracledb.sysaux.occupant`): `V$SYSAUX_OCCUPANTS.SPACE_USAGE_KBYTES` (Database Reference 19c, 9.94), read across the open containers with the `CONTAINERS` clause. The occupants are registered by the installed components (32 rows on the lab's 19c, 35 on 26ai, read on the lab), so series = occupants x open containers and every row has one.
- `oracledb.audit_trail.size`, bytes per container: the segments owned by `AUDSYS` (`CDB_SEGMENTS`), 0 for an open container with none; a PDB open in RESTRICTED mode has no series. The unified audit trail lives there, in `SYSAUX` unless `DBMS_AUDIT_MGMT.SET_AUDIT_TRAIL_LOCATION` moved it (Security Guide 19c). The traditional `SYS.AUD$` is not read.
- The daily record of growth is the change of these series over 24 hours (panels 73 and 74), from the raw series the backend keeps (7 days in the lab); there is no per-segment collection because `DBA_HIST_SEG_STAT` is a Diagnostics Pack view (ADR 0010 decision 1) and a series per segment has no bound (ADR 0009). The panel shows whole tablespace and trail growth, not which segment grew.

Look first: what holds SYSAUX, run in the container you care about.

```sql
SELECT occupant_name, schema_name, ROUND(space_usage_kbytes / 1024) AS mb FROM v$sysaux_occupants ORDER BY space_usage_kbytes DESC FETCH FIRST 10 ROWS ONLY;
SELECT owner, ROUND(SUM(bytes) / 1048576) AS mb FROM dba_segments WHERE tablespace_name = 'SYSAUX' GROUP BY owner ORDER BY 2 DESC FETCH FIRST 10 ROWS ONLY;
```

The occupants do not add up to the tablespace use: on the lab the root had 1236 MB of occupants against 1860 MB used and PDB19 551 against 692 MB (`q10.log` of obenhub-runs/t3g6), the rest being segments that no occupant claims; the second query names their owners. A user table created in `SYSAUX` is one of them: panel 71 shows that part as its own line. For an audit trail that has grown, the Security Guide's tool is `DBMS_AUDIT_MGMT` (it names `SET_AUDIT_TRAIL_LOCATION` for moving the trail; its purge and cleanup procedures were not read for this page, unverified); the pack does not create or change an audit policy or a purge job (ADR 0010 decision 4).

Not collected, and why: the age of the oldest audit record. `MIN(EVENT_TIMESTAMP)` over `UNIFIED_AUDIT_TRAIL` is a full scan of `AUD$UNIFIED` (plan in `q9.log`: 4564 buffer gets at 47130 rows), so the cost of the query grows with the trail it monitors. The standby is not read: `V$SYSAUX_OCCUPANTS` fails there while the database is mounted (ORA-13525 with ORA-01219, `q8-standby-sysdg.log`). A physical standby has the same blocks once applied (inferred), so the primary's reading stands for it.

Cost on CDB19 as `SYSDG`: occupants 81 ms and 71935 buffer gets (40 runs, `p1d-cost-primary.log`); audit trail segments 133 ms and 37968 buffer gets for the current query (160 runs, `e1-cost.log`; the first, inner-join form cost 69 ms and 19195 gets, 40 runs, `p1d-cost-primary.log`). After the deploy (of the first, inner-join form of the audit trail query; the panels, the PGA samples and the trial were measured with it, the current form has no deploy or trial record, only `e1-rows.log`, `e1-cost.log` and `p1e-packsql.log`) the receiver produced 32 occupant series for each of the root and `PDB19`, and audit trail sizes of 143785984 and 50462720 bytes (the manual figures); all five panels return data (`panels.log`).

Seen in the lab:

- oracle: `sysaux-growth` (trial 2026-12-15 on CDB19 19.33 from a worktree, suite mode, a smoke run: `suite` is null in its row; suite `oracle-20261215T212039Z-2363d47`: growth read 89.4 s after the start, released 46 s after the drop; log `trial1.log` under `obenhub-runs/t3g6`, not in git; passed): `LAB_SX6` (`NO AUTHENTICATION`, quota 200 MB on `SYSAUX`) got a table of 75497472 bytes in `SYSAUX` of `PDB19` (60000 rows of 1000 bytes; the same statements by hand in `fe2-create.log`). `oracledb.tablespace_size.usage` of `SYSAUX` went from 726073344 to 801570816 bytes, read 89.1 s after the start, and was back at 726073344 bytes 40 s after the drop; the sum of the 32 occupant series of `PDB19` stayed at 578093056 bytes (564544 KB in the view before and after), so the part no occupant claims rose by 75497472 bytes; the audit trail series stayed at 50462720 bytes; the standby had no series; lag 0 0 throughout; the datafile of `SYSAUX` did not grow (807403520 bytes on both databases). `delta` over 1 day of the raw usage series read 98762752 bytes at the time (the table plus a day's other growth); the script has since been changed to record the expression of panel 73 instead (a subquery at 5 minutes), not rerun. `DROP USER ... CASCADE` released the space at once (no recycle bin entry, `fe3-drop.log`). The net script was dry-run twice against the lab (`net-dryrun.log`: exit 0 with a nonexistent user, 4 with a nonexistent PDB); the timer itself never fired. No alert was expected and none was delivered.

## OracleParameterChanged

One of 27 listed numeric or boolean initialization parameters changed inside the last 15 minutes (the lowest and highest sample of the window differ) or differs, in its first sample of the window, from the last value before it, or its value in effect differs from the server parameter file, or the newest successful patch differs in the same way, or a release was seen in the last 15 minutes that was not seen in the day before (info, no hold). The comparison is `min_over_time(m[15m]) != max_over_time(m[15m])` or `first_over_time(m[15m]) != last_over_time(m[1d] offset 15m)`: a series with no earlier sample (a first deployment) is silent, a gap with the same value is silent, a gap with another value fires, for any gap under a day, and the alert is over 15 to 20 minutes after the last change; a revert is a change too, so one more than 20 minutes later fires again (an earlier form that compared only the last value fired a second time 15 minutes after a change already reverted). `oracledb.parameter.value` is the value in effect (`V$SYSTEM_PARAMETER`, `CON_ID` 0) per parameter name, `oracledb.parameter.drifted` is 1 when it differs from `V$SPPARAMETER` (compared on `DISPLAY_VALUE`) or when the parameter is not in the file and no longer at its default, `oracledb.instance.version` carries `V$INSTANCE.VERSION_FULL` as a label and `oracledb.sqlpatch.latest_id` the newest successful `PATCH_ID` of `DBA_REGISTRY_SQLPATCH`; the slow receiver reads all of them from the primary every 5 minutes. The list, the reason for each parameter and the measurements are in the header of `packs/oracledb-dg/queries-slow.yaml`.

A change is not a fault: look at who made it and whether it was meant. A value that differs from the file (`oracledb.parameter.drifted` 1) was set with `SCOPE=MEMORY` and is lost at the next restart, or set with `SCOPE=SPFILE` and not in use yet; put the two together with `ALTER SYSTEM SET ... SCOPE=BOTH`, or set the old value back. A change made and reverted between two samples is not seen, a change that coincides with a change of a label of the series (the database unique name, a resource attribute) is not seen, a gap of more than a day loses the old value, a return to a release seen in the last day is not seen, a change of a PDB's own value (`ALTER SYSTEM ... CONTAINER=`) is not read, and the standby is not read, so a parameter that differs there is not reported (the slow receiver reads the primary only, and `DBA_REGISTRY_SQLPATCH` fails on a mounted database with ORA-01219).

```sql
SELECT name, value, display_value, isdefault, ismodified FROM v$system_parameter WHERE con_id = 0 AND ismodified <> 'FALSE';
SELECT s.name, s.display_value AS file_value, p.display_value AS memory_value, s.update_comment
FROM v$spparameter s JOIN v$system_parameter p ON p.name = s.name AND p.con_id = 0
WHERE s.isspecified = 'TRUE' AND UPPER(s.display_value) <> UPPER(p.display_value);
SELECT patch_id, patch_type, action, status, action_time, description FROM dba_registry_sqlpatch ORDER BY action_time DESC;
```

(`ISMODIFIED` is `MODIFIED` after an `ALTER SYSTEM`, 19c Database Reference, `V$SYSTEM_PARAMETER`. The lab's `fal_server` and `log_archive_dest_2` show it too: the broker sets them. `db_recovery_file_dest_size` is not listed: `oracledb.recovery_area.limit` already carries it and `archiver-stuck` lowers it in memory.)

Standards (alert `OracleStandardViolated`, info, 30 minute hold). A configuration standard that the 19c documentation recommends has been violated for 30 minutes (info): `oracledb.standard.violation.count` is above the count the lab tolerates (only for `redo_group_single_member`: `obenhub.oracledb.redo_single_member.limit`, default 0; every other standard alerts at 1). The seven standards, each with its source sentence, are listed in the header of `packs/oracledb-dg/queries-slow.yaml`: online redo groups with fewer than two members, fewer than two control files, `DB_BLOCK_CHECKSUM` OFF, `STATISTICS_LEVEL` BASIC, `UNDO_MANAGEMENT` not AUTO, `LOG_CHECKPOINT_TIMEOUT` and `FAST_START_MTTR_TARGET` both 0, `STANDBY_FILE_MANAGEMENT` not AUTO on a Data Guard database. The label `oracledb.standard.name` says which. The lab has three single-member redo groups on both databases (measured 2026-12-15), so it records 3 in `lab/oracle/mon/vmalert/inventory.yml` and the alert does not fire; no scenario induces the others (unit-tested only), so `OracleStandardViolated` has no section of its own (its runbook_url is the reference page) and its notes are here.

```sql
SELECT group#, members, status FROM v$log WHERE members < 2;
SELECT name FROM v$controlfile;
SELECT name, value FROM v$system_parameter WHERE con_id = 0 AND name IN ('db_block_checksum', 'statistics_level', 'undo_management', 'log_checkpoint_timeout', 'fast_start_mttr_target', 'standby_file_management', 'log_archive_config');
```

Fix with `ALTER DATABASE ADD LOGFILE MEMBER ... TO GROUP n`, a second entry in `CONTROL_FILES` (copy the file with the database down), or `ALTER SYSTEM SET ...`; or leave it where the redundancy sits below the database (ASM, storage mirroring) and record a tolerated count.

Measured limit (CDB19, 2026-12-16): `undo_retention` is not in the server parameter file and stayed `ISDEFAULT TRUE` after `ALTER SYSTEM SET undo_retention = 901 SCOPE=MEMORY`, so a parameter that is not in the file never reads `drifted` 1 after such a change; the value arm sees it. `ISMODIFIED` stays `MODIFIED` after the value is set back, until the instance restarts.

Seen in the lab:

- oracle: `parameter-drift` (third trial run of 2026-12-16 from a worktree, `suite` null in its row; the first two ran with earlier forms of the rule; suite `oracle-20261216T163536Z-1bfb12e`: alert 147.0 s after the start, resolved 1208.9 s after the revert): `control_file_record_keep_time` of the CDB19 primary was set from 21 to 22 with `SCOPE=MEMORY` (the file kept 21, `ISDEFAULT` stayed `FALSE`, `ISMODIFIED` became `MODIFIED`); the series read the new value and `drifted` 1 on the first sample, 282.8 s after the change (the 5 minute receiver), and the alert was delivered 296.3 s after the start. The value was set back after 298 s; the series read 21 and drifted 0 again 276 s after that, and the alert resolved 1197.6 s after the revert (15 minutes after the sample that showed 21 again) inside the run, and did not fire again in the 30 minutes after the run ended (`post-probe.log` under `obenhub-runs/t3g9`, not in git). The second form of the rule (`last_over_time` against the last value before the window) fired a second time 15 minutes after the change, already reverted, which the second trial's data showed. Standby: no series. No other parameter drifted or changed, no standard alert, lag 0 s before, during and after, no collector error. `ISMODIFIED` stays `MODIFIED` after the restore until the instance restarts, so a second run starts from `MODIFIED` and does not refuse on it. The query was deployed again with the series of the earlier runs in the day before (a gap of 50 minutes to 4 hours with the same values): nothing fired; a first deployment of a new series is silent in the unit tests only (the first rule, with `changes()`, fired for all 27 parameters and `database patch` for 15 minutes on the first deployment). Only the lab's `parameter-drift` changes a listed parameter (`obenhub-runs/t3g9/grep-proof.log`, not in git).
