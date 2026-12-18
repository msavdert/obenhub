# Oracle backup pack runbook

One section for each alert of `packs/oracledb-backup/rules.yml` that a lab scenario fires; the other alerts are only in the [generated reference](../reference/oracledb-backup-pack-alerts.md). Each section gives what the alert means, the query or command to run first with the file it comes from, and the scenarios that fire it (scripts in `lab/<lab>/scenarios/`) with the latest passing run, named by its `suite` field in `lab/<lab>/results/runs.jsonl`.

## OracleBackupStale

The newest completed RMAN job of a kind (database or archivelog) that any database of the cluster has reported is older than the tolerated age (26 h by default). The alert is per cluster: after a switchover the new primary's controlfile does not know the backups of the old one, so the rule keeps the last reading of each member (28 h window) and takes the newest, see `packs/oracledb-backup/README.md`, section "Backup age across a switchover". The alert needs the cluster to be observed, an open primary in the last 15 minutes (Data Guard pack, as for `OracleBackupMissing`): while the pair or its Collector is down for longer it resolves, and it fires again after the recovery if the age is still over the limit. A series that vanishes on a primary that used to report (the backup query failing, cron or the script missing) fires it once the last reading, extrapolated, passes the limit (archived log about 5 h, database about 26 h after the last reading). After 28 h the reading is forgotten: the database kind is then `OracleBackupMissing`'s (an open primary and no database backup series from any member in 28 h, after 30 minutes), the archived log kind is not covered by any rule. Reference: [OracleBackupStale](../reference/oracledb-backup-pack-alerts.md#oraclebackupstale).

Look first: On the primary, and on the other database of the cluster when it was primary within the last day.

```sql
SELECT session_key, input_type, status, start_time, end_time
FROM v$rman_backup_job_details
ORDER BY start_time DESC FETCH FIRST 10 ROWS ONLY;
```

The `oracledb.backup.*` queries of `packs/oracledb-backup/queries.yaml`, listing jobs instead of one row per kind. `COMPLETED` and `COMPLETED WITH WARNINGS` count as completed there.

Seen in the lab:

- oracle: `backup-stale` (run started `2026-11-15T07:15:34.145Z`, no suite)

## OracleBackupFailed

The most recent finished RMAN job of a kind failed and no later job of that kind has succeeded. Reference: [OracleBackupFailed](../reference/oracledb-backup-pack-alerts.md#oraclebackupfailed).

Look first: On the primary.

```sql
SELECT session_key, input_type, status, start_time, end_time
FROM v$rman_backup_job_details
ORDER BY start_time DESC FETCH FIRST 10 ROWS ONLY;
```

The `oracledb.backup.*` queries of `packs/oracledb-backup/queries.yaml`, listing jobs instead of one row per kind. A status `FAILED` or `COMPLETED WITH ERRORS` on the newest row is the alert's condition.

Seen in the lab:

- oracle: `backup-failed` (suite `oracle-20261119T153131Z-4ac9423`)
