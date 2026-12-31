# Oracle RMAN backup pack

`queries.yaml` reads the RMAN job history, the age of the base backup and the
restore validations on a primary and on a physical standby, each from its own
control file, and the recovery area on any database; `rules.yml` holds the age,
failure, missing-backup, base-backup, restore-validation and recovery-area
alerts, unit-tested in `tests/`
(`mise run lab:oracle:rules-test`).

## BACKUP VALIDATE is not a backup

`BACKUP VALIDATE` reads the data files and writes no backup, but
`V$RMAN_BACKUP_JOB_DETAILS` lists it as a `DB FULL` job, completed or failed.
The age and failed queries therefore leave out a job whose session ran `BACKUP
VALIDATE` and no `BACKUP` of the kind (read from `V$RMAN_STATUS`): after `BACKUP
VALIDATE DATABASE` and `BACKUP ARCHIVELOG` in one session the job counts for
archived logs only. A session that validated and backed up the database is a job
like any other, with the status of the whole session, so a failed validation beside a good backup reads as a failed job; a job whose status rows
are gone stays counted. Until 2026-12-31 a database with no backup at all and
one `BACKUP VALIDATE` read as freshly backed up (`CDB26` of the lab: age 1671 s
before the change, no series after it; `CDB19`: the four such jobs of
2026-12-05 left the 286, no other).

An account made by an earlier `deploy/oracle/monitoring-user.sql` has no grant
on `V_$RMAN_STATUS`: **run the script again** (a plain login only; `SYSDG` needs
no grant). Without it the age and failed queries fail every collection, so the
backup series disappear: a firing `OracleBackupFailed` resolves at once,
`OracleBackupStale` fires only when the last readings pass their limits (about
5 h for archived logs, 26 h for the database), and after 28 h nothing covers the
archived logs.

## Restore validation

`RESTORE DATABASE VALIDATE` reads the backups a restore of the database would
use and writes nothing: it "is identical to a real restore operation except
that RMAN does not write output files" (19c Backup and Recovery Reference,
RESTORE). The pack reads the finished ones from `V$RMAN_STATUS`
(`oracledb.backup.restore_validation.age`, since the last completed one, and
`.failed`, of the newest finished one), per database, primary or physical
standby.

- `OracleRestoreValidationFailed` (warning), per database and never quieted by
  another member: the backups of a site are checked where they are. A failure on
  a database that becomes a standby stays until a validation succeeds there.
- `OracleRestoreValidationStale` (warning), per cluster, the newest of any
  member, **only for a site that records
  `obenhub.restore_validation_age.limit`** (seconds) as a series, as the lab
  does in `lab/oracle/mon/vmalert/inventory.yml`. There is no default: no source
  read names a frequency. With the limit set and no validation on record it
  fires after 30 minutes on an open primary, so run one when you set it.

```yaml
- record: obenhub.restore_validation_age.limit
  expr: vector(864000)   # 10 days, for a weekly validation
```

The control file forgets its records, so the rule remembers a reading for 100
days, bounded by the retention of the backend (15 days in `deploy/compose` and
the labs). Keep `control_file_record_keep_time` above the limit and the limit
under 100 days; past what is remembered the alert reads "none on record".

What a validation proves, and what it does not:

- That RMAN found a backup of every datafile and could read the pieces it
  chose, at that time. Not the recovery: no redo or incremental is applied, and
  archived logs are a command of their own, which this pack does not read.
- Not that the age of the last backup (`oracledb.backup.age`) still has its
  pieces: that is the age of a job.
- `VALIDATE DATABASE`, `BACKUP VALIDATE` and `RESTORE ... PREVIEW` do not count:
  the first two read the data files, the last reads no backup. Only the
  database form counts, not one of the control file, the archived logs or a
  tablespace. A `RESTORE DATABASE UNTIL` validation of an older point counts
  like any other. What `RESTORE PLUGGABLE DATABASE VALIDATE` records was not
  tried.
- A restore test on another host leaves no row here and is not seen.
- With validations on two members, one that stops is not told while the other
  goes on.

Read on `CDB26` (26ai) on 2026-12-31: a `FAILED` row for a `RESTORE DATABASE`
validation before RESETLOGS. Read on `CDB19` (19.33) the same day: one
`COMPLETED` row for `RESTORE DATABASE VALIDATE`, visible to `SYSDG` too; 3 min 37 s
for 1.9 GB of backups, and 42 s for the archived logs of the last day.

## Recovery area

Two alerts read `(usage - reclaimable) / limit`: `OracleRecoveryAreaFull`
(warning, above 0.85 for 10 minutes) and `OracleRecoveryAreaNearlyFull`
(critical, above 0.97 for 3 minutes). The two levels are the 15 % and 3 % of
reclaimable space at which Oracle raises its own alerts; the source, the
assumption about the base of the percentage and what the ratio counts wrongly
are in the comment of the rule in `rules.yml` and in the
[runbook](../../docs/runbooks/oracledb-backup.md#oraclerecoveryareafull).
Neither of the two limits has an override metric.

## Collection interval

The two `sql_query` receivers that read `queries.yaml` collect every 60 s
(`sql_query/primary_host_backup` and `sql_query/standby_backup` in
`lab/oracle/files/otelcol-obs.yaml`): a backup age moves in minutes. There is
one per database, whatever its role. A receiver that follows the primary through
a service does not read a standby's backups. The rules
read these series as instant values, with no window shorter than the interval,
so a window holds at least two collections. The collection interval of the role series (`oracledb.database.primary` and `.open`, 15 s) must stay well under 15 minutes: `OracleBackupStale` is gated on an open primary in the last 15 minutes, and a longer interval would let the gate empty between samples and the alert flap. `OracleBackupMissing` reads the
role from `oracledb.database.primary` of the Data Guard pack, which is
collected every 15 s, with `[1m]`. The interval check of the pair is
`OracleCollectionIntervalTooLong` in `packs/oracledb-dg`.

## Backups on the standby

Each database reports the jobs of its own control file, under its own
`service.instance.id`; the rules put the members of a cluster together. A site
may back up on the primary, on a physical standby or on both (Oracle: "backups
be taken at both the primary and the standby databases", 19c Data Guard Concepts
and Administration, "Using RMAN to Back Up and Restore Files", section 12.4,
[the page](https://docs.oracle.com/en/database/oracle/oracle-database/19/sbydb/using-RMAN-in-oracle-data-guard-configurations.html),
read 2026-12-31). A standby that never ran a job returns no rows. Logical and
snapshot standbys are not read.

- Ages (`OracleBackupStale`, `OracleBackupBaseStale`, `OracleBackupMissing`):
  the newest backup of any member counts.
- `OracleBackupFailed` is per database. A standby's failed job is quiet once a
  database of the cluster has completed a backup of the same kind since
  (`oracledb.backup.job_age` above the cluster's smallest age): a job from the
  time it was primary, or one the primary has covered. A primary's failed job
  stays until that database completes one. The quieting reads
  `oracledb.database.primary` of the Data Guard pack and needs
  `obenhub.cluster.name`; without either, a standby's old failed job fires. It
  wants the database not primary for 10 minutes, so a demoted primary's failure
  is quieted that much later.
- Without a recovery catalog a backup taken on the standby is known only there
  ("the primary database has no knowledge of backups taken on the standby
  database", section 12.3 of the same page, which requires a catalog for its
  case of backups on the standby): a restore on the other database has to reckon
  with that. No alert says so.

Not seen:

- A site that backs up on both is not told that one of the two stopped: the
  newest reading wins.
- With backups on both, a standby job that fails and is followed within the 2
  minute hold by a good job of the primary is never alerted.
- A standby that stops reporting: its ages are remembered (28 h, base 10 d), a
  firing `OracleBackupFailed` of it resolves.

Measured on the mounted `CDB19_STBY` of the lab (19.33, 2026-12-31), by hand and
as `SYSDBA`: before, no row in the job queries; after one cumulative level 1 of the
database, an age for both kinds, `failed` 0, and a base age. RMAN recorded the
files without a parent backup as level 0 and one file as level 1, so the base
age counted that file from its creation (30.5 days). After the backup was
deleted the base age had no row, but the job rows stayed, also over a switchover and
a failover of the lab the same day: `oracledb.backup.age`
is the age of the last good job, not proof that its pieces still exist. The
rules have unit tests only for backups on a standby.

## Backup age across a switchover

After a switchover the new primary's control file has no record of the backups
taken on the old one, unless it took them itself earlier or a recovery catalog
is used (the lab has none). Those backups are still usable: "you can back up a
tablespace on a physical standby database and restore and recover it on the
primary database. Similarly, you can back up a tablespace on a primary database
and restore and recover it on a physical standby database" (section 12.1.1 of
the page above; "Backups of logical standby databases are not usable at the
primary database", same section).

So `OracleBackupStale` is per cluster and kind and reads the newest backup that
any database of the cluster has reported (rule comment in `rules.yml`). The old
primary goes on reporting as a standby; the window of 28 h that remembers a
database that stopped reporting must stay above the largest
`obenhub.backup_age.limit`. `OracleBackupStale` needs the Data Guard pack (an
open primary in the last 15 minutes) so that a vanished series still fires it,
and stays quiet for a cluster that is no longer observed. `OracleBackupMissing`
is per cluster too: it fires when the cluster has an open primary and no database
of it has reported a completed database backup in the same 28 h, so neither a
newly promoted primary nor a site that backs up on the standby raises it. Both
rules use `obenhub.cluster.name` as the key and `service.instance.id` for a
series without it, so standalone databases are never merged.

## Base backup age

The RMAN job view does not tell a level 0 from a level 1, so a weekly level 0
that stops while the daily level 1 goes on is invisible to
`oracledb.backup.age`. `oracledb.backup.base_age` reads `V$BACKUP_DATAFILE`:
over the datafiles, the oldest of the newest level 0 or full backup of each, a
file without one counting from its creation (query comment in `queries.yaml`).
`OracleBackupBaseStale` (warning) fires when that is above 8 days for a cluster
whose database backups are within their own limit; when they are not, that is
`OracleBackupStale`'s or `OracleBackupMissing`'s. The limit is
`obenhub.backup_base_age.limit` (seconds). Set it to the time between two level
0 backups plus a margin. Above 10 days, the window that remembers an old primary
in the rule has to be raised with it.

Look first, on the database that takes the backups, as `SYSDBA` or `SYSDG`:

```sql
SELECT f.file#, f.con_id, f.creation_time, MAX(b.completion_time) AS base
FROM v$datafile f
LEFT JOIN v$backup_datafile b ON b.file# = f.file# AND b.creation_change# = f.creation_change#
  AND NVL(b.incremental_level, 0) = 0
GROUP BY f.file#, f.con_id, f.creation_time
ORDER BY base NULLS FIRST;
```

All files old: the job that takes the level 0 has not succeeded (cron, script,
`V$RMAN_BACKUP_JOB_DETAILS`, the RMAN log). One or a few: a tablespace excluded
from backups (`SHOW EXCLUDE` in RMAN), or a file skipped by backup optimization.

Not seen, or reported wrongly:

- A site that backs up on both is not told that one of the two stopped taking a
  level 0: the smallest reading wins.
- Image copies, also incrementally updated ones, are not in
  `V$BACKUP_DATAFILE`: with that strategy the alert fires and says nothing.
- A base whose pieces were removed outside RMAN is assumed to stay counted
  until `CROSSCHECK` and `DELETE EXPIRED`; not tried.
- Files that a level 0 leaves out: `SKIP READONLY`, a tablespace excluded from
  database backups, and, with `CONFIGURE BACKUP OPTIMIZATION ON`, read-only and
  offline files that have a recent enough backup ("only if the most recent
  backups were made on or after the earliest point in the recovery window", 19c
  Backup and Recovery User's Guide, "Backing Up the Database: Advanced Topics",
  read 2026-12-31, whose examples are on tape). With a recovery window of about 8
  days or more the base of such a file can grow older than the limit with nothing
  wrong. The files of `PDB$SEED` are read-only in every CDB. Whether the
  optimization reaches a level 0 was not tried.
- One level 0 and only level 1 after it, for ever (the incremental-forever
  strategy of a Recovery Appliance): the alert fires for good.
- There is no exemption for one file: raise `obenhub.backup_base_age.limit`, or
  silence the alert.
- A new primary after a switchover has no base of its own until its next level
  0; the rule covers that with the old primary's reading (it goes on as a
  standby's, or is remembered). With no such reading (the old primary down since
  before the rule or the metric was installed) a promoted database without a
  base of its own fires. A standby without any base backup reports none.
- `control_file_record_keep_time` is how long the control file keeps a record at
  least (19c Database Reference; default 7 days). Set it to the limit plus a
  margin, 14 days or more for a weekly level 0: at the default a record may be
  reused before the 8 days are over, and the file then counts from its creation,
  often years. The lab sets 21.

An account made by an earlier `deploy/oracle/monitoring-user.sql` has no grant
on `V_$BACKUP_DATAFILE`: run the script again (a plain login only; `SYSDG` needs
no grant). Without it the query fails each collection, there is no
`oracledb.backup.base_age` and the alert cannot fire.

No lab scenario fires this alert: an age of 8 days cannot be made in a lab run
without changing the backup records. It has unit tests (`tests/base.yml`); the
query was run by hand on `CDB19` on 2026-12-31 (as `SYSDG`, 4.2 days, level 0
of Sunday 2026-12-27).

## Collector fragment

`otelcol.yaml` is the Collector fragment of this pack: receivers, processors and the pipelines named `*/obenhub-oracledb-backup*`, exporting to `otlp_http/obenhub`. It needs the base in [`../otelcol-base.yaml`](../otelcol-base.yaml) (exporter and extensions) and the files of this pack at `/etc/otelcol-contrib/packs/oracledb-backup/`. The lab Collector configurations stay hand-written. `mise run lint:otelcol` validates the fragment with its base, starts the Collector once with it (a receiver that cannot reach its target is fine, one that cannot start is not), and fails when a lab block differs from it, except in hosts, ports, endpoints, targets, usernames and TLS settings, identity values, and the entries of `ALLOW` in `scripts/check-otelcol-fragments.py`, each with a reason; a lab credential must stay an `${env:...}` reference ([ADR 0005](../../docs/adr/0005-lab-collection-topology-and-packs.md) decision 3).

The same connection variables as the oracledb-dg fragment.

Variables:

| Variable | Meaning | Example |
| --- | --- | --- |
| `OBENHUB_CLUSTER_NAME` | obenhub.cluster.name, unique within the backend (ADR 0006 decision 7) | `pgha` |
| `OBENHUB_ORACLE_DB_UNIQUE_NAME` | db_unique_name; service.instance.id | `CDB19` |
| `OBENHUB_ORACLE_DG_PASSWORD` | its password |  |
| `OBENHUB_ORACLE_DG_PRIVILEGE` | administrative privilege of the sql_query logins, the `DBA PRIVILEGE` option of the data source: `SYSDG` when the variable is unset (a Data Guard pair, the account `C##OBENHUB_DG`), empty for a plain login of `C##OBENHUB_MON` (a database with no standby) | `SYSDG` |
| `OBENHUB_ORACLE_DG_USER` | account of the sql_query receivers, percent-encoded for the URL: `C##OBENHUB_MON` (as `C%23%23OBENHUB_MON`) with an empty privilege | `C%23%23OBENHUB_DG` |
| `OBENHUB_ORACLE_HOST` | listener host; also server.address | `ora-au-lab.lab.local` |
| `OBENHUB_ORACLE_PORT` | listener port; also server.port | `1521` |
| `OBENHUB_ORACLE_SERVICE` | service name the receivers connect to | `CDB19` |
| `OBENHUB_SERVICE_NAMESPACE` | service.namespace of every series | `obenhub-lab` |
