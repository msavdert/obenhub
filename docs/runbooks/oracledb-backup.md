# Oracle backup pack runbook

One section for each alert of `packs/oracledb-backup/rules.yml` that a lab scenario fires; the other alerts are only in the [generated reference](../reference/oracledb-backup-pack-alerts.md). Each section gives what the alert means, the query or command to run first with the file it comes from, and the scenarios that fire it (scripts in `lab/<lab>/scenarios/`) with the latest passing run, named by its `suite` field in `lab/<lab>/results/runs.jsonl`.

## OracleBackupStale

The newest completed RMAN job of a kind (database or archivelog) that any database of the cluster has reported is older than the tolerated age (26 h by default). The alert is per cluster: each database, primary or physical standby, reports the jobs of its own control file, and the rule takes the newest of the members' last readings (28 h window), so backups taken on the standby count and a switchover does not fire it, see `packs/oracledb-backup/README.md`, sections "Backups on the standby" and "Backup age across a switchover". A site that backs up on both is not told that one of the two stopped. The alert needs the cluster to be observed, an open primary in the last 15 minutes (Data Guard pack, as for `OracleBackupMissing`): while the pair or its Collector is down for longer it resolves, and it fires again after the recovery if the age is still over the limit. A series that vanishes on a database that used to report (the backup query failing, cron or the script missing), with no newer backup on another member, fires it once the last reading, extrapolated, passes the limit (archived log about 5 h, database about 26 h after the last reading). After 28 h the reading is forgotten: the database kind is then `OracleBackupMissing`'s (an open primary and no database backup series from any member in 28 h, after 30 minutes), the archived log kind is not covered by any rule; when another member still reports an older backup, this alert goes on instead. Reference: [OracleBackupStale](../reference/oracledb-backup-pack-alerts.md#oraclebackupstale).

Look first: On the database that takes the backups (primary or mounted standby), and on the other database of the cluster when it took them within the last day.

```sql
SELECT session_key, input_type, status, start_time, end_time
FROM v$rman_backup_job_details
ORDER BY start_time DESC FETCH FIRST 10 ROWS ONLY;
```

The `oracledb.backup.*` queries of `packs/oracledb-backup/queries.yaml`, listing jobs instead of one row per kind. `COMPLETED` and `COMPLETED WITH WARNINGS` count as completed there.

Seen in the lab:

- oracle: `backup-stale` (run started `2026-11-15T07:15:34.145Z`, no suite)

## OracleBackupFailed

The most recent finished RMAN job of a kind on the database named by `service.instance.id` failed and no later job of that kind has succeeded there. For a standby (Data Guard pack, `oracledb.database.primary` 0) the alert is quiet once the database has not been primary for 10 minutes and a database of the cluster has completed a backup of the same kind since the failed job: a failure left from the time it was primary, or one the primary has covered. So a standby's alert means that nothing of that kind has completed anywhere in the cluster since; on a site that backs up on the standby only, that is the normal sign of a failed backup. A primary's failed job is never quieted. Without the Data Guard pack or without `obenhub.cluster.name` nothing is quieted. With backups on both databases, a standby failure followed within the hold by a good job of the primary is never alerted. Reference: [OracleBackupFailed](../reference/oracledb-backup-pack-alerts.md#oraclebackupfailed).

Look first: On that database, as `SYSDBA` or `SYSDG` (the view answers on a mounted standby).

```sql
SELECT session_key, input_type, status, start_time, end_time
FROM v$rman_backup_job_details
ORDER BY start_time DESC FETCH FIRST 10 ROWS ONLY;
```

The `oracledb.backup.*` queries of `packs/oracledb-backup/queries.yaml`, listing jobs instead of one row per kind. A status `FAILED` or `COMPLETED WITH ERRORS` on the newest row is the alert's condition.

Seen in the lab:

- oracle: `backup-failed` (suite `oracle-20261119T153131Z-4ac9423`)

## OracleRecoveryAreaFull

More than 85 % of the recovery area limit of a database is in use after counting reclaimable space as free, for 10 minutes (warning); both databases of a pair are read, `service.instance.id` names the one. Oracle's own words: "The database issues a warning alert when reclaimable space is less than 15% and a critical alert when reclaimable space is less than 3%" (19c Backup and Recovery User's Guide, [Responding to a Full Fast Recovery Area](https://docs.oracle.com/en/database/oracle/oracle-database/19/bradv/maintaining-rman-backups.html)). The guide does not name what the percentage is of; the rule reads it as a share of the limit. In the lab Oracle's own message gave the same figure ("is 97.99% used" of 8473542656 bytes, 2026-12-31) with nothing reclaimable, so how it counts reclaimable space is still an assumption. Reference: [OracleRecoveryAreaFull](../reference/oracledb-backup-pack-alerts.md#oraclerecoveryareafull).

Look first: On that database, as `SYSDBA` or `SYSDG` (both views answer on a mounted standby).

```sql
SELECT name, ROUND(space_limit / 1048576) AS limit_mb, ROUND(space_used / 1048576) AS used_mb, ROUND(space_reclaimable / 1048576) AS reclaimable_mb FROM v$recovery_file_dest;
SELECT file_type, percent_space_used, percent_space_reclaimable, number_of_files FROM v$recovery_area_usage ORDER BY percent_space_used DESC;
```

The first reads the view that `packs/oracledb-backup/queries.yaml` reads. Oracle's warning is also in the alert log and in `DBA_OUTSTANDING_ALERTS`; that view needs an open database (ORA-01219 on the mounted standby of the lab, read 2026-12-31).

The guide's choices for a full area with nothing eligible for deletion (same section):

- add disk space and raise `DB_RECOVERY_FILE_DEST_SIZE`;
- move backups to tape or other tertiary storage (`BACKUP RECOVERY AREA`, which does not include flashback logs) and then delete them from the area;
- if files were removed with an operating system command, run `CROSSCHECK` and `DELETE EXPIRED`;
- drop guaranteed restore points that are not needed (`SELECT name, guarantee_flashback_database, storage_size FROM v$restore_point;`, and [OracleGuaranteedRestorePointOld](oracledb-dg.md#oracleguaranteedrestorepointold));
- review the backup retention policy and, with Data Guard, the archived log deletion policy (RMAN `SHOW ALL`).

Do not: delete files with an operating system command to make room. The database is not aware of the freed space, so `SPACE_USED` does not fall until `CROSSCHECK` and `DELETE EXPIRED` have run.

On a standby: its area fills with the logs it receives, and they become reclaimable only as its own archived log deletion policy says. In the lab `CDB19_STBY` once held the primary's policy (`BACKED UP 1 TIMES`) and stood at 85 % with nothing reclaimable until the policy was converged ([lab/oracle](https://github.com/msavdert/obenhub/blob/main/lab/oracle/README.md), section "Backups"). What a full area does to a standby has not been run in the lab.

Not seen: the limit is not the disk, so a filesystem or disk group that fills under the area does not move this ratio (the Host pack watches filesystems). A database with no recovery area configured has no series. There is no forecast: an area that goes from below the threshold to full within the hold is reported by what fails, not by this alert.

When the collection fails: the three series come from their own `sql_query` receivers (`lab/oracle/files/otelcol-obs.yaml`). When the query fails the series end and a firing alert resolves, which does not mean that space was freed; no alert of this pack reports the failed query. Read the Collector's journal.

Seen in the lab:

- oracle: `recovery-area-full` (suite `oracle-20261231T042812Z-5d3066c`, delivered after 685 s, 600 s of it the hold; Oracle's own ORA-19815 was in the alert log and in `DBA_OUTSTANDING_ALERTS`)

## OracleRecoveryAreaNearlyFull

More than 97 % of the limit is in use after counting reclaimable space as free, for 3 minutes (critical): the level of Oracle's critical alert, read the same way as the warning's. It fires beside [OracleRecoveryAreaFull](#oraclerecoveryareafull), on purpose, and comes first when the area fills fast. The guide: the database "continues to consume space in the fast recovery area until there is no reclaimable space left", then ORA-19809 and ORA-19804. In the lab the primary's archiver then stops (scenario `archiver-stuck`), which [OracleRedoDestinationInvalid](oracledb-dg.md#oracleredodestinationinvalid) and [OracleRedoArchivalRequired](oracledb-dg.md#oracleredoarchivalrequired) report. Reference: [OracleRecoveryAreaNearlyFull](../reference/oracledb-backup-pack-alerts.md#oraclerecoveryareanearlyfull).

Look first: whether the archiver still works, then the two queries of [OracleRecoveryAreaFull](#oraclerecoveryareafull).

```sql
SELECT dest_id, status, error FROM v$archive_dest WHERE dest_id = 1;
```

The ratio can overstate how close that is. It counts as used the flashback logs that are not reported reclaimable: on 2026-12-31, with no restore point, `V$RECOVERY_AREA_USAGE` showed `FLASHBACK LOG` 8.79 % used and 3.91 % reclaimable on `CDB19`, 6.84 % and 1.95 % on `CDB19_STBY`. The guide says that flashback logs not needed for a guaranteed restore point are deleted to gain space for other files, and that a guaranteed restore point forces them to be kept. So the alert can fire while archiving would still go on, and what is lost then is how far back the database can flash back. To see it:

```sql
SELECT file_type, percent_space_used, percent_space_reclaimable FROM v$recovery_area_usage WHERE file_type = 'FLASHBACK LOG';
SELECT name, guarantee_flashback_database, storage_size FROM v$restore_point;
SELECT COUNT(*) AS files, ROUND(SUM(bytes) / 1048576) AS mb FROM v$flashback_database_logfile;
SELECT oldest_flashback_time, retention_target FROM v$flashback_database_log;
```

The choices, what not to do, the standby's case and what is not seen are those of the warning; here there is little time for the slow ones.

Seen in the lab:

- oracle: `recovery-area-full` (suite `oracle-20261231T042812Z-5d3066c`, delivered 265 s after the limit was lowered; the archiver kept running, and the database had deleted 4 of 9 flashback logs, so the flashback window shrank)
