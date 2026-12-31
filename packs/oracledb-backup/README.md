# Oracle RMAN backup pack

`queries.yaml` reads the RMAN job history and the recovery area on both
databases of a Data Guard pair; `rules.yml` holds the age, failure, missing-backup
and recovery-area alerts, unit-tested in `tests/`
(`mise run lab:oracle:rules-test`).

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
(`sql_query/primary_backup`, `sql_query/primary_host_backup`,
`sql_query/standby_backup` in `lab/oracle/files/otelcol-obs.yaml`): a backup age moves in minutes.
In the lab `sql_query/primary_backup` follows the primary through the role service
(`deploy/oracle/primary-service.sql`) and carries the job series only; the recovery
area belongs to a database, so it is read on each host by `sql_query/primary_host_backup`
and `sql_query/standby_backup`, whose `oracledb.backup.*` series the lab drops
(`primary_backup` already has them). The rules
read these series as instant values, with no window shorter than the interval,
so a window holds at least two collections. The collection interval of the role series (`oracledb.database.primary` and `.open`, 15 s) must stay well under 15 minutes: `OracleBackupStale` is gated on an open primary in the last 15 minutes, and a longer interval would let the gate empty between samples and the alert flap. `OracleBackupMissing` reads the
role from `oracledb.database.primary` of the Data Guard pack, which is
collected every 15 s, with `[1m]`. The interval check of the pair is
`OracleCollectionIntervalTooLong` in `packs/oracledb-dg`.

## Backup age across a switchover

`oracledb.backup.age` comes from the primary only, from the RMAN history in its
own controlfile. After a switchover the new primary's controlfile has no record
of the backups taken on the old one, because the lab has no recovery catalog.
Oracle says the same: "It is not sufficient to use only the control file as the
RMAN repository because the primary database has no knowledge of backups taken
on the standby database", and that backups of a physical standby and of the
primary are usable on the other ("you can back up a tablespace on a physical
standby database and restore and recover it on the primary database. Similarly,
you can back up a tablespace on a primary database and restore and recover it on
a physical standby database"; "Backups of standby control files and nonstandby
control files are interchangeable"), Oracle Database 26ai Data Guard Concepts
and Administration, "Using RMAN to Back Up and Restore Files"
(docs.oracle.com/en/database/oracle/oracle-database/26/sbydb/using-RMAN-in-oracle-data-guard-configurations.html,
read 2026-12-18; the 19c page was not read, so for 19c the statement is an
assumption). Backups of a logical standby are not usable at the primary; the
pack covers physical standbys.

So `OracleBackupStale` is per cluster and kind and reads the newest backup that
any database of the cluster has reported (rule comment in `rules.yml`). The
window of 28 h that remembers a database that stopped being primary must stay
above the largest `obenhub.backup_age.limit`. `OracleBackupStale` needs the Data Guard pack (an open primary in the last 15 minutes) so that a vanished series on a live primary still fires it, and stays quiet for a cluster that is no longer observed. `OracleBackupMissing` is per cluster too: it fires when
the cluster has an open primary and no database of it has reported a completed
database backup in the same 28 h, so a newly promoted primary does not raise it.
Both rules use `obenhub.cluster.name` as the key and `service.instance.id` for
a series without it, so standalone databases are never merged.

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
