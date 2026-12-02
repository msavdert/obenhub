# adb

The scenarios that apply to a managed Oracle, run against one Oracle Autonomous
Database at a time: `adb26` (26ai, 23.26.4.1.0) or `adb19` (19c), both Always
Free. One script creates two monitoring users, connects a Collector container on
this host, runs the scenarios and `control`, keeps the evidence and cleans up.
A managed database has no OS, no SYSDBA or SYSDG, no Data Guard access and no
RMAN, so the Collector runs on the host and reads over the network
([ADR 0008](../../docs/adr/0008-oracle-lab-scope.md) for the monitoring-user and
collection decisions this lab keeps).

## Run

```sh
mise run lab:adb:run -- adb26                      # the suite for this target, control last
mise run lab:adb:run -- adb19 blocking-session     # a targeted run
```

It refuses (exit 2, nothing changed) when the git tree has changes outside
`lab/*/results/`, when another run of this lab holds its lock, when a port from
61440 (`ADB_LAB_PORT_BASE`) or the compose project `obenhub-adb-lab` is taken,
when the database cannot be reached as `ADMIN` (an Always Free database that was
idle for 7 days is stopped: start it in the OCI console; the script never calls
`oci`), or when a table `ADMIN.OBENHUB_LAB_%` exists.
`ADB_LAB_STOP_BEFORE_SCENARIOS=1` does the setup and the teardown without a
scenario.

Prerequisites:

- An Autonomous Database with TLS (not mutual TLS: "mTLS authentication not
  required") and an access control list that admits this host. No wallet: the
  Collector (go-ora, `ssl=true`) and SQLcl check the server certificate against
  the system trust store.
- SQLcl as `sql` on `PATH` (a box-level tool, not in `mise.toml`), docker, jq,
  curl, openssl, setsid, flock, `op`.
- Password characters: `ADMIN` passwords may contain `A-Z a-z 0-9 _ # $ -` only (the SQLcl
  connect line quotes the password; anything else is refused in the preflight, value never
  printed); the `OBENHUB_MON` and `OBENHUB_ACC` passwords are 12 to 30 letters and digits
  (they go into a URL).
- 1Password items `obenhub-adb26-*` and `obenhub-adb19-*` in the vault
  `dotfiles`: `-admin` (`password`, user `ADMIN`), `-monitor` (`password` of
  `OBENHUB_MON` and the fields `host`, `port`, `service`) and `-account`
  (`password` of `OBENHUB_ACC`). Each reference can be replaced with
  `ADB_LAB_{ADMIN,MON,ACC,HOST,PORT,SERVICE}_REF`. They are read once per run.
  The service name has a tenancy-specific prefix and stays out of every file,
  log and results row; `sqlcl.sh` and the run's log filter it.

## What it changes in the database

- Creates or resets (idempotent, `sql/monitoring-user.sql`) the profile
  `OBENHUB_MON` and the local users `OBENHUB_MON` (`CREATE SESSION` and `SELECT`
  on the 29 single `SYS` views the receiver's default metrics need, no role, no
  `SELECT ANY`) and `OBENHUB_ACC` (`CREATE SESSION`, `SELECT` on `DBA_USERS`,
  `V$DATABASE`, `V$SESSION`). The users are left in place at the end:

  ```sql
  DROP USER OBENHUB_MON CASCADE;
  DROP USER OBENHUB_ACC CASCADE;
  DROP PROFILE OBENHUB_MON;
  ```

- Scenarios create and drop `ADMIN.OBENHUB_LAB_BLOCK` and
  `ADMIN.OBENHUB_LAB_LOAD` (never over an existing table) and lock and unlock
  `OBENHUB_MON`. Their sessions carry the module `obenhub-lab`; the revert and
  the teardown end those with `ALTER SYSTEM KILL SESSION`.
- Sessions: the Collector holds a handful of the 30 the database allows
  (`sessions` parameter, table below); each SQLcl start of a scenario is one
  more for its length.
- Teardown runs on every exit path that can run one (normal end, failure, INT,
  TERM, HUP) and fails the run when a scratch table is left or `OBENHUB_MON` is
  not OPEN. SIGKILL and a power loss are not covered: look for the compose
  project `obenhub-adb-lab`, tables `ADMIN.OBENHUB_LAB_%` and a locked
  `OBENHUB_MON`.
- The Collector's passwords are in its container environment: `docker inspect`
  shows them to whoever can use docker on this machine for the length of the
  run (the same exposure class as [managed](../managed/README.md)).

## Lock

This lab takes its own lock file (`obenhub-adb-lab-suite.lock`, in the
directory `lab/scenarios/guard.sh` uses), not the host-wide
`obenhub-lab-suite.lock`: it shares no container, database or port with the VM
and Compose labs, so a suite of another lab does not block it and it does not
block theirs. Two runs of this lab still exclude each other. A scenario here
that needed host CPU or the shared backends would have to go back to the
host-wide lock.

## Scenarios

`scenarios/suite.txt` lists what runs; `scenarios/not-applicable.txt` lists what
a managed Oracle cannot run, with the reason, and `run.sh` skips and prints it.
The backend is `deploy/compose` with the pack defaults (no lab thresholds), so
a scenario waits for the production limits.

| Scenario | Fault | Alert |
| --- | --- | --- |
| account-locked | `ALTER USER OBENHUB_MON ACCOUNT LOCK` as `ADMIN`, then unlock | OracleMonitoringAccountNotOpen |
| blocking-session | a held row lock and a second session waiting for it | OracleBlockedSessions |
| control | no fault, 600 s of inserts from one session | none but Watchdog, with OracleBackupMissing silenced (below) |

Not run: the Data Guard, observer, archiver and RMAN scenarios of
[oracle](../oracle) (nothing of them is reachable on a managed database),
`tablespace-full` and `processes-exhausted`; the reasons are listed
in `scenarios/not-applicable.txt`.

## Measured on Always Free ADB

All on 2026-12-01 against `adb26` (23.26.4.1.0) and `adb19` (19.33.0.1.0), Collector
`otel/opentelemetry-collector-contrib` 0.166.0, go-ora 2.9.0. The smoke runs behind
the rows were development runs from a scratch copy and their results rows are not
kept; "re-check" says how to see the same thing again. "Architect's run" and
"auditor's run" are one-off probes by the people who reviewed this lab.

| What | adb26 | adb19 | Re-check |
| --- | --- | --- | --- |
| `sessions` parameter | 30 | 30 | `SELECT value FROM V$PARAMETER WHERE name = 'sessions'` as `ADMIN` (`run.sh` prints it at start) |
| Sessions held by the Collector | 3 | not measured | `run.sh` logs `connections:` after the heartbeat |
| `CREATE TABLESPACE ... DATAFILE SIZE 20M AUTOEXTEND OFF` as `ADMIN` | ORA-01031 | not tried | the statement, as `ADMIN` (one-off, not kept) |
| `oracledb.processes.limit` / `.usage` | -1 / 3 | not measured | those series in the backend of any run |
| `UNDOTBS1` used / size | 99.46 % | undo tablespace is `UNDO_8` at 7 % (auditor's run) | `SELECT tablespace_name, used_percent FROM DBA_TABLESPACE_USAGE_METRICS` |
| `GRANT SELECT ON SYS.V_$VERSION` | ORA-01031 (not needed) | same | architect's run; the statement as `ADMIN` |
| Reset of an existing user to its current password | ORA-28007 until the profile has unlimited reuse limits | not tried | first run of `sql/monitoring-user.sql` against an existing user (the script now alters the limits first) |
| Rows of `V$RESOURCE_LIMIT`, `V$OSSTAT`, `V$SGAINFO`, `V$SYSMETRIC` | 0 | 0 | architect's run; `SELECT COUNT(*)` of each as `ADMIN` |
| `V$ARCHIVE_DEST_STATUS`, `V$RECOVERY_FILE_DEST`, `V$RMAN_BACKUP_JOB_DETAILS`, `V$DATAGUARD_STATS` as `OBENHUB_MON` | ORA-00942 | ORA-00942 | architect's run; `SELECT * FROM` each as `OBENHUB_MON` |
| Receiver start warnings ("failed to detect PDB name", "failed to probe OCI hosting") | present, collection continues | present | `docker logs obenhub-adb-lab-otelcol` during a run |
| Receiver metrics delivered | cpu_time, dml_locks, enqueue_deadlocks, exchange_deadlocks, executions, hard_parses, logical_reads, parse_calls, pga_memory, physical_reads, processes, sessions, tablespace_size, transactions, user_commits, user_rollbacks | same (architect's run) | query the backend's VictoriaMetrics during a run |
| `ALTER SYSTEM KILL SESSION 'sid,serial#' IMMEDIATE` as `ADMIN` | two lab sessions killed by the statement in the blocking-session run, no failure; the table dropped after it | one sleeping `obenhub-lab` session: statement succeeded, session gone from `V$SESSION` at once; its SQLcl client then exited by itself | `kill_block` in `scenarios/lib.sh` (the revert logs `KILL SESSION of the lab's sessions: ...`) |
| `account-locked`: `OracleMonitoringAccountNotOpen` | detected 129.2 s after the lock, resolved 73.4 s after the unlock | not run | `lab/adb/run.sh adb26 account-locked` |
| `blocking-session`: `OracleBlockedSessions` (limit 120 s, 3 points) | detected 287.6 s after the inject, resolved 73.5 s after the revert | detected 288.6 s after the inject, resolved 85.3 s after the revert | `lab/adb/run.sh adb19 blocking-session` |

On both targets `OracleTablespaceUsageHigh` is deliberately not evaluated for the undo
tablespace `UNDOTBS1`: the Collector drops its `tablespace_size` points
(`filter/obenhub-adb` in `otelcol/adb.yaml`). On adb26 it is at 99.46 % of its size on a
healthy database (2026-12-01), the service manages undo itself, and the rule would fire at
once. On adb19 the undo tablespace is `UNDO_8` at 7 % (auditor's run 2026-12-01), so the
filter matches nothing there.

## Backups

`OracleBackupMissing` ([oracledb-backup](../../packs/oracledb-backup)) fires for
an Autonomous Database 30 minutes after the Collector starts, and it is right:
the database reports itself primary and no backup series exists. None can
exist: `V$RMAN_BACKUP_JOB_DETAILS` is not readable (ORA-00942, table above), and
an Always Free database has no backups
([Always Free ADB](https://docs.oracle.com/iaas/autonomous-database-shared/doc/autonomous-always-free.html),
read 2026-11-13). The first full suites showed it: control failed on both
targets with this alert delivered (suites `adb-20261202T001145Z-e7e0551` and
`adb-20261202T005621Z-e7e0551`; the rows are kept). `run.sh` therefore creates
one Alertmanager silence for this alert and target (owner decision 2026-12-02),
and control records the alert's state in vmalert as `extra.backup_missing_state`.
Backup state of a managed Oracle is not monitored by this lab.

## Evidence

`results/<target>.jsonl` (one file per target), not `results/runs.jsonl`:
[scripts/check-evidence.sh](../../scripts/check-evidence.sh) discovers labs by
`lab/*/results/runs.jsonl`, and a lab found there would make every release wait
for a run against a cloud database that the owner may have stopped (an idle
Always Free database is stopped after 7 days). The files are read by the owner.
Every record carries `extra.target`, `extra.db_version` and
`extra.sessions_limit`.

Full suites on `main` at 25a1a8d, 2026-12-02, all three scenarios passed:
`adb-20261202T022321Z-25a1a8d` (adb26) and `adb-20261202T030429Z-25a1a8d`
(adb19). Both control rows carry `extra.backup_missing_state` "firing": the
silenced alert fired behind the silence ([Backups](#backups)). The two suites
before them, at e7e0551, are the ones whose control failed on that alert.
