# An Oracle database

The Collector connects to the listener of an Oracle container database (CDB)
and sends to the backend of [the guide's index](index.md). Do step 1 there
(backend) and use this page for the rest: the index's step 2 and its table of
database changes are PostgreSQL's. The page is written from
[`deploy/test/oracle-test.sh`](https://github.com/msavdert/obenhub/blob/main/deploy/test/oracle-test.sh),
which runs this layout; where the test differs from what you would run, the text
says so.

## What the Oracle test proves, and what it does not

The latest run (2026-11-27 13:26 UTC, commit 53f6d15, line with
`"test": "oracle-test"` in `deploy/results/runs.jsonl`) passed in 1013 s
against Oracle AI Database 26ai Free 23.26.4.0.0 in a container with default
settings (ready after 120 s), on a shared box. After a 720 s settle the heartbeat
of the database was in VictoriaMetrics, nothing but `Watchdog` fired and nothing
was pending, the dead-man receiver got
`Watchdog` six times 60 s apart, and 18 panels of the Oracle dashboard had data;
5 are empty by design (below). It does not exercise a database on
another host than a container, the alert log, a standby or broker, a PDB-only
service, 19c, RAC or ASM, a Collector as a host binary with these packs, or
Oracle Linux packages of any kind.

## What you need

- An Oracle container database (a CDB, with PDBs or none), 19c or later,
  and SYSDBA access to its root on the primary. A non-CDB is not covered: the
  accounts are common users (`C##` prefix). The queries of the packs also ran
  as SQL*Plus statements on 19.32, 19.33 and 26ai (23.26.3) primaries of the lab
  on 2026-11-24 ([`packs/oracledb-dg/README.md`](https://github.com/msavdert/obenhub/blob/main/packs/oracledb-dg/README.md),
  "Oracle version"); this page's test is the first run of the Collector
  against a database the lab did not provision.
- `sqlplus` on a host that reaches the database as SYSDBA, or `docker exec` into
  an Oracle container as the test does.
- The listener reachable from the Collector, and the service name of the CDB
  root (`FREE` in the test), not a PDB service: the receiver reads the
  per-container views from the root.
- Only for a Data Guard pair with a mounted standby (section 2): `remote_login_passwordfile`
  EXCLUSIVE or SHARED, because the `SYSDG` account logs in `AS SYSDG`, which
  Oracle checks against the password file (ADR 0008 decision 4). A database with
  no standby needs neither the account nor the password file.
- Memory for what you start. The test refuses to start with less than 4 GiB of
  `MemAvailable` (an assumption, from memory and not checked here: Oracle Free's own limit
  is 2 GiB of RAM for the instance); the Free container used 2.3 GiB in the recorded run.

## 1. The backend

Step 1 of the [index](index.md#1-the-backend), then tell vmalert what you
expect. The shipped `deploy/compose/inventory.yml` expects one PostgreSQL
(`pg-1`) and would alert on its absence; replace the `obenhub.expected_target`
record by the Oracle database (the Collector's own record stays) and reload:

```sh
cd deploy/compose
# in inventory.yml
#   - record: obenhub.expected_target
#     expr: label_set(vector(1), "service.namespace", "obenhub", "service.name", "oracledb",
#                     "obenhub.cluster.name", "main", "service.instance.id", "ORCL",
#                     "obenhub.collector", "otelcol-host-1")
docker compose up -d --force-recreate vmalert
```

`obenhub.cluster.name` and `service.instance.id` are the values of
`OBENHUB_CLUSTER_NAME` and `OBENHUB_ORACLE_DB_UNIQUE_NAME` below. The test writes
the file in place and signals vmalert before the Collector starts; you recreate
vmalert instead, for the reason [the VM page](vm.md#4-the-environment-file) gives.

If the Collector runs as a container on the backend's network, give `tls.sh` the
name `gateway` too, as the [container page](container.md) explains.

## 2. The monitoring user

[`deploy/oracle/monitoring-user.sql`](https://github.com/msavdert/obenhub/blob/main/deploy/oracle/monitoring-user.sql)
creates a profile and one common user. The passwords are read from standard
input by two `ACCEPT` commands, so they are in no command line and no file; they
are 12 to 30 letters and digits (Oracle allows 30, ORA-00972). The second line
is the password of the optional `SYSDG` user; leave it empty on a database with
no standby. On the database host, as the Oracle software owner, from the
repository root:

```sh
printf '%s\n\n' "$MON_PASSWORD" \
  | sqlplus -s -L / as sysdba @deploy/oracle/monitoring-user.sql
```

The test runs the same file inside the container (`docker cp` of the file, then
the same `printf` into `docker exec -i ... sqlplus`) and fails on an error. It
prints `created profile` and `created user` once; a second run prints `reset
password of` (the script is safe to run again). On a terminal the passwords
would be echoed: pipe them in. Input that ends early, a password that is not 12
to 30 letters and digits, or an empty first line stops the script with a non-zero
exit status before any change (shown on a Free container).

| Created | What it holds | Why |
| --- | --- | --- |
| Profile `C##OBENHUB_MON` | `PASSWORD_LIFE_TIME`, grace, reuse time and reuse max all `UNLIMITED` | An expired monitoring password is ORA-28001 at the next login, and the receivers' pooled sessions hide it until they restart (ADR 0008 decision 4, scenario `password-expired`) |
| `C##OBENHUB_MON` | `CREATE SESSION`; `SELECT` on single `V_$`, `DBA_` and `CDB_` views, one `GRANT` each (the oracledb receiver README's list at contrib v0.164.0 and every view the queries of the two packs read), and on `AUDSYS.CDB_UNIFIED_AUDIT_TRAIL`; `CONTAINER_DATA=ALL` | Both the `oracledb` receiver and the `sql_query` receivers log in as this user. No role and no `SELECT ANY`. From the root it sees every container: the test checks that `V$CON_SYSSTAT` and `V$CONTAINERS` count the same containers (3 on Free), and that the user holds no role, no system privilege but `CREATE SESSION` and no password-file entry |
| `C##OBENHUB_DG` (only when the second password is not empty) | `SYSDG` only | Reading a mounted standby, below |

The `sql_query` receivers of the packs (heartbeat, role and open mode,
protection level, fast-start failover state, RMAN, and the account queries over
`DBA_USERS` and `CDB_USERS`: `packs/oracledb-dg/queries.yaml`, `queries-primary.yaml`,
`queries-slow.yaml`, `queries-locks.yaml`, `packs/oracledb-backup/queries.yaml`) log in as
`C##OBENHUB_MON` with a plain login when `OBENHUB_ORACLE_DG_USER` is `C%23%23OBENHUB_MON`
and `OBENHUB_ORACLE_DG_PRIVILEGE` is empty (step 3). Two of their queries cannot
run that way (tested on the Free image of the test): `V$RESTORE_POINT` answers
ORA-01031 to an account with `SELECT` on it but without `SELECT ANY DICTIONARY`,
`SELECT_CATALOG_ROLE` or `FLASHBACK ANY TABLE`, which ADR 0008 decision 4 does not grant, so the guaranteed
restore point series and `OracleGuaranteedRestorePointOld` are missing; and
`V$IR_FAILURE` does not exist on 26ai, so the open data failure count is missing
there, with `SYSDG` too (`OracleDataFailureOpen` cannot fire). Both are logged as an
error by the receiver every collection, and the test lists them and fails on any other.
The grant on `V$SQL` and `V$SQLAREA` lets this user read the text of every
session's statements; a monitoring account that must not see them can drop those two
grants and the one on `V$SQLSTATS`, and the queries over the highest cursor version count, the SQL ids with
several plans and the lock records then fail.

The second user, `C##OBENHUB_DG`, is needed only to read a mounted standby, which
admits only administrative connections: a Data Guard pair, where the standby's
state is read through `SYSDG` (it can stop apply or fail over; the lab accepts that
for this user only, ADR 0008 decision 4). Run the script with a second password,
set `OBENHUB_ORACLE_DG_USER=C%23%23OBENHUB_DG` and leave `OBENHUB_ORACLE_DG_PRIVILEGE`
unset (it defaults to `SYSDG`). The script runs on the primary only: the users
reach the standby through redo, and a `SYSDG` login on the standby is checked
against its password file, which must match the primary's (ADR 0008 decision 4;
the lab's `provision.sh` copies it). The test does not run this variant; the lab does.

To have receivers follow the primary through a failover or switchover, a pair also
needs a database service that runs on the primary only: run
[`deploy/oracle/primary-service.sql`](https://github.com/msavdert/obenhub/blob/main/deploy/oracle/primary-service.sql)
once as `SYS` on the primary and connect the receivers to that service with the
standby's listener as the second address (its header has the data source and the
removal; repoint the Collectors before removing it). The script is for
single-instance databases without Grid Infrastructure; with RAC or Oracle Restart
the service is a clusterware resource, created with `srvctl add service ... -role
PRIMARY` (from the Oracle documentation, not tried here). Mind the identity: the
pack fragments set `service.instance.id` and `server.address` statically, so the pack's
receivers connected to the service label the new primary's data with the old
database after a failover. Only the lab Collector
([`lab/oracle/files/otelcol-obs.yaml`](https://github.com/msavdert/obenhub/blob/main/lab/oracle/files/otelcol-obs.yaml))
takes the identity from the data, in its pipeline `metrics/primary_role`
(`transform/primary_role_in`, `groupbyattrs/primary_role`,
`transform/primary_role_out`); copy that, or keep the receivers pinned to a host.

Keep the `oracledb-backup` receivers pinned, one per database: each database has
its own RMAN history, so a receiver that follows the primary does not see a
backup taken on the standby
([packs/oracledb-backup](https://github.com/msavdert/obenhub/blob/main/packs/oracledb-backup/README.md#backups-on-the-standby)).
The test does not run a pair.

The receiver's `db.server.top_query` event (top statements as log records) is off in the
packs and needs two more grants for `C##OBENHUB_MON` besides `V$SQL`, which the script
gives for the cursor queries: `GRANT SELECT ON SYS.V_$SQL_PLAN_STATISTICS_ALL` and
`SYS.CDB_PROCEDURES` `TO "C##OBENHUB_MON" CONTAINER=ALL`
(receiver README at contrib v0.166.0; without them `ORA-00942`, measured on 2026-12-09). The
lab turns it on: [`lab/oracle/files/otelcol-obs.yaml`](https://github.com/msavdert/obenhub/blob/main/lab/oracle/files/otelcol-obs.yaml)
and the [pack README](https://github.com/msavdert/obenhub/blob/main/packs/oracledb-dg/README.md).

What changes on the database, all of it from that script: the profile, the user
(two with a standby), the grants. No parameter, no restart, no package. What it leaves alone:
the Diagnostics and Tuning Pack views (the packs read none, ADR 0008 decision 6),
ASM, and the receiver's events (query samples, top queries), which are off. The
receiver therefore logs two warnings at start, `CDB_PROCEDURES not readable` and
`CDB_PROCEDURES/CDB_OBJECTS not readable`: those two views are only for the events
([receiver README at v0.165.0](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.165.0/receiver/oracledbreceiver/README.md),
"CDB-root connections"). The test's log shows these two warnings and, as errors,
only the two `sql_query` failures named above.

The users and the grants come from the lab's
[`mon-lib.sh`](https://github.com/msavdert/obenhub/blob/main/lab/oracle/scripts/mon-lib.sh),
which `provision.sh` still runs for the lab. `mise run lint:oracle-user-sql`
(part of `mise run check`) fails when the two grant lists differ.

## 3. The Collector

The files are laid out as [the VM page](vm.md#3-the-files-of-the-packs) lays
them out, with the packs `collector`, `oracledb-dg` and, if you take RMAN
backups, `oracledb-backup`, and the variables in
[`deploy/collector/obenhub-oracle.env.example`](https://github.com/msavdert/obenhub/blob/main/deploy/collector/obenhub-oracle.env.example)
(each variable is explained in the "Collector fragment" table of
`packs/oracledb-dg/README.md`). The fragment of the `oracledb-dg` pack holds the
`oracledb` receiver (30 s), the `sql_query` receivers (15 s; the slow tier 5 m; the
[lock records](https://github.com/msavdert/obenhub/blob/main/packs/oracledb-dg/README.md#lock-records), log records with
masked statement text, 30 s; all with the plain login or `SYSDG` by `OBENHUB_ORACLE_DG_PRIVILEGE`), a TCP
probe of the listener and the alert log reader; the backup fragment adds one
`sql_query` receiver (60 s) over the same connection. Both read their query files
from `/etc/otelcol-contrib/packs/<pack>/`.

The test starts the Collector as a container on the Oracle container's network.
The image is the gateway's, as in the [container page](container.md), and the
packs are copied into a scratch directory:

```sh
OTELCOL_IMAGE="$(sed -n '/^  gateway:/,/^  victoriametrics:/s/^    image: *\(\S*\).*/\1/p' deploy/compose/compose.yaml)"
oc="$(mktemp -d)"
install -d "$oc/packs" "$oc/tls"
cp packs/otelcol-base.yaml "$oc/packs/"
for p in collector oracledb-dg oracledb-backup; do cp -r "packs/$p" "$oc/packs/"; done
cp deploy/collector/otelcol-tls.yaml "$oc/"
cp deploy/collector/obenhub-oracle.env.example "$oc/obenhub.env"
cp deploy/compose/tls/ca.crt deploy/compose/tls/client.crt deploy/compose/tls/client.key "$oc/tls/"
chmod 0600 "$oc/obenhub.env"
# edit $oc/obenhub.env: gateway endpoint, cluster name, db_unique_name, host, service,
# the password (twice: C##OBENHUB_MON is also the user of the sql_query receivers) and the alert log path (in an editor: a password typed in a sed
# command is in the process list)
( umask 077; sed -n "s/^\([A-Z_0-9]*\)='\(.*\)'$/\1=\2/p;t;/^[A-Z_0-9]*=/p" "$oc/obenhub.env" > "$oc/docker.env" )
docker run -d --name otelcol --network <the Oracle container's network> --user "$(id -u):$(id -g)" \
  --env-file "$oc/docker.env" --tmpfs /var/lib/otelcol-contrib:mode=1777 \
  -v "$oc:/etc/otelcol-contrib:ro" "$OTELCOL_IMAGE" \
  --config=/etc/otelcol-contrib/packs/otelcol-base.yaml \
  --config=/etc/otelcol-contrib/packs/collector/otelcol.yaml \
  --config=/etc/otelcol-contrib/packs/oracledb-dg/otelcol.yaml \
  --config=/etc/otelcol-contrib/packs/oracledb-backup/otelcol.yaml \
  --config=/etc/otelcol-contrib/otelcol-tls.yaml
docker network connect obenhub_mon otelcol
```

As a host binary or under systemd the list of `--config` files is the same and
the rest is [the VM page](vm.md) (assumption: not run with these packs). In the
test `OBENHUB_ORACLE_HOST` is `ora`, the network alias of the Oracle container,
`OBENHUB_ORACLE_SERVICE` is `FREE`, `OBENHUB_ORACLE_DB_UNIQUE_NAME` is `FREE` and
`OBENHUB_CLUSTER_NAME` is `free`. The user name of the `sql_query` receivers is
percent-encoded in the data source URL (`C%23%23OBENHUB_MON`); the one of the
`oracledb` receiver is not (`C##OBENHUB_MON`).

Two things the test does not do. The alert log reader needs the Collector on the
database host: the log is a file (in the image, `-rw-r----- oracle:oinstall`, so
the Collector's user needs the `oinstall` group or a copy), and in the test it is
inside the Oracle container, so `OBENHUB_ORACLE_ALERT_LOG` points at a path that
does not exist and no Oracle log reaches VictoriaLogs. The host dashboard and the
journald logs of the [VM page](vm.md) are not part of this page's layout (the
`host` pack is a separate fragment).

## 4. What you should see

[Step 4 of the index](index.md#4-what-you-should-see) applies with these
differences. The wait is the longest `for:` of 10 minutes or less of the `collector`
and `oracledb-dg` rules plus 120 s: 720 s (`OracleCollectionIntervalTooLong`, 10 m);
three `oracledb-dg` rules wait longer and are not waited for (`OracleStandardViolated`
30 m, `OracleInvalidObjects` 1 h, `OracleStaleStatistics` 26 h). The rule
`OracleBackupMissing` (30 m) is not waited for, see the table below.

1. The heartbeat is one series (the instance id is your `db_unique_name`):

   ```sh
   curl -fsS http://127.0.0.1:8428/api/v1/query \
     --data-urlencode 'query=count(last_over_time({__name__="oracledb.collection.heartbeat","service.instance.id"="ORCL","obenhub.cluster.name"="main"}[2m]))' \
     | jq -r '.data.result[0].value[1]'
   ```

2. Only `Watchdog` fires and nothing is pending, and `Watchdog` reaches the
   dead-man receiver every 60 s: the two commands of the index, unchanged.
3. The dashboard "Oracle Data Guard" (uid `obenhub-oracle-dg`) is provisioned
   from `packs/oracledb-dg/dashboards/oracle-dg.json`. The test runs every panel
   query through Grafana; from the repository root:

   ```sh
   scripts/check-panels.sh packs/oracledb-dg/dashboards/oracle-dg.json \
     http://127.0.0.1:3000 deploy/compose/.env
   ```

## Which signals need a standby, a broker or RMAN

On a database with none of them the packs stay quiet by design. The test
records the first column below as empty panels, and every alert of the pack stayed
inactive.

| Signal | On a single database | Source |
| --- | --- | --- |
| Transport and apply lag, lag data age, redo apply running, missing logs | No series: the queries return rows on a standby only. Panels "Standby lag", "Lag data age", "Redo apply running" and "Redo apply and archive gap" are empty; `OracleStandbyApplyStopped`, `OracleStandbyLag`, `OracleStandbyDataStale`, `OracleStandbyLagUnknown` and `OracleRedoGap` cannot fire | `packs/oracledb-dg/queries.yaml` comments; test run |
| Protection level | Series present, value 0: on the Free image the protection mode and level are both `MAXIMUM PERFORMANCE`, so `OracleProtectionDegraded` stays quiet | test run: the series `oracledb.dataguard.protection.degraded` is asserted to be 0, labels read in a debug run |
| Fast-start failover | Series present: `status` `DISABLED`, `enabled` 0, `observer_present` 0, `synchronized` 0. The two FSFO alerts need `enabled` 1 and so cannot fire | test run |
| Redo destinations | One series for the local destination (`VALID`, no gap); a remote destination appears when one is configured | test run |
| RMAN backup age and failure, `OracleBackupStale`, `OracleBackupFailed` | Series appear after the first completed RMAN job of the database (a physical standby reports its own, none while it has run none). **Without one, `OracleBackupMissing` fires 30 minutes after the first heartbeat of a primary**: that is the rule working, and it is the one alert a fresh database will show. The test takes one online `backup database` before the Collector starts and asserts that the rule's own expression returns nothing | `packs/oracledb-backup/rules.yml`; test run |
| Base backup age, `OracleBackupBaseStale` | A series from the first collection of a primary; a file without a level 0 or full backup counts from its creation, which on a database made from a template can be years. The alert waits for a database backup, so a database that was never backed up is `OracleBackupMissing`'s alone; one that takes only level 1 incrementals fires it. An account made by an earlier `monitoring-user.sql` needs the script again, for the grants on `V_$BACKUP_DATAFILE` and `V_$RMAN_STATUS` (without the second the backup age and failed series disappear) | [packs/oracledb-backup](https://github.com/msavdert/obenhub/blob/main/packs/oracledb-backup/README.md#base-backup-age) |
| Restore validation, `OracleRestoreValidationFailed`, `OracleRestoreValidationStale` | No series until a `RESTORE DATABASE VALIDATE` has run on the database; `BACKUP VALIDATE` and `VALIDATE` do not count. The age alert needs `obenhub.restore_validation_age.limit` recorded by the site; with it and no validation on record it fires after 30 minutes. A restore test on another host is not seen | [packs/oracledb-backup](https://github.com/msavdert/obenhub/blob/main/packs/oracledb-backup/README.md#restore-validation) |
| Recovery area | No series when `db_recovery_file_dest` is unset (the Free image leaves it unset): the panel "Recovery area used, reclaimable counted as free" is empty and `OracleRecoveryAreaFull` and `OracleRecoveryAreaNearlyFull` cannot fire | `packs/oracledb-backup/queries.yaml`; test run |
| Refused logins of a locked account, `OracleLockedAccountLogins` | No series until a login is refused with ORA-28000 | [runbook](../../runbooks/oracledb-dg.md#oraclelockedaccountlogins) |
| Sessions against `SESSIONS_PER_USER`, `OracleUserSessionsNearLimit` | No series while no account that Oracle does not maintain has a numeric limit above 1, or with `RESOURCE_LIMIT` `FALSE`. An account made by an earlier `monitoring-user.sql` needs the script again, for the grant on `CDB_PROFILES` (without it a plain login logs ORA-00942 for this query) | [runbook](../../runbooks/oracledb-dg.md#oracleusersessionsnearlimit) |
| Alert log | Not run in the test, see step 3 | |

## Limits

- A CDB on its primary, one database per Collector process (the pack README).
  A standby, a pair, RAC, ASM, a non-CDB and a PDB-only connection are not
  covered here; the lab covers the CDB19 pair (`lab/oracle/README.md`).
- On RAC the packs can mislead, not only miss things. This is read from their
  SQL and Oracle's 19c documentation; it was never run on RAC. The next three points are about it.
- Every query reads `V$` views, none a `GV$` view. `V$SESSION`, `V$SQL` or
  `V$SYSTEM_EVENT` describe
  [the instance the Collector is connected to](https://docs.oracle.com/en/database/oracle/oracle-database/19/racad/monitoring-performance.html),
  so sessions, lock waits and load on the other instances are not seen, and
  a low value does not speak for the database.
- No metric of the packs' queries names the instance it was read from (the
  redo metrics carry a thread number). Through a SCAN or load-balanced
  service a reconnect can move the readings to another instance under the
  same labels.
- `OracleStandbyApplyStopped` can raise a false critical on a RAC standby.
  Redo apply runs
  [on one instance by default](https://docs.oracle.com/en/database/oracle/oracle-database/19/sbydb/configuring-data-guard-standby-databases-in-oracle-RAC.html),
  and the query counts the managed recovery process in
  `V$DATAGUARD_PROCESS`. Its reference page does not say so, but as a `V$`
  view it should show the connected instance's processes only: 0 on any
  other instance. The `apply lag` of `V$DATAGUARD_STATS` is
  [relevant only to the applying instance](https://docs.oracle.com/en/database/oracle/oracle-database/19/refrn/V-DATAGUARD_STATS.html)
  as well.
- The Oracle test ran Collector 0.165.0, the gateway's image. The lab's own
  Oracle Collectors are pinned to 0.167.0 (ADR 0008; `lab/pgha/versions.sh`).
- `oracledbreceiver` metrics are alpha (ADR 0008 context); the packs are tested
  on the metrics of v0.164.0 and the test saw them on v0.165.0.
- The monitoring passwords are in the Collector's environment file `obenhub.env` and in `docker.env`, both mode 0600, and the container runs as the user who owns them (`--user`), so nothing is made world-readable; the client key is copied with the mode `tls.sh` gave it (0600).

## Licence of the test image

`mise run deploy:oracle-test` pulls `container-registry.oracle.com/database/free`
by digest (Oracle AI Database 26ai Free, image label version 23.26.0, the
database reports 23.26.4.0.0), for the test only. The repository neither ships
nor redistributes it. Its terms are the Oracle Free Use Terms and Conditions,
which the image carries at `/licenses/license.txt` and Oracle publishes at
[oracle.com/downloads/licenses/oracle-free-license.html](https://www.oracle.com/downloads/licenses/oracle-free-license.html)
(read 2026-11-27): it grants internal use for developing, testing, prototyping and
demonstrating. It is a database the test runs against, like the Oracle
Database of the lab ([ADR 0008](../../adr/0008-oracle-lab-scope.md)), not
a dependency of what the repository ships ([ADR 0004](../../adr/0004-licence-policy.md)).
Your own Oracle database has your own licence.

## 5. Take it down

The backend: [step 5 of the index](index.md#5-take-it-down). The Collector:
`docker rm -f otelcol` (and `rm -rf "$oc"`). On your database the user (or users) and the
profile stay until you drop them; the test's database is a throwaway container
and goes with it.

## Run the test yourself

```sh
mise run --skip-tools deploy:oracle-test
```

Needs Docker, `jq`, `curl`, `openssl`, 4 GiB of free memory and a pull of a
6.7 GB image on the first run; takes about 25 minutes and is not part of
`mise run check`. It appends a line to `deploy/results/runs.jsonl` and prints a
final `oracle-test: PASS in <n>s, ...` line; set `ORACLE_TEST_EVIDENCE=0` to skip
the line.
