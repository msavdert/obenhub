# pgBackRest pack runbook

One section for each alert of `packs/pgbackrest/rules.yml` that a lab scenario fires; the other alerts are only in the [generated reference](../reference/pgbackrest-pack-alerts.md). Each section gives what the alert means, the query or command to run first with the file it comes from, and the scenarios that fire it (scripts in `lab/<lab>/scenarios/`) with the latest passing run, named by its `suite` field in `lab/<lab>/results/runs.jsonl`.

## PgBackRestBackupStale

The last completed backup of a stanza is older than the tolerated age (26 h by default). Reference: [PgBackRestBackupStale](../reference/pgbackrest-pack-alerts.md#pgbackrestbackupstale).

A full backup that takes longer than the usual one makes the age pass the limit every time it runs: with daily backups and a weekly full of 4 hours, the age when the full ends is 24 h + 4 h minus what the day before's backup took, about 28 h. The alert is held back while a backup runs, for at most 4 hours past the limit (30 h by default), so a hung backup still fires. A backup that starts, or is tried again, while the alert fires inside those 4 hours resolves it; when it ends without success the alert comes back, so a "resolved" alone does not say that a backup completed. This works only where the exporter runs on the host of the backup with its lock-path: pgBackRest reports only a lock of the system where `info` runs (`src/command/info/info.c` at `release/2.60.0`), and the exporter's `pgbackrest_stanza_backup_lock_status` (v0.25.0) also reads 1 during `expire` and `stanza-*`. It was not seen at 1 in a lab: the slice1 exporter is a container of its own. Where the exporter cannot see the lock, set the series `obenhub.backup_age.limit` (seconds) above the longest age a healthy schedule reaches, for example `vector(108000)` for the schedule above.

Look first: As the postgres user where pgBackRest runs.

```bash
pgbackrest --stanza=slice1 info
```

From `pgbr` in `lab/slice1/scenarios/lib.sh` (the stanza is the lab's; `--output=json` there is for the harness).

`info` does not list a backup that failed: its reason is an ERROR entry of the backup's log file, in the log store as `service.name:=pgbackrest` where the pack's log add-on (`packs/pgbackrest/otelcol-log.yaml`) is installed.

Seen in the lab:

- slice1: `backup-stale` (suite `slice1-20261118T134118Z-37e22f2`)

## PgBackRestBackupChecksumError

The last backup found pages whose checksum does not match; the backup still completes, so the stale alert stays silent. Reference: [PgBackRestBackupChecksumError](../reference/pgbackrest-pack-alerts.md#pgbackrestbackupchecksumerror).

Look first: pgBackRest info and the backup log.

```bash
pgbackrest --stanza=slice1 info
grep 'invalid page checksum found' /var/log/pgbackrest/slice1-backup.log
```

`pgbr()` in `lab/slice1/scenarios/lib.sh` runs pgBackRest inside the primary container as the postgres user, and the log path is a path inside that container (the message and path are from `lab/slice1/scenarios/backup-checksum-error.sh`).

Seen in the lab:

- slice1: `backup-checksum-error` (suite `slice1-20261118T134118Z-37e22f2`)
