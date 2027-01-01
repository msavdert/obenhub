# lab/oracle

The Oracle lab of [ADR 0008](../../docs/adr/0008-oracle-lab-scope.md). What
runs is the database side of the first slice, the `CDB19` Data Guard pair,
its Collector configuration, the backend the Collector pushes to and the fault
scenarios in `scenarios/` (below). The full suite
`oracle-20261216T163536Z-1bfb12e` (commit `1bfb12e`) passed 42 of 42 on
2026-12-17; its records are in [results/runs.jsonl](results/runs.jsonl).

## Prerequisites

The [Build](#build) scripts below, written from the owner's runbooks, built
the databases of the lab from three blank clones on 2026-11-30. Copy `pair.example.sh` and `gateway.example.sh` to `pair.sh` and
`gateway.sh` in this directory and edit them (your names and addresses;
untracked, the scripts stop without them). The scripts expect, as `pair.sh`
names them:

- ssh aliases `ora-au-lab`, `ora-dg-stby`, `ora-dg-obs` from this box, a user
  with passwordless sudo, the `oracle` OS user owning the Oracle homes;
- `CDB19` (19.33, open, primary) on `ora-au-lab` and `CDB19_STBY` (mounted,
  physical standby) on `ora-dg-stby`, one broker configuration with
  fast-start failover, SIDs listed in `/etc/oratab`, the listeners on port
  1521 under the `lab.local` names;
- a 19c Oracle home on `ora-dg-obs` (the observers'), used to check logins;
- Docker on this box for the backend, and `ora-dg-obs` able to reach this box
  at `GATEWAY_IP` of `gateway.sh` (assumption: the lab LAN address).

What the repository sets up, in this order, before the scenarios:

1. `scripts/provision.sh` (below): the common users `C##OBENHUB_MON` and
   `C##OBENHUB_DG` on `CDB19` and the gitignored `lab/oracle/.env` with
   `ORA_MON_PASSWORD` and `ORA_DG_PASSWORD` (random values from
   `lab/scripts/gen-env.sh`, not 1Password references);
2. `mise run lab:oracle:mon:up`, the backend and the PKI;
3. `mise run lab:oracle:collector`, otelcol-contrib 0.167.0 on the three VMs
   (`OTELCOL_VERSION` in `lab/pgha/versions.sh`);
4. `mise run lab:oracle:rman`, the RMAN jobs the backup alerts read.

## Build

`build/build.sh` ([build/](build)) takes three blank Oracle Linux 9 VMs to the
state the prerequisites above describe and stops where `scripts/provision.sh`
starts. It runs from this box over ssh; every phase reads the live state first
and does only what is missing. A run stopped between steps, or inside one of
the steps that are written to resume (a swap resize, the broker
configuration, flashback on the standby, the observer units, the listener
entries, a database DBCA finished but whose post-processing was cut), is resumed by
running it again. These are not resumed and stop the build with BLOCKED until
you clean up by hand: a failed or killed DBCA (files under `/u02/oradata/<SID>`
or a running instance that is not in `/etc/oratab`), a half-made LVM setup (a
disk with a signature, a physical volume or a volume group but no mounted
filesystem), and a half-installed Oracle home (a directory without
`bin/sqlplus`: `autoupgrade -clear_recovery_data`, remove it, rerun). A probe
that gets no answer (ssh or sudo failing, an empty reply) is BLOCKED too, never
read as "nothing there". The build of 2026-11-30 and the plan of 2026-12-01
ran against a live broker; whether every `dgmgrl` output string the build
matches (`Configuration Status:`, `Intended State:`) was read there is not
checked.

Needs:

- three fresh full clones of the cloud-init template (user `opc` with
  passwordless sudo, static IP, ssh aliases of `pair.sh`): `ora-au-lab` with
  4 vCPU, 16 GB RAM, blank Proxmox disks `scsi1` (120 GB, `/u01`) and `scsi2` (100 GB, `/u02`);
  `ora-dg-stby` 4 vCPU, 12 GB, `scsi1` 80 GB and `scsi2` 80 GB; `ora-dg-obs` 2 vCPU,
  4 GB, `scsi1` 40 GB only (found by `/dev/disk/by-id`, not `sdX`). Root disk 60 GB on the first two (37 GB, the
  template's size, on `ora-dg-obs`): the build grows the `vg_main` partition
  to the end of the disk, the swap volume to the RAM size (at most 16 GB),
  and gives the rest to `lv_root`. `lv_root` takes all free space, so raising
  the RAM of a built VM later blocks the swap step (nothing is left for the
  larger swap volume).
- the installation media in `MEDIA_DIR` on this box (default
  `~/oracle-media`, never in git): `db1933/` (19.33 gold image, its patches,
  `patches_info.json`, `autoupgrade.jar`), `db26/` (23.26.3) and `remote.sha256`
  (`sha256sum` format, paths relative to `MEDIA_DIR`). They come from one
  AutoUpgrade `-patch -mode download` run with My Oracle Support credentials,
  outside the build. The build copies them to `/u01/stage/software` on the VMs,
  checks the sha256 and runs `create_home` with `download=NO`.
- the database admin password (SYS, SYSTEM, PDB admin, observer wallet) in
  1Password: item `obenhub-oracle-dba`, field `password`, vault `dotfiles`
  (`OP_DBA_PW_REF`, default `op://dotfiles/obenhub-oracle-dba/password`, in
  `build/config.sh`). It must resolve for this box with `op read` and have 16
  or more characters of letters, digits, `_` and `#`, a letter first (it
  travels through `printf`, stdin and RMAN connect strings).
  It reaches a VM on the stdin of ssh and lives there only in a shell variable:
  not in argv, not in an environment variable, not in a file or a log.
- `pair.sh` as above and `cp build/config.example.sh build/config.sh` (addresses,
  memory, versions, media).

```sh
mise run lab:oracle:build -- all --plan   # read-only: per host and step "done", "would do ..." or "BLOCKED"
mise run lab:oracle:build -- all          # or one phase: host media homes listener dbca dgprep standby broker observer autostart
```

What it builds: host preparation (names, packages, LVM `/u01` and `/u02`,
root partition grown to the disk, swap, directories, firewall, the lab
port range); one 19c home per VM and a
26ai home on `ora-au-lab`, all from gold images; the listeners with static
`_DGMGRL` entries; `CDB19`, `CDB19B` and `CDB26` (DBCA, archivelog, FRA
20 GB); the primary prerequisites, RMAN duplicate to `CDB19_STBY` and
`CDB19B_STBY`, one broker configuration `dgconfig` per pair in MaxAvailability
with fast-start failover; the wallet and the two observers; in every home's
`network/admin`, links to the Net files in the shared `$ORACLE_BASE/network/admin`, so an
instance started without `TNS_ADMIN` still resolves its `LOCAL_LISTENER` and
broker aliases; `oracle-db.service`.

- One 19c home, `19.0.0/dbhome_1` at 19.33, on every VM. The lab that ran the
  suites has a second one (`dbhome_2`, `CDB19` and `CDB19_STBY` run from it)
  and `CDB19B` on 19.32; the build puts all four 19c databases on 19.33.
- It fails closed: it never touches a disk with a partition, a signature or a
  physical volume; a `/u01` or `/u02` that is already mounted is accepted only
  when it is the expected `vg_u01/lv_u01` (`vg_u02/lv_u02`) with a UUID line in
  `fstab`, anything else is BLOCKED. It never runs DBCA for a SID in
  `/etc/oratab` or while a DBCA runs, and never duplicates onto a standby SID
  that is in `/etc/oratab` or has a running instance or files. A probe that
  cannot run (ssh or sudo failing) is BLOCKED too, never read as "absent". A
  home of another version is BLOCKED, not patched in place. After a failed
  duplicate it prints the cleanup to run by hand.
- Steps run one after another, DBCA detached and polled (never under a
  timeout). `--plan` changes nothing: a changing remote call stops the program
  in plan mode (`build/lib.sh`). `mise run lab:oracle:build:test` runs the
  plan and some apply guards against a fake `ssh`.

## Provision

`scripts/provision.sh` creates the monitoring profile and the two common
users on the primary (ADR 0008 decision 4), copies the primary's password
file to the standby when the two differ, and checks every login from
`ora-dg-obs`. It creates `.env` (gitignored) with the passwords on first use.
A rerun creates nothing new and keeps the passwords (it states the profile
limits and grants again); `--reset-passwords` sets the passwords from `.env`
again. It also runs `deploy/oracle/primary-service.sql` on the primary (the role
service of the receivers that follow the primary, see Collector below), which
is idempotent and reaches the standby by redo.

## CDB26 receiver check

`mise run lab:oracle:cdb26-check` ([scripts/cdb26-check.sh](scripts/cdb26-check.sh))
is the receiver half of the `CDB26` compatibility check (ADR 0008 decision 3;
the pack queries run on it with `mise run packs:oracle-sql-test`). It creates
`C##OBENHUB_MON` on `CDB26` with the profile, grants and `CONTAINER_DATA=ALL`
of `provision.sh` (shared code in [scripts/mon-lib.sh](scripts/mon-lib.sh); no
`C##OBENHUB_DG`, `CDB26` has no standby), then runs the pinned
otelcol-contrib image on the box, once against `CDB26` and once against
`CDB19`, with only the `oracledb` receiver block cut out of
[files/otelcol-obs.yaml](files/otelcol-obs.yaml) (endpoint and service name
replaced), a file exporter and 95 s per database (first scrape plus three
30 s intervals). Run of 2026-11-24 (twice; the second changed nothing on the
database), otelcol-contrib 0.165.0:

- `CDB26` (23.26.3, root of the CDB, user sees 3 of 3 containers): no scrape
  error; 4 of 4 scrapes with data; 25 metric names, 44 series.
- `CDB19`: no scrape error; 25 metric names, 45 series.
- The metric names are the same. One series differs: `oracledb.sessions.usage`
  has a `USER`/`INACTIVE` series on `CDB19` only, the state of the sessions
  on each database at that moment (assumption: other clients, such as the
  running Collector of the observer, hold idle sessions on `CDB19` only; not
  checked), not a difference of the receiver.
- Both databases log the same two warnings, once each, at start:
  `CDB_PROCEDURES not readable` and `CDB_PROCEDURES/CDB_OBJECTS not readable`
  (ORA-00942); the warning itself says the receiver falls back to the `DBA_*`
  views, and the scrapes that follow report no error. `MON_VIEWS` does not
  list those views and no emitted metric needs them; the grant is left as it
  is. The script logs in once with the `.env` password on both databases before
  a receiver starts and stops on a failed login (`provision.sh
  --reset-passwords` converges it).
- The receiver reports `oracle.db.version` 23.0.0.0.0 for `CDB26` and
  19.0.0.0.0 for `CDB19`, `oracle.db.role` `PRIMARY` and `oracle.db.open_mode`
  `READ WRITE` on both.

On `CDB26` the script changes only the profile `C##OBENHUB_MON` and the user
`C##OBENHUB_MON` (created in the first run), its `CREATE SESSION` and
`SELECT` grants and `CONTAINER_DATA`; nothing on `CDB19`, a listener or a
parameter. `CDB26` is not collected by the lab Collector: the check
shows the receiver would work there, it does not add it to the lab.

## Collector

One otelcol-contrib per VM (ADR 0008 decision 2), each started with two
configuration files that the Collector merges:
[files/otelcol-host.yaml](files/otelcol-host.yaml) on all three (host metrics,
chronyd's state over `udp://127.0.0.1:323`, the state of the `oracle-db`,
observer, `chronyd` and Collector units over D-Bus, the journal of `oracle-db`
and the Collector itself, the kernel ring buffer, the exporter to the gateway over
mutual TLS, self-metrics for `CollectorAbsent`) and one per-VM file. `oracle-db`
and `dg-observer@` are `Type=oneshot` with `RemainAfterExit=yes`, so
`HostUnitFailed` sees a start that fails, not a database or an observer that dies
later (the Oracle alerts do); an observer that waits long for its databases after
a boot can fire it:

| VM | Per-VM file | Adds |
| --- | --- | --- |
| `ora-au-lab` | [otelcol-db.yaml](files/otelcol-db.yaml) | alert log of `CDB19` |
| `ora-dg-stby` | [otelcol-db.yaml](files/otelcol-db.yaml) | alert log of `CDB19_STBY` |
| `ora-dg-obs` | [otelcol-obs.yaml](files/otelcol-obs.yaml) | the database receivers (`oracledb` on the primary, the [oracledb-dg pack](../../packs/oracledb-dg) on both databases) and the journal of the `dg-observer@cdb19` and `@cdb19b` units |

The database receivers of `ora-dg-obs` are of two kinds (header of
[otelcol-obs.yaml](files/otelcol-obs.yaml)). `oracledb`, the top-query
receiver, `sql_query/primary`, `sql_query/standby`, `sql_query/primary_host_backup`,
`sql_query/standby_backup` and the two `tcp_check` receivers are pinned to a VM by name and carry that VM's
`service.instance.id` and `server.address`. The four primary-only `sql_query`
receivers (`primary_account`, `primary_slow`, and `primary_locks` and `primary_activity`, which emit log records) follow the
primary: they connect to the database service `OBENHUB_PRIMARY`
([deploy/oracle/primary-service.sql](../../deploy/oracle/primary-service.sql),
which `provision.sh` runs on the primary; two triggers start it on a primary
only and it reaches the standby by redo) with the standby's listener as the
second address, so after a failover or switchover they read the new primary on
their next collection with no edit and no Collector restart (ADR 0008, decision 2,
amended 2026-12-20). They know no host: their pipeline `metrics/primary_role`
sets `service.instance.id` from the `oracledb.database.unique_name` of the
rows, keeps that attribute on the data point and leaves `server.address` off; `logs/primary_locks` and
`logs/primary_activity` do the same for the records (`transform/primary_role_logs`).
The backup state and the recovery area belong to a database, not to a role: they
are read on each host by the pinned `sql_query/primary_host_backup` and
`sql_query/standby_backup`, so a standby reports the jobs of its own control file
(the lab's schedule runs none there). The `oracledb` receiver is the part that does not
follow: it reads role and open mode once at start and builds its identity from
its data source, which has no database name in its rows (an upstream change is
pending, roadmap section 6). To remove the service, the header of
`primary-service.sql` has the statements.

Only the `CDB19` pair's alert logs are read; `CDB26`, `CDB19B` and
`CDB19B_STBY` are not. An alert log entry (timestamp line plus message lines)
becomes one log record with the entry's own timestamp, the first `ORA-` code
in `db.response.status_code` (assumption: the fitting semantic-conventions
name, not checked against the registry) and the resource attributes
`oracledb.database.unique_name`, `service.instance.id` (both the
`db_unique_name`) and `host.name`. The code is padded to five digits
(the log writes both `ORA-3136` and `ORA-00313`, so `ORA-3136` is stored as
`ORA-03136`), and the severity is `ERROR` for an entry with a code, `WARN` for
the client-event codes 00060, 00028, 01013, 02396 and 03136, and `INFO`
without a code. The record starts at the end of the file, so
history is not sent. The observer unit is a oneshot whose journal holds only
its start and stop lines; the observer's own log file (`observer.log`) is not
read, so no observer events are collected. The database Collector needs `OBENHUB_NODE`,
`OBENHUB_DB_UNIQUE_NAME`, `OBENHUB_ALERT_LOG` and
`OBENHUB_GATEWAY_ENDPOINT`; the observer one also `ORA_MON_PASSWORD` and
`ORA_DG_PASSWORD` (the first 30 characters of the `.env` values); client
certificates sit under `/etc/otelcol-contrib/tls`. All of it is written by
the script below, in a root-only environment file.

```sh
mise run lab:oracle:collector                  # scripts/collector.sh, all three VMs, from this box over ssh
lab/oracle/scripts/collector.sh ora-dg-stby    # one VM
```

The script installs the otelcol-contrib `.rpm` of `OTELCOL_VERSION`
(`lab/pgha/versions.sh`, the pin all labs share) from the
opentelemetry-collector-releases release after checking its `.sha256` file,
then writes the two configuration files, the client certificate of that VM
from `pki/`, the environment file (read by systemd through a drop-in, which
also sets `SupplementaryGroups=systemd-journal` and the two `--config`
arguments) and, on the observer, the pack's `queries.yaml`. On a database VM
it also grants the service user read access to the alert log as POSIX ACLs
(`setfacl`): `--x` on the `diag` directories down to the instance, `r-x` on
`trace/`, `r--` on the file. Group `oinstall` is not used, because the `diag`
and `rdbms` directories are group-writable. The oracle-owned modes do not
change (`getfacl` shows the entries; remove them with `setfacl -x
u:otelcol-contrib`). A replaced alert log file loses its ACL, and the script re-applies it on
every run. Check with `ssh ora-au-lab sudo getfacl -p
/u01/app/oracle/diag/rdbms/cdb19/CDB19/trace/alert_CDB19.log` (an
`user:otelcol-contrib:r--` line); `getfacl` is the reliable check. The
Collector logs a permission-denied error for the file in its own journal
once when it finds the file unreadable (and again after a restart), not on
every poll; the `otelcol-contrib` journald receiver sends it to
VictoriaLogs, where the LogsQL query `service.name:host
service.instance.id:ora-au-lab journald._SYSTEMD_UNIT:otelcol-contrib.service
"permission denied"` with a `_time` filter covering the replacement finds it. It restarts a service only when the package or a file changed
and fails unless the service stays active. It needs `.env` (from
`provision.sh`), `pki/` (from `lab:oracle:mon:up` or `lab:oracle:pki`) and
`setfacl` on the database VMs. The script stops at the first VM that
fails, and it checks the certificates of all three VMs even when you name one.

On 2026-11-13 the observer configuration ran in the
`otel/opentelemetry-collector-contrib:0.164.0` container on this box with
the exporter replaced by `debug` and `file`: the receiver's 25 default
metrics from `CDB19` and every pack metric that applies to each role (lag,
apply and gap from the standby, the redo destination from the primary)
arrived. The first rpm install on `ora-dg-obs` (Oracle Linux 9.8) the same
day showed only the two `CDB_PROCEDURES` fallback warnings the receiver logs
at start. On 2026-11-14 the Collectors on all three VMs were running against
the backend: `system.*` metrics and journal records from each VM,
`otelcol_process_uptime` from each, and alert log records from `CDB19` and
`CDB19_STBY` after an `alter system switch logfile` on the primary. The
`ORA-` parsing was run in the Collector's `debug` output on a copy of 120 kB
of the primary's alert log and on a scratch log: `ORA-3136` came out as
`ORA-03136` with `WARN`, `ORA-1109` as `ORA-01109` and `ORA-00313` with
`ERROR`, an entry without a code with `INFO`. No live `ORA-` entry has been
collected yet.

## Backups

RMAN on the `CDB19` pair (ADR 0008 decision 9), converged by
`mise run lab:oracle:rman` ([scripts/rman.sh](scripts/rman.sh), idempotent; it
prints every change and starts no backup; `mise run lab:oracle:rman-test` runs
its stub tests). The same [rman-backup.sh](files/rman-backup.sh) is on both
database VMs; the script backs up and validates only while `v$database.database_role` is
`PRIMARY` and otherwise logs one line to `rman-logs/<SID>-skipped.log` (kept to
200 lines) and exits 0 (on a broker standby after setting its deletion policy,
below), so backups follow the primary after a switchover. One
run per SID at a time (`flock`); a second one logs a skip.

The oracle crontabs differ per host and each managed line ends in the tag
`# obenhub: <SID>`: `CDB19` and `CDB26` on `ora-au-lab`, `CDB19_STBY` on
`ora-dg-stby`.
`rman.sh` also keeps the script and the schedule of `CDB26` beside the primary
(`CDB26_SID` of `pair.sh`; level 0 or 1 at 01:30, archived logs at :15, no
validation; a host without the instance is skipped). It runs no `configure`
there, which would set the deletion policy `APPLIED ON ALL STANDBY` on a
database without a standby: the RMAN settings of `CDB26` are made by hand (read
2026-12-31: `ARCHIVELOG DELETION POLICY TO BACKED UP 1 TIMES TO DISK`, recovery
window of 7 days, controlfile autobackup on, compressed backupset;
`control_file_record_keep_time` 21, block change tracking off). `rman.sh`
replaces only lines with its own SID tag and, made by hand or by its first
version, a job line that is exactly the five time fields, the script, the SID
and `level0`, `level1` or `arch` (single spaces, nothing after, no redirection)
and the comment that begins with `# obenhub: <SID> RMAN,`; a job in another form
stays and runs beside the tagged one. It aborts rather than overwrite a crontab
it could not read.

The scenarios keep clear of `CDB19`'s job times only, while their RMAN process
check also sees `CDB26`'s jobs: `fsfo-failover` can be refused when it starts at
:15 to :19 of hour 0, 4, 8, 12, 16 or 20 while `CDB26`'s archived log job still
runs. Adding `CDB26`'s times to the list would make the windows longer than the
scenarios wait.

| What | When (VM time, UTC) | Command |
| --- | --- | --- |
| level 0 | Sunday 01:45 | `backup incremental level 0 database plus archivelog delete all input` |
| level 1 | Monday to Saturday 01:45 | the same, `level 1 cumulative` |
| archived logs | every 4 h at :45 | `backup archivelog all not backed up 1 times delete all input` |
| restore validation | Wednesday 02:45 | `restore database validate`, then `restore archivelog from time 'sysdate-1' validate` |

Each backup run ends with `delete obsolete` and an archived log crosscheck; the
validation deletes and backs up nothing (like a backup it first converges the
RMAN settings of the database). Logs are in
`/home/oracle/rman-logs` (RMAN logs for 30 days). The pack reads the database
command of the validation alone: a failure of the archived log command raises
no alert, only the RMAN log and the exit status of the cron line. That command
also completed on `CDB26`, which has no backup job on record (2026-12-31), so
it is assumed to read logs still on disk. RMAN runs it also when the database
command failed, and exits 1 then. Both together took 4 min 21 s on `CDB19`
(2026-12-31); an archived log job that finds the lock held skips.

The lab records `obenhub.restore_validation_age.limit` (10 days), so after
`lab:oracle:rman` run one validation once, as `oracle` on `ora-au-lab`
(`/home/oracle/scripts/rman-backup.sh CDB19 validate`): until one is on record
`OracleRestoreValidationStale` fires 30 minutes after the rules are loaded.

Settings, per database controlfile (`rman-backup.sh <SID> configure` reads the
current ones and prints `old -> new`): on a primary a retention recovery window
of 7 days, controlfile autobackup on, compressed backupset (`BASIC`, no extra
licence assumed), archivelog deletion policy `APPLIED ON ALL STANDBY BACKED UP
1 TIMES TO DISK`, and block change tracking beside datafile 1 (online; the
standby does not use it); on a standby only the deletion policy `APPLIED ON ALL
STANDBY`. Every database of a Data Guard broker configuration runs the primary
part before each backup while it is the primary (changes go to `<SID>-configure.log`
in the log directory), so a promoted standby is configured by its first
backup run, not by hand; `CDB26` (no broker) is not touched. The demoted side
is configured the same way: a backup run on a broker standby sets the standby
deletion policy before it logs its skip, so the former primary's archived logs
become reclaimable within 4 hours of the role change. Before 2026-12-08 it was
not: `CDB19_STBY` was found with the primary policy (left by an `fsfo-failover`
run, inferred), its recovery area at 85 % with nothing reclaimable, and
`OracleRecoveryAreaFull` fired during that day's Oracle suite.
`mise run lab:oracle:rman` converges both databases at once. A failed block
change tracking enable is logged in `<SID>-configure.log` and does not stop the
backup (a backup without it only reads more); a failed `CONFIGURE` does.
`configure` also sets `control_file_record_keep_time` to 21 days on both pair databases
(`ALTER SYSTEM ... SCOPE=BOTH`, online, also on the mounted standby).

Where the backups are: the recovery area `/u02/fra`, 20 GB on each VM
(`v$recovery_file_dest`). A weekly level 0 and a 7-day recovery window keep two
level 0 chains until the older one ages out, so the on-disk horizon is about 13
to 14 days (restorable to any point in the last 7). The two sites' backups are
not visible to each other (no recovery catalog), so after a switchover the old
primary's backups stay on its own disk.

Observed on 2026-11-14, first level 0 on `CDB19` (`v$rman_backup_job_details`:
8.68 GiB read, 3.05 GiB written compressed, 326 s): the job ends `COMPLETED
WITH WARNINGS` with `RMAN-08120: archived log not deleted, not yet applied by
standby` for the newest logs. That is the normal result of `delete all input`
on a Data Guard primary, so the pack counts that status as completed.

Monitoring: the [oracledb-backup pack](../../packs/oracledb-backup) reads
`V$RMAN_BACKUP_JOB_DETAILS` on each database through the observer's Collector
(`oracledb.backup.age`, `oracledb.backup.failed`, `oracledb.backup.job_age`, per
kind `database` or `archivelog`; the standby, which the schedule never backs up,
has them only for jobs it ran itself: while it was primary, or by hand), the age of the base backup
from `V$BACKUP_DATAFILE` (`oracledb.backup.base_age`; a standby only when it has
a base of its own) and the recovery area of both databases
(`oracledb.recovery_area.*`, readable on the mounted standby through `SYSDG`),
and the restore validations from `V$RMAN_STATUS`
(`oracledb.backup.restore_validation.age` and `.failed`;
`OracleRestoreValidationFailed` per database, `OracleRestoreValidationStale` per
cluster above the lab's limit).
`OracleBackupStale` fires, per cluster and kind, when the newest backup that any
database of the pair has reported (its last reading plus the time since) is
above 26 h (database) or 5 h (archived logs) and the pair has had an open
primary in the last 15 minutes, so a switchover does not make it fire for the
new primary (the new primary's controlfile does not know the old primary's
backups), and a backup series that vanishes fires it once
the extrapolated age passes the limit; after the 28 h window the reading is
forgotten, and an older backup that the other database reports keeps it firing.
The limits are recorded as `obenhub.backup_age.limit` in
[mon/vmalert/inventory.yml](mon/vmalert/inventory.yml). `OracleBackupFailed`
fires when the last finished job of a kind failed on a database; a standby's is
quiet once the cluster has completed one of the kind since. `OracleBackupMissing` is per
cluster: it fires, after 30 minutes, when the pair has an open primary and no
database of it has reported a database backup series in the last 28 h (a fresh
cluster until its first backup, or the database kind after a vanished series
has been forgotten; the archived log kind has no such rule). A newly promoted
primary counts the old one's backups. `OracleRecoveryAreaFull`
fires when used minus reclaimable space is above 85% of the limit for 10
minutes, `OracleRecoveryAreaNearlyFull` above 97% for 3 minutes.
`OracleBackupBaseStale` fires when a datafile has had no level 0 or full backup
for 8 days while database backups go on: a level 0 that stops on Sunday while
the level 1 goes on. All of these
alerts have unit tests. `OracleBackupBaseStale` has no scenario (an age of 8
days cannot be made in a run without changing the backup records). The scenario
`backup-failed` (below) delivered `OracleBackupFailed` in the suite;
`restore-validation-failed` (below) delivered `OracleRestoreValidationFailed`;
`backup-stale` delivered `OracleBackupStale` in a single run on 2026-11-15
(`seconds_to_detect` 17221.6); `recovery-area-full` delivered both
recovery area alerts (suite `oracle-20261231T042812Z-5d3066c`); `archiver-stuck` makes both
conditions true and ends before the 10 minute hold of the warning.

Check by hand on a database VM (as `oracle`): `rman target /` then `list backup
summary;`, `show all;`. Revert: remove the crontab lines tagged `# obenhub:` for
that SID (`crontab -e`), `CONFIGURE ... CLEAR;` for the settings, `ALTER
DATABASE DISABLE BLOCK CHANGE TRACKING;`, `ALTER SYSTEM SET
control_file_record_keep_time = 7 SCOPE=BOTH;`.

## Backend

`mon/compose.yaml` runs on this box: a gateway Collector with a mutual-TLS
OTLP/HTTP receiver (the config is shared with [pgha](../pgha), at
`lab/mon/otelcol-gateway-mtls.yaml`), and the shared VictoriaMetrics,
VictoriaLogs, vmalert, Alertmanager and Grafana services of
[lab/mon](../mon). vmalert loads `mon/vmalert/inventory.yml` (the three Collectors and the two
databases), the shared Collector and [host](../../packs/host/rules.yml) packs and
the Data Guard pack rules
([packs/oracledb-dg](../../packs/oracledb-dg/rules.yml)) and the RMAN backup
pack rules ([packs/oracledb-backup](../../packs/oracledb-backup/rules.yml):
`OracleBackupStale`, `OracleBackupFailed`, `OracleBackupMissing`,
`OracleBackupBaseStale`, `OracleRecoveryAreaFull`,
`OracleRecoveryAreaNearlyFull`); the rules are unit-tested
(`mise run lab:oracle:rules-test`). The suite waits for 12 of the 18 Data
Guard pack alerts (20 rules: `OracleProcessesSaturation` and
`OracleTablespaceUsageHigh` have two tiers each), for `OracleBackupFailed`,
for `OracleRestoreValidationFailed` and for both recovery area alerts;
the unit-tested-only ones are listed under Scenarios. Grafana provisions the shared host dashboard and "Oracle Data Guard"
([oracle-dg.json](../../packs/oracledb-dg/dashboards/oracle-dg.json)): lag and
data age, apply state, fast-start failover, protection level and redo
destination, heartbeat and the observer Collector, and the firing alerts, plus
the panels "RMAN backup age", "RMAN last job failed" and "RMAN restore validation: age and last failed", "Processes in use and limit", "Tablespace usage against its maximum size",
"Oldest lock wait", "Monitoring accounts open", "Recovery area used, reclaimable
counted as free", "Alert log: entries with an ORA- code" (the alert-log entries that carry an
ORA- code, from VictoriaLogs; empty while no entry arrives in the time range),
and "Listener TCP
connect" and "Listener connect time" (the `tcpcheck` probe of both listeners,
ADR 0008 decision 7; a connect only, no login; the failing-listener path
ran in scenario `listener-stopped` (run started 2026-11-14T17:57:45Z: firing
at +73 s, delivered at +115 s; startsAt-to-delivery 42 s for every alert on
the stack, cause not yet found; two passing runs (17:57:45Z 166 s, 18:16:39Z 171 s, same result), Oracle 19.33, existing sessions only); each failed collection logs a multi-line error with a stack trace on the
observer).
`mise run lab:oracle:panels` runs its queries against the running Grafana.

```sh
mise run lab:oracle:pki      # CA, gateway certificate, client certificate (lab/oracle/pki, gitignored)
mise run lab:oracle:mon:up   # writes mon/.env, then docker compose up --wait
mise run lab:oracle:mon:down # also deletes the volumes
```

`pki.sh` issues only what is missing and runs on every `mon:up`. After a
change of `GATEWAY_IP` in `gateway.sh`, delete `pki/gateway/` so the
gateway certificate is issued again with the new address.

Only the gateway listens on the LAN, the rest on `127.0.0.1`:

| Service | Host port |
| --- | --- |
| gateway (OTLP/HTTP, mutual TLS) | `GATEWAY_IP:GATEWAY_PORT` of `gateway.sh` (owner: `10.0.0.11:54318`) |
| VictoriaMetrics | 58428 |
| VictoriaLogs | 59428 |
| vmalert | 58880 |
| vmalert-logs (LogsQL rules, `packs/oracledb-dg/log-rules.yml`, `packs/host/log-rules.yml`) | 58881 |
| Alertmanager | 59093 |
| Grafana | 53000 |

The gateway certificate has `obenhub-oracle-gateway` and `GATEWAY_IP` as its SANs. `ca.crt` and the VM's
client certificate (`pki/otelcol.*` for `ora-dg-obs`, `pki/<host>/otelcol.*`
for the others) go to `/etc/otelcol-contrib/tls` on each VM
(`OBENHUB_GATEWAY_ENDPOINT=https://GATEWAY_IP:GATEWAY_PORT`). On 2026-11-13 the
Collector configuration above ran in the contrib 0.164.0 container on this box
against this backend with the client certificate: 38 `oracledb.*` metric names
reached VictoriaMetrics, 34 for `CDB19` and 11 for `CDB19_STBY` (both pack
roles). A client without a certificate was refused (curl exit 56).

## Scenarios

`scenarios/` holds fault scenarios for the `CDB19` pair on the shared harness
([lab/scenarios/lib-core.sh](../scenarios/lib-core.sh)); `scenarios/lib.sh` is
the Oracle adapter. Each scenario injects one fault, waits for the alerts it
expects from the [Data Guard pack](../../packs/oracledb-dg/rules.yml), reverts,
waits for them to resolve and fails on any other alert. The header of each
script gives its expectation and why. Results are appended to
`results/runs.jsonl`; the suite of record is the one named at the top, and
`scripts/check-evidence.sh --strict oracle` checks that it, with any targeted suites after it, is current.

Unit-tested only (no scenario waits for them): `OracleMultiplePrimaries`,
`OracleStandbyLagUnknown`, `OracleBackupMissing` and `OracleBackupBaseStale`.
`archiver-stuck` allows
both recovery area alerts (the warning was not delivered in its runs, see
below).

```sh
mise run lab:oracle:scenario control          # CONTROL_SECONDS (default 600), no fault
mise run lab:oracle:scenario apply-stopped    # broker APPLY-OFF on CDB19_STBY
mise run lab:oracle:scenario observer-stopped # stop the CDB19 FSFO observer
mise run lab:oracle:scenario transport-cut    # broker TRANSPORT-OFF on the primary
mise run lab:oracle:scenario listener-stopped # lsnrctl stop on the primary VM, then start
mise run lab:oracle:scenario password-expired # C##OBENHUB_MON password expired on CDB19, then restored
mise run lab:oracle:scenario account-expiring # lab profile (PASSWORD_LIFE_TIME 3) and user LAB_APP_EXPIRING in PDB19, then dropped
mise run lab:oracle:scenario account-locked   # lab profile (FAILED_LOGIN_ATTEMPTS 2) and user LAB_APP_LOCKED in PDB19, locked by wrong-password logins, then dropped
mise run lab:oracle:scenario account-lock-transition # lab profile and user LAB_APP_TRANS in PDB19, waited for until read as OPEN, then ACCOUNT LOCK, then dropped
mise run lab:oracle:scenario locked-account-login # lab profile (FAILED_LOGIN_ATTEMPTS 3) and user LAB_APP_STORM, 20 wrong-password logins through the listener (ORA-28000 after the lock), then dropped
mise run lab:oracle:scenario user-session-limit # lab profile (SESSIONS_PER_USER 3) and user LAB_APP_SESS, three held sessions, then three refused logins (ORA-02391), then killed and dropped
mise run lab:oracle:scenario enqueue-locks-exhausted # one session of PDB19 takes DBMS_LOCK user locks up to 97% of ENQUEUE_LOCKS of CDB19, then stopped
mise run lab:oracle:scenario temp-exhausted # a resumable sort of PDB19 fills a 20 MB temporary tablespace LAB_TEMP and is suspended, then dropped
mise run lab:oracle:scenario undo-exhausted # PDB19 on a 20 MB undo tablespace LAB_UNDO (memory only): ORA-01555, ORA-30036, a suspended transaction, then switched back and dropped
mise run lab:oracle:scenario long-transaction # one PDB19 session inserts a row and stays idle with the transaction open (OracleLongTransaction, lab limits 60 s and 180 s)
mise run lab:oracle:scenario long-active-call # one PDB19 session runs one CPU-bound call, RMAN runs the same beside it and must not count (OracleLongActiveCall)
mise run lab:oracle:scenario redo-switch-storm # one session of CDB19 forces a log switch about every 5 s for up to 18 minutes (OracleRedoLogSwitchRateHigh, OracleRedoCheckpointNotComplete)
mise run lab:oracle:scenario slow-redo-and-reads # LGWR of CDB19 moved to a cgroup with a write cap of 20 IOPS on /u02, three sessions commit and two read cold blocks under a read cap (OracleCommitLatencyHigh, OracleSingleBlockReadSlow)
mise run lab:oracle:scenario resource-manager-throttling # PDB19 gets a lab Resource Manager plan that limits one consumer group to 10 percent CPU, three mapped sessions burn CPU in 15 s calls (OracleResourceManagerThrottling), plan set back afterwards
mise run lab:oracle:scenario tm-lock-unindexed-fk # PDB19 gets a lab parent and child table with a foreign key without an index, one session holds DML on the child, three delete parent rows and wait on enq: TM - contention (OracleTMLockContention), user and tables dropped afterwards
mise run lab:oracle:scenario cursor-contention # PDB19 gets a lab table; one session makes 120 versions of a statement, three execute a slow-to-parse statement while a fourth gathers statistics on its table every second (OracleCursorMutexContention, OracleHighCursorVersionCount), cursors purged and user dropped afterwards
mise run lab:oracle:scenario sequence-contention # PDB19 gets a lab user with a NOCACHE sequence, three sessions call NEXTVAL in 10 s PL/SQL loops and wait on row cache lock (OracleSequenceContention), user dropped afterwards
mise run lab:oracle:scenario sql-plan-change # PDB19 gets a lab user with one statement of two plans (adaptive cursor sharing) and one expensive statement; the several-plans gauge rises and the db.server.top_query event names the statement (no alert, dashboard and VictoriaLogs), user dropped afterwards
mise run lab:oracle:scenario open-cursors-exhausted # one PDB19 session opens DBMS_SQL cursors to 95 percent of open_cursors and holds them with 45 s calls (OracleOpenCursorsNearLimit); nothing is created, the session is ended afterwards
mise run lab:oracle:scenario parallel-downgrade # PDB19 gets a lab user with a table and a sleeping function; one session holds all 80 parallel servers with a hinted statement and two more run hinted queries that get none (OracleParallelDowngradedToSerial), user dropped afterwards
mise run lab:oracle:scenario private-memory-exhausted # one lab session of PDB19 fills PGA until the instance pga_aggregate_limit ends it with ORA-04036 (OraclePrivateMemoryExhausted); no parameter is changed
mise run lab:oracle:scenario scheduler-job-failing # PDB19 gets a lab user with a failing Scheduler job (goes BROKEN) and a job that sleeps past its MAX_RUN_DURATION (OracleSchedulerJobFailed, OracleSchedulerJobBroken, OracleSchedulerJobRunningLong); the user and its jobs are dropped afterwards
mise run lab:oracle:scenario invalid-objects-unusable-index # PDB19 gets a lab user whose procedure and view turn INVALID (a dropped column) and whose two indexes turn UNUSABLE (ALTER TABLE MOVE) (OracleUnusableIndex; OracleInvalidObjects is only checked pending, INVALID_FIRE=1 waits for it too, 73 minutes in the trial); the user is dropped afterwards
mise run lab:oracle:scenario stale-statistics # PDB19 gets a lab user with a table whose statistics are stale (12 percent of the rows changed), a locked table that is stale and a table without statistics (the series of the slow receiver; OracleStaleStatistics holds 26 hours and is only checked pending, no mode waits for it); the user is dropped afterwards
mise run lab:oracle:scenario guaranteed-restore-point # a guaranteed restore point of the CDB19 primary and a 50 MB table of PDB19 updated after it, so the flashback logs grow (the series of the fast receiver; OracleGuaranteedRestorePointOld is pending at the lab limit of 120 s, GRP_FIRE=1 waits for it to fire, about 15 minutes); the restore point and the user are dropped afterwards
mise run lab:oracle:scenario tablespace-offline # a 5 MB tablespace LAB_TS5 in PDB19 is taken OFFLINE NORMAL, then READ ONLY (the datafile series on both databases, the tablespace not-online count series, OracleTablespaceOffline pending at its 10 minute hold, TS5_FIRE=1 waits for it to fire and was not run); the tablespace is dropped afterwards
mise run lab:oracle:scenario sysaux-growth # PDB19 gets a lab user with a 72 MB table in its SYSAUX tablespace (the stock tablespace series and the slow receiver's occupant series; no alert is expected, the series are asserted); the user is dropped afterwards
mise run lab:oracle:scenario idle-session # one login of a lab user in PDB19 stays idle (the series of the slow receiver, every 5 minutes; OracleSessionIdleLong is pending at the lab limit of 60 s, IDLE8_FIRE=1 waits for it to fire, about 19 minutes in the trial); the session ends and the user is dropped afterwards
mise run lab:oracle:scenario failed-logins # a lab user in PDB19 on a profile that never locks gets 15 wrong-password logins through the listener (the slow receiver's failed-login series by class, read from the unified audit trail that already records them; OracleFailedLoginsHigh would need the 40 of the lab limit, FL7_FIRE=1 makes 50 and waits for it to fire and to resolve, about 18 minutes in the trial); the user and profile are dropped afterwards, the audit records stay
mise run lab:oracle:scenario parameter-drift # one parameter (control_file_record_keep_time) is set one higher with SCOPE=MEMORY and put back exactly; the value and drifted series of the slow receiver follow it and OracleParameterChanged fires and resolves (about 25 minutes)
mise run lab:oracle:scenario swap-activity     # on the observer VM, a unit with MemoryMax=192M reads 384 MiB again and again, so pages come back from swap at up to 8 MiB a second (HostSwapActivity, about 12 minutes; no database is touched)
mise run lab:oracle:scenario processes-exhausted # holder sessions fill PROCESSES of CDB19 (ORA-00020 for new logins), then stopped
mise run lab:oracle:scenario tablespace-full     # a 20 MB tablespace of PDB19 filled to ORA-01653, then dropped
mise run lab:oracle:scenario blocking-session    # one session of PDB19 waits for a row lock another holds, then both are stopped
mise run lab:oracle:scenario archiver-stuck     # recovery area limit of the CDB19 primary lowered under its usage until ARCH fails (ORA-19809), then restored
mise run lab:oracle:scenario recovery-area-full  # recovery area limit of the CDB19 primary lowered until 98% of it is used by what cannot be reclaimed, archiving still working (OracleRecoveryAreaNearlyFull, OracleRecoveryAreaFull), then restored
mise run lab:oracle:scenario backup-failed      # one RMAN archived log job of the CDB19 primary fails (nonexistent backup piece directory), then one succeeds
mise run lab:oracle:scenario fsfo-failover     # SHUTDOWN ABORT of the CDB19 primary, the observer fails over to CDB19_STBY, then reinstate and switchover back
mise run lab:oracle:scenario planned-switchover # broker switchover to CDB19_STBY, held for 4 minutes, then back: the alerts of a clean switchover and the time without an open primary
mise run lab:oracle:scenario redo-gap          # one archived log the standby lacks is renamed on the primary (transport off, log switches, transport on), then renamed back (OracleRedoGap)
mise run lab:oracle:scenario pair-down         # observer stopped, CDB19 shut down (OracleNoPrimary, OracleTargetAbsent), then CDB19_STBY too, then all started
mise run lab:oracle:scenario alert-log-internal-error # a synthetic ORA-00600 line in the CDB19 alert log (dbms_system.ksdwrt); resolves by itself after 15 min
mise run lab:oracle:scenario primary-restricted # ALTER SYSTEM ENABLE RESTRICTED SESSION on the CDB19 primary (nothing closed), then DISABLE
mise run lab:oracle:scenario pdb-closed         # ALTER PLUGGABLE DATABASE PDB19 CLOSE IMMEDIATE on the CDB19 primary (OraclePluggableDatabaseNotOpen), then opened restricted, then opened
mise run lab:oracle:scenario standby-restart    # SHUTDOWN IMMEDIATE and STARTUP MOUNT of the CDB19_STBY instance only, then apply resumes
mise run lab:oracle:scenario primary-no-force-logging # ALTER DATABASE NO FORCE LOGGING on the CDB19 primary (nothing closed), then FORCE LOGGING
mise run lab:oracle:scenario primary-corrupt-block # one block of a lab tablespace of PDB19 corrupted on the primary (16 bytes, as oracle), found by RMAN VALIDATE (OracleBlockCorruption), then restored and dropped
mise run lab:oracle:scenario backup-stale       # LONG, not in the suite: the archived log backup cron line is paused until OracleBackupStale fires (about 5 h), then restored
mise run lab:oracle:scenarios                 # the list in scenarios/suite.txt as one suite
```

Prerequisites, on top of those above: the backend (`lab:oracle:mon:up`) and
the Collector (`lab:oracle:collector`) running, the pair healthy (broker
`SUCCESS`, fast-start failover enabled, observer present, lag 0), which the
pre-flight checks. The scenarios ssh to the VMs as the invoking user and run
`sudo -u oracle` there (passwordless sudo, see the prerequisites), with
operating-system authentication (`sqlplus / as sysdba`, `dgmgrl /`). Only
`password-expired`, `processes-exhausted` and `pdb-closed` use a password: they read `ORA_MON_PASSWORD` from
`lab/oracle/.env` for the fresh-login checks (and `password-expired` for the restore), send it to
`sqlplus` on stdin only, and refuse to start unless a login with it works
(the `.env` value must be the one the database holds). Every remote command is bounded by `REMOTE_TIMEOUT`
(180 s), and each revert step is tried three times. The observer runs as the systemd unit
`dg-observer@cdb19` on `ora-dg-obs` (`/home/oracle/scripts/observer.sh`,
owner-provided and not in this repository).
`tablespace-full` creates the tablespace `OBENHUB_FILL` (one 20 MB datafile, no autoextend) and the user `OBENHUB_FILL_OWNER` in `PDB19` of the CDB19 primary, fills its one table until the insert fails with ORA-01653, and drops both with the datafile; it refuses to start unless `STANDBY_FILE_MANAGEMENT` is `AUTO` on both databases (the create and the drop reach the standby by redo apply) and the Collector already reports the tablespace series with `oracle.db.pdb` (`lab:oracle:collector`). No existing tablespace is touched.

`blocking-session` creates the user `OBENHUB_BLOCK` (quota 1 MB) with a one-row table in `PDB19` of the CDB19 primary and starts two `sqlplus` sessions in the transient systemd unit `obenhub-blocking-session` on `ora-au-lab`: one updates the row and then receives no further statement, so it is an idle blocker with its transaction open, the other updates the same row and waits (`enq: TX - row lock contention`). Both updates carry literals. It first requires V$SESSION to show the waiter blocked, then waits for `OracleBlockedSessions` (the signal is `oracledb.lock.oldest_wait_age`, a primary-only `sql_query` of [queries-primary.yaml](../../packs/oracledb-dg/queries-primary.yaml); upstream has no such metric). After the alert it requires in VictoriaLogs the [lock records](../../packs/oracledb-dg/README.md#lock-records) of both sessions (the holder's `INACTIVE` with the statement `previous`, the waiter's naming the holder and the table's object id), both with the literals replaced, and no record with one of them (suite `oracle-20261231T130845Z-0bd2779`: three records of each, none with a literal). The revert stops the unit and drops the user; it refuses to start when `OBENHUB_BLOCK` exists, a session is already waiting on a lock, or the Collector does not yet report the series (`lab:oracle:collector`). Nothing else is touched.

`primary-restricted` runs `ALTER SYSTEM ENABLE RESTRICTED SESSION` on the `CDB19` primary and `DISABLE RESTRICTED SESSION` in the revert; the instance is never closed or restarted (fast-start failover is enabled, a primary outage would fail over). `OraclePrimaryNotOpenReadWrite` is expected (hold 2 m, detected about 3 minutes after the statement in the smoke run of 2026-12-03); the Collector keeps reading because its account connects AS SYSDG.

`pdb-closed` closes `PDB19` of the `CDB19` primary (`CLOSE IMMEDIATE`, the
saved state untouched), expects `OraclePluggableDatabaseNotOpen`, then opens it
`READ WRITE RESTRICTED` and checks that the same alert stays. The revert opens
it `READ WRITE` and checks the restriction, the saved state, the application
accounts, the services and a login to the PDB; a transient timer on
`ora-au-lab` does the same open once, 20 minutes after it was armed, when the
script cannot. The revert leaves that timer armed and fails when the `CLOSE` did
not return success (it may still be running), and every failure of the revert
names the command to run by hand. A role change during the run is not handled.
The record holds what a login to the PDB's service answered while it was closed
and restricted. Everything in `PDB19` stops during the run. Not run yet.

`standby-restart` restarts the instance of `CDB19_STBY` only (`SHUTDOWN IMMEDIATE`, `STARTUP MOUNT`; about 40 s) and expects `OracleInstanceRestarted`, which stays until the instance age passes 5 minutes, so the run lasts about 8 minutes (`RESOLVE_TIMEOUT` 15 min). SHUTDOWN IMMEDIATE on a mounted standby raises ORA-01109 first; the scenario therefore runs it under `whenever sqlerror continue`, because the shared `ora_sql` exits on the first error and in the first smoke run that left the instance half shut down. It allows `OracleProtectionDegraded` for `CDB19` (the primary's protection level falls while the standby is down) and refuses to start when the standby started less than 5 minutes ago. The broker resumes redo apply by itself; the revert issues `APPLY-ON` only if it does not within 120 s. `fsfo-failover` allows `OracleInstanceRestarted` for both databases.

`primary-no-force-logging` runs `ALTER DATABASE NO FORCE LOGGING` on the `CDB19` primary and `ALTER DATABASE FORCE LOGGING` in the revert (three attempts; a failed revert is recorded and leaves the primary without force logging until it is run by hand). The statement runs with the database open and nothing is closed, so nothing that fast-start failover watches changes (reasoning, not an observation). The revert first reads `FORCE_LOGGING` and runs the statement only when it is not `YES`. `OraclePrimaryForceLoggingOff` (warning, hold 2 m) is expected. `OraclePrimaryArchivelogOff` has no scenario: NOARCHIVELOG needs the primary closed and mounted, which would close the primary and which fast-start failover treats as a failure (reasoning, not run); it is unit test only.

`primary-corrupt-block` (reviewed and moved from `long.txt` into `suite.txt` on 2026-12-17; runs of 2026-12-04 02:40 UTC and 2026-12-17 22:12 UTC, the second from a worktree) creates the tablespace `OBENHUB_CORRUPT` (10 MB) with a 100-row table in `PDB19`, takes it `OFFLINE NORMAL`, overwrites 16 bytes inside the table's data block of its datafile on the primary's copy only, brings it `ONLINE` and runs RMAN `VALIDATE DATAFILE` so that `V$DATABASE_BLOCK_CORRUPTION` holds the block; `OracleBlockCorruption` (critical, hold 2 m) is expected (195 s after the start in the second run), `OracleDataFailureOpen` is allowed (pending about 300 s of its 5 m in the second run). The save, the write and the restore run as the oracle user through `runuser` and refuse (nothing written) unless the path is the scenario's own datafile name, a regular file (no symlink) with one link and a whole number of 8192-byte blocks, and the block number (no leading zero) lies inside it, and the saved copy is a `/tmp/obenhub-corrupt-block.*` file of the `mktemp` form that is not the datafile (the save writes only that file); the save also needs the table's rows in the block, the write a saved copy equal to the block, and the write checks afterwards that every other byte and the size are unchanged. `mise run lab:oracle:scenario-parts-test` runs them on scratch files: exactly the 16 bytes change, neighbour blocks and size stay, the restore is identical, 59 refusal cases (other file, symlink, hard link, block 0 to 2, a leading zero or past the end, missing or foreign saved copy, a saved copy that is the datafile itself or not a `/tmp/obenhub-corrupt-block.*` file) leave the files as they were with the expected reason, every `dd` into the datafile refuses to create it, and a write that lands outside the 16 bytes is caught; it also runs the inject and the revert against stub SQL and RMAN. The pre-flight refuses while an RMAN process runs on either VM. The revert writes the saved block back only when it was saved and the tablespace is verified `OFFLINE` (otherwise it only drops), drops the user and the tablespace with its datafile, runs RMAN `VALIDATE CHECK LOGICAL DATABASE` (also when the drop failed), closes only the open data failures whose description names the datafile, and fails with the RMAN command to run when `V$DATABASE_BLOCK_CORRUPTION` still holds rows. After a run that was killed (SIGKILL, so no revert ran), clean up by hand: in `PDB19` as sysdba `DROP USER OBENHUB_CORRUPT_OWNER CASCADE` and `DROP TABLESPACE OBENHUB_CORRUPT INCLUDING CONTENTS AND DATAFILES`, remove the saved copy `/tmp/obenhub-corrupt-block.*` on `ora-au-lab`, then as oracle on `ora-au-lab` `rman target /` with `VALIDATE CHECK LOGICAL DATABASE;`, `LIST FAILURE;` and `CHANGE FAILURE <ids> CLOSED NOPROMPT;` for the failures that name `obenhub_corrupt01.dbf`. The questions asked before the first run, with what the runs showed: (1) `VALIDATE CHECK LOGICAL DATABASE` after the drop cleared the row (0 rows after both runs); (2) `VALIDATE` opened two failures in `V$IR_FAILURE` (the file and the block, ids 15021 and 15024 in the second run) and `CHANGE FAILURE <ids> CLOSED NOPROMPT` closed them (0 open after both runs); (3) `ALTER TABLESPACE ... ONLINE` after the write succeeded and raised no incident (`V$DIAG_INCIDENT` count unchanged in both runs); whether it reads blocks besides the file header stays open; (4) the saved block is a `mktemp` file of the oracle user on the primary VM, removed in the revert after a good drop and kept for a repair by hand otherwise; (5) the lab standby is mounted, so automatic block media recovery (Active Data Guard) cannot repair the block: the block stayed corrupt for 217 s until the revert in both runs (consistent with the reasoning, not a proof of it); (6) the scenario waits for the window of a managed cron job to pass before it starts (`lib-backup.sh`, 30 minutes), so the daily level backup does not read the block; (7) a read of the block (ORA-01578) is deliberately not done. The grants need no change: `C##OBENHUB_DG` reads `V$RECOVER_FILE`, `V$IR_FAILURE`, `V$DATABASE_BLOCK_CORRUPTION` and, on the open primary, `V$DIAG_INCIDENT` through `SYSDG` (read 2026-12-03 as `/ as sysdg` on both lab databases); on the mounted standby `V$DIAG_INCIDENT` fails with ORA-01219.

`account-expiring` creates the profile `LAB_EXPIRING_PROF` (`PASSWORD_LIFE_TIME 3`, days) and the user `LAB_APP_EXPIRING` in `PDB19` of the CDB19 primary, with a random password that reaches `sqlplus` on stdin only and is never used; the user's `EXPIRY_DATE` is about 3 days away, `oracledb.user.expiry_remaining` falls under the 7 day limit and `OracleAccountExpiringSoon` (warning, hold 10 m) is expected, nothing else (`OracleApplicationAccountNotOpen` must stay quiet: the account is OPEN). The run records the `EXPIRY_DATE` and the seconds to it. `account-locked` creates `LAB_LOCK_PROF` (`FAILED_LOGIN_ATTEMPTS 2`, `PASSWORD_LOCK_TIME 1`) and `LAB_APP_LOCKED`, sends up to four logins with a wrong password to the `pdb19` service from `ora-dg-obs` until `DBA_USERS` shows a locked status, and expects `OracleApplicationAccountNotOpen` (warning, hold 5 m); the run records the `ACCOUNT_STATUS` seen (the Reference says `LOCKED(TIMED)` for a lockout with a `PASSWORD_LOCK_TIME` that has not elapsed, and the trial run of 2026-12-04 saw it after two ORA-01017 logins; plain `LOCKED` would not match the rule by design). Both drop user and profile in the revert (three attempts, from the exit trap) and fail when either is left. The names start neither with `OBENHUB_` nor with `C##`, so they are application accounts to the query. No grant was added: `C##OBENHUB_DG` reads `CDB_USERS` for `CDB$ROOT` and `PDB19` through `SYSDG` (read 2026-12-04 through the listener as `SYSDG`). Not changed: `PDBADMIN` of `PDB19` has the `DEFAULT` profile and expires on 2027-05-29 (read 2026-12-04), which the alert will report from 2027-05-22 on; the scenario pre-flight (only `Watchdog` firing) then refuses every Oracle scenario until it is handled (roadmap, known gaps).

`account-lock-transition`, `locked-account-login` and `user-session-limit` (suite `oracle-20261231T221608Z-b5772e4`: detected 350.8, 340.9 and 635.0 s after the injection) create a lab-only profile and user in `PDB19`, drop both in the revert and arm a timer on the primary VM first (`obenhub-trans-net`, `obenhub-storm-net`, `obenhub-sess-net`) that kills the user's sessions and drops both when the run is killed (`lib-account.sh`). `account-lock-transition` waits until the Collector has read the account as `OPEN`, locks it with `ALTER USER ... ACCOUNT LOCK` and expects the third arm of `OracleApplicationAccountNotOpen`. `locked-account-login` locks its account with three wrong passwords, goes on to 20 and expects `OracleLockedAccountLogins` and `OracleApplicationAccountNotOpen`; it fails when the unified audit trail does not hold one `RETURN_CODE` 28000 record per refused login, which the signal rests on (seen once outside the scenario, CDB19 19.33, 2026-12-31). `user-session-limit` holds three sessions of an account limited to three, expects `OracleUserSessionsNearLimit` (and allows `OracleLongActiveCall` and `OracleSessionIdleLong`), then sends three more logins and fails when they are not refused with ORA-02391 or the trail has no record with `RETURN_CODE` 2391. No monitoring account or profile is touched.

`backup-failed` runs `backup archivelog all format '/nonexistent-obenhub/arch-%U'` as `oracle` on `ora-au-lab` under the managed script's lock, so one RMAN job ends in error and nothing else changes (no deletion, no parameter, no cron line); `OracleBackupFailed` is expected, and the revert is the managed script's own `rman-backup.sh CDB19 arch`, after which the newest job is completed and the alert resolves. The failed job row stays in the controlfile (21 days). It waits up to 25 min for the minutes around a managed cron job to pass before it starts. That the failed job is recorded as `FAILED` is an assumption the run checks and records.

`restore-validation-failed` (suite `oracle-20261231T105954Z-d98d232`: detected 172.5 s after the start, resolved 267.3 s after the revert started, which validated for 206 s) runs `restore database until time 'sysdate-3000' validate` as `oracle` on `ora-au-lab` under the managed script's lock. The point is before RESETLOGS, so RMAN ends with RMAN-20207 and leaves a `FAILED` row, and reads and changes nothing (seen on `CDB26` and in that run on `CDB19`); `OracleRestoreValidationFailed` is expected. The revert is the managed `rman-backup.sh CDB19 validate`, which reads the backups of the whole database. The run needs a completed validation on record before it starts and records how long the revert's took (`extra.validate_elapsed_s`). It waits up to 50 minutes so that no managed cron job is due within 30 minutes. A killed run leaves the alert firing until the next validation.

`backup-stale` is long (about 5 h) and is not in `suite.txt` (it is listed in `scenarios/long.txt`, which `scripts/check-evidence.sh` reads). It comments out the managed archived log line in the crontab of `oracle` (`lab/oracle/files/cron-pause.sh`, installed as `/usr/local/sbin/obenhub-cron-pause`) until `OracleBackupStale` fires for `archivelog`, then restores the line, compares the whole crontab with the copy taken before, and runs one archived log backup. The alert fires 5 h (`obenhub.backup_age.limit`) after the END of the last completed archived log job, and a daily level job (01:45, not paused) counts too: the scenario prints the expected fire time, bounds the wait at 6 h and refuses to start when that is not enough. A safety net is installed first, a systemd timer on `ora-au-lab` (`obenhub-cron-restore.timer`, enabled, restores at start + 7 h, 5 min after any boot once the deadline has passed, and every 15 min after it until a restore succeeds, without a cap; the runs before the deadline do nothing), so a killed script or box does not leave the line paused. Start it detached: `setsid nohup mise run lab:oracle:scenario backup-stale > ~/work/obenhub-runs/backup-stale-$(date +%Y%m%d).log 2>&1 &`. `BACKUP_STALE_TRIAL_SECONDS=300` holds the pause for 300 s and expects no alert (the limit is a constant recording rule, so the alert itself cannot be shortened); it checks the mechanics only.

`archiver-stuck` lowers `DB_RECOVERY_FILE_DEST_SIZE` of the CDB19 primary with `ALTER SYSTEM ... SCOPE=MEMORY` (never the SPFILE, so an instance restart returns the original) to 90% of (space used - reclaimable space - bytes of flashback logs), all read before the change, and runs `ALTER SYSTEM SWITCH LOGFILE` in the transient systemd unit `obenhub-archiver-stuck` on `ora-au-lab` until ARCH fails to archive to the local destination (`V$ARCHIVE_DEST` destination 1 `ERROR`, ORA-19809) and the online groups wait for archiving. Oracle deletes reclaimable files (archived logs that are applied and backed up, flashback logs past retention) when it needs room (unverified: from memory, not read in the documentation), so the pre-flight requires the new limit to be below the space used minus the reclaimable space, and at least 1 GiB. Flashback logs are subtracted as well because Oracle may delete them under space pressure even inside the retention target (assumption); the reclaimable flashback logs are then subtracted twice, which only lowers the limit. The record has the space used, the reclaimable space and the flashback log count and bytes before, during and after. No table is needed: log switches alone fill the three online groups, so no user or object is created. The alert is `OracleRedoDestinationInvalid` for destination 1: the `oracledb.archive_dest.*` query of the [oracledb-dg pack](../../packs/oracledb-dg) lists the local archive destination as well as the remote ones (its `GAP_STATUS` is empty, so it never reads as a gap), and the local destination reads `ERROR` while the archiver cannot write. The run requires the delivered notification to name destination 1 and `V$ARCHIVE_DEST_STATUS` to read `LOCAL ERROR`. `OracleRecoveryAreaFull` (the same fault seen from the `oracledb.recovery_area.*` series of the [oracledb-backup pack](../../packs/oracledb-backup), collected every 60 s) needs 10 minutes of it: the run ends long before, so that alert is allowed and the record says whether it was delivered. The revert stops the unit first, then restores the saved limit, waits for ARCH to resume (when it has not after 90 s the revert runs `ALTER SYSTEM ARCHIVE LOG ALL` and the record notes it; it was not needed in the kept run), requires a log switch and the pair healthy with no gap, and fails when `FLASHBACK_ON` changed. A failed step is recorded and the later steps still run, and a late re-check retries the stop and the restore. It refuses to start unless the fast-start failover health condition `Stuck Archiver` is `NO` and no Oracle error condition is configured (otherwise a stuck archiver could fail the primary over), destination 1 is `VALID`, and the Collector reports the limit the database reads and destination 1 of both databases as valid (`lab:oracle:collector`). While the archiver is stuck, a fresh login of an account without SYSDBA fails with ORA-00257 (seen with `C##OBENHUB_MON`) and sessions that commit are expected to hang (not tested); the record lists what worked and what did not (a SYSDBA `SELECT`, `dgmgrl`, a fresh `C##OBENHUB_MON` login, which needs `lab/oracle/.env` and is skipped without it, the Collector heartbeat). Nothing is ever deleted by hand from `/u02/fra`.

`enqueue-locks-exhausted` starts one `sqlplus` session in the transient systemd unit `obenhub-enqueue-locks-exhausted` on `ora-au-lab`; in `PDB19` it takes `DBMS_LOCK` user locks (about 5800, derived from the live `ENQUEUE_LOCKS` limit, 6060 on 2026-12-04) until `V$RESOURCE_LIMIT` shows 97 % of the limit and holds them, and the revert is `systemctl stop` of the unit. It creates no user, table or tablespace and writes nothing to the database (design reason: a table lock counts as a DML lock, not as an enqueue lock, measured 2026-12-04). It expects `OracleResourceLimitSaturation` for `enqueue_locks` only; `sessions`, `transactions` and `dml_locks` are unit tests only in this lab (`transactions` and `dml_locks` are `UNLIMITED`, `sessions` is bounded by `PROCESSES`). Suite `oracle-20261204T175409Z-2e8777e` passed it (5829 locks in 4 s, detected after 138.8 s).

`temp-exhausted` creates the temporary tablespace `LAB_TEMP` (one 20 MB tempfile, no autoextend), the user `LAB_TEMP_OWNER` (no authentication, never logged in as) and a scheduler job of that user that enables resumable mode and sorts several hundred MB; the sort hits `ORA-01652` and the statement is suspended within seconds. It expects `OracleResumableSuspended` and `OracleTablespaceUsageHigh` (critical, 2432 of 2560 blocks). The tablespace alert is late by design of the view: `DBA_TABLESPACE_USAGE_METRICS` listed `LAB_TEMP` 155 s to 460 s after the create in three trials (it looks refreshed every 10 minutes, unverified), so the detect window is 900 s. The revert drops the job (force), the user and the tablespace with its tempfile and checks that nothing is suspended.

`undo-exhausted` creates the undo tablespace `LAB_UNDO` (20 MB, no autoextend) and the user `LAB_UNDO_OWNER` with a 40000-row table, and switches PDB19 only with `ALTER SYSTEM SET undo_tablespace = LAB_UNDO SCOPE = MEMORY` inside the PDB (no restart, root and spfile untouched, checked). A reader that holds a cursor while a writer updates and commits gets `ORA-01555`; a transaction without commit gets `ORA-30036` (recorded: it does not reach the alert log), and the same transaction in a resumable session is suspended. It expects `OracleSnapshotTooOld`, `OracleResumableSuspended` and `OracleTablespaceUsageHigh` for `LAB_UNDO`; it asserts that the root sees no `V$UNDOSTAT` row of PDB19 and that `ORA-30036` is absent from the alert log, so there is no `OracleUndoSpaceExhausted`. The revert kills the lab sessions, switches PDB19 back to `UNDOTBS1`, waits for the `LAB_UNDO` rollback segments to go offline, drops user and tablespace and waits for the standby to apply the drop. `OracleSnapshotTooOld` resolves 15 minutes after the last entry, so the run takes about 20 minutes. Evidence: suite `oracle-20261205T014239Z-a6f8e66` in `results/runs.jsonl`.

`long-transaction` creates the user `LAB_LONGTX_OWNER` (no authentication) with a table in `PDB19` and runs one bequeath `sqlplus` in the transient unit `obenhub-long-transaction` on `ora-au-lab`: it inserts a row and stays idle (INACTIVE) with the transaction open. It expects `OracleLongTransaction` (the lab limits are 60 s and 180 s, `inventory.yml`; warning 143 s and critical 263 s after the transaction opened in suite `oracle-20261205T103025Z-203126e`) and requires `OracleLongActiveCall` not to fire and `oracledb.call.oldest_active_age` to stay 0. The revert stops the unit (PMON rolls the transaction back) and drops the user.

`long-active-call` runs one CPU-bound PL/SQL call in `PDB19` (no transaction, `CPUQuota` 50 %) in the unit `obenhub-long-active-call`, and in a second unit one RMAN `sql` command with the same loop for 200 s as the operating system user. It expects `OracleLongActiveCall` (warning 148 s, critical 268 s after the call started in suite `oracle-20261205T103025Z-203126e`), requires `OracleLongTransaction` not to fire, and requires the RMAN session (ACTIVE in the root for more than the limit) to leave `oracledb.call.oldest_active_age` of `CDB$ROOT` at 0. RMAN `BACKUP VALIDATE` is not used: `V$RMAN_BACKUP_JOB_DETAILS` lists it as a `DB FULL` job, and a stopped one is `FAILED` and raises `OracleBackupFailed`. Evidence: suite `oracle-20261205T103025Z-203126e`. In that suite the allowed alerts fired as reasoned (VictoriaMetrics `ALERTS`): `blocking-session` both warnings, `archiver-stuck` the call warning, `temp-exhausted` the call warning and critical and no transaction alert, `undo-exhausted` both warnings; `control` neither.

`recovery-area-full` lowers the same parameter, `SCOPE=MEMORY`, so that
(used - reclaimable) / limit is about 0.98, and forces no log switch during the
fault. The database can then delete reclaimable files and flashback logs, which
moves the ratio: the scenario sets the limit again, at most 6 times, until 3
readings 20 s apart lie between 0.975 and 0.992. It never sets a limit below
used minus reclaimable, and it refuses to start when the primary has a
guaranteed restore point. It fails when the ratio does not settle or
destination 1 is no longer `VALID`; while the fault is held a background
watcher then restores the original limit, again until the database reads it (for
up to 2 hours), also when the script itself was killed. What is left free under that
limit is about 2 % of it (169 MB for the figures read on 2026-12-31; the largest
archived log of the day before was 87 MB and a flashback log is 200 MB), so it
also waits until no managed backup is due within 35 minutes. The flashback logs
the database deletes do not come back. In suite
`oracle-20261231T042812Z-5d3066c` the ratio stayed at 0.98 from the first
setting on, 4 of 9 flashback logs were gone within seconds, the critical alert
was delivered after 265 s and the warning after 685 s.

`redo-switch-storm` runs a shell loop in the transient unit `obenhub-redo-switch-storm` on `ora-au-lab`, one short bequeath `sqlplus` per `ALTER SYSTEM SWITCH LOGFILE` (one long PL/SQL call would itself fire `OracleLongActiveCall`) with a 2 s pause, for at most 1500 s, ending early when one switch takes longer than 20 s (two thirds of the 30 s fast-start failover threshold). It creates no object and changes no group, archiver or recovery area setting; the other scenarios already force a switch every 20 to 24 s on this pair. It expects `OracleRedoLogSwitchRateHigh` (lab limit 120 an hour, `inventory.yml`) and `OracleRedoCheckpointNotComplete` for `CDB19`, and neither `OracleRedoArchivalRequired` nor `OracleRedoNoArchivedGroup` (those are `archiver-stuck`'s: the ACTIVE groups of the storm are archived); suite `oracle-20261206T011053Z-0cbe5b2`: 102 switches in 568 s (about one every 5.6 s, the slowest 4.5 s), the two alerts delivered 563 s (rate) and 345 s (checkpoint) after the start, lag 0 s throughout. The rate alert resolves about 30 minutes after the stop (the window of the series) and the log alert when its sliding 15 minute count is back to 40, so the run waits up to 45 minutes. `archiver-stuck` expects `OracleRedoNoArchivedGroup` (every non-current group unarchived: delivered 167 s after the injection in suite `oracle-20261206T011053Z-0cbe5b2`; in the 2026-12-05 trial it was stable and resolved 80 s after the revert), also `OracleRedoArchivalRequired`, and settles for 18 minutes. No other scenario allows it: `apply-stopped`, `transport-cut` and `backup-failed` kept `archived.count` above 0 in their 2026-12-05 trials and passed without unexpected alerts in suite `oracle-20261206T011053Z-0cbe5b2`, and the others either do not switch logs (`primary-restricted`, `standby-restart`: checked by grep) or leave the archiver running (`fsfo-failover`, `backup-stale`, `control`).
`resource-manager-throttling` (ADR 0010 tier 2, group 3; suite `oracle-20261207T053106Z-2badb76`: alert 487.5 s after the injection, resolved 68.5 s after the revert; it started with no window open; suite `oracle-20261209T040415Z-b0e6972` (the suite stopped later at another scenario, this run passed) started at 08:17Z inside the `TUESDAY_WINDOW` of `PDB19` and closed it (`window_closed` `PDB19:TUESDAY_WINDOW`): alert 533.2 s after the start, resolved 71.8 s after the revert; a trial run of 2026-12-06 at 23:40Z closed a hand-opened `SUNDAY_WINDOW` in the root and PDB19: alert 493.3 s after the injection, resolved 69.7 s after the revert; suite `oracle-20261209T094632Z-0d3d95f` passed with no window open; an earlier trial's first attempt failed in its revert on ORA-29368 from `DELETE_CONSUMER_GROUP` after `DELETE_PLAN_CASCADE`) creates `LAB_RM_GROUP`, the PDB plan `LAB_RM_PLAN` (that group `mgmt_p1` 50 with `utilization_limit` 10, `OTHER_GROUPS` 50) and a mapping of the module `lab-resource-manager-throttling` to the group in `PDB19` of the `CDB19` primary through `DBMS_RESOURCE_MANAGER` and a pending area, starts the transient unit `obenhub-resource-manager-load` (three bequeath `sqlplus` sessions, each a loop of 15 s CPU-bound PL/SQL calls so that `OracleLongActiveCall` never sees a call over its 60 s lab limit, `CPUQuota` 150 percent of 4 vCPU, `RuntimeMaxSec`, and an `ExecStopPost` that sets the PDB plan back; that VM-side safety net was not exercised in the suite or in any trial, only the revert from the shell was) and then runs `ALTER SYSTEM SET resource_manager_plan = 'LAB_RM_PLAN' SCOPE = MEMORY` inside `PDB19`; no password is used (the sessions are mapped by module, not by user, because OS-authenticated SYSDBA sessions would otherwise be `SYS`). `OracleResourceManagerThrottling` is expected and its labels must name `PDB19`, `LAB_RM_PLAN` and no window. Not touched: the root's `resource_manager_plan` (empty on the lab; Oracle enables `DEFAULT_CDB_PLAN` in the root by itself while a PDB plan with CPU directives is on and no CDB plan is set, so the scenario records the root's current plan before, during and after and fails if it is not back), `CDB19B`, `CDB26`, the standby. The revert (exit trap, three attempts) stops the unit, sets the PDB's parameter back to the value read at the start, deletes mapping, plan and group, and checks both current plans and the pair. The lab's maintenance windows (`DBA_SCHEDULER_WINDOWS`, read 2026-12-06 and 2026-12-09) are `MONDAY_WINDOW` to `FRIDAY_WINDOW` at 22:00 for 4 hours and `SATURDAY_WINDOW` and `SUNDAY_WINDOW` at 06:00 for 20 hours, in each container's scheduler time zone (`DEFAULT_TIMEZONE` of `DBA_SCHEDULER_GLOBAL_ATTRIBUTE`): `Etc/UTC` in the root, `PST8PDT` in `PDB19` (read 2026-12-09). In winter the `PDB19` windows therefore open at 06:00 UTC on Tuesday to Saturday and at 14:00 UTC on Saturday and Sunday, an hour earlier in summer; that is why the run of suite `b0e6972` found only the `PDB19` window open at 08:17Z. A window that is open when the scenario starts (its plan active in the root or `PDB19`, `V$RSRC_PLAN_HISTORY`) is closed by the scenario with `DBMS_SCHEDULER.CLOSE_WINDOW` as the first step of the injection, after the read-only pre-flight, and the run records `window_closed`; the revert does not reopen it, Oracle opens it at its next scheduled start (a closed window stays closed until then) and the automatic maintenance tasks running in a closed window are stopped (Oracle behaviour, unverified: no document read). The `window_closed` field lists what was actually closed (for example `root:SUNDAY_WINDOW,PDB19:SUNDAY_WINDOW`). A window that would open within the run (the next 45 minutes, `HOLD_CAP` plus 1200 s = 2700 s, in the root or in `PDB19`, each with its own `DBA_SCHEDULER_WINDOWS`) is still refused in the pre-flight, so a suite must not reach this scenario in the 45 minutes before a window opens in either container (in winter: 22:00 and 06:00 UTC on weekdays, 06:00 and 14:00 UTC on weekends). The 10 percent cap of `utilization_limit` was not observed: in the trial of 2026-12-06 the three sessions used about 1.4 CPUs (CPU use was not measured in the suite run), close to the 1.5 CPU OS quota of the burner unit, so the OS quota rather than Resource Manager may be what held them (unverified). `cpu_count` is 4 in the `CDB19` root and in `PDB19` (both default, read 2026-12-06); `utilization_limit` is assumed to be a percentage of the CPU available to the PDB, which would be 0.4 CPU (assumption).

`tm-lock-unindexed-fk` (ADR 0010 tier 2, group 4; suite `oracle-20261209T201542Z-af26038`, after the rewrite of the foreign-key query: alert 425.2 s after the start, resolved 322.7 s after the revert started) creates the user `LAB_TM_OWNER` (`NO AUTHENTICATION`, never logged in as; no password anywhere), `LAB_TM_PARENT` (10 rows) and `LAB_TM_CHILD` (3 rows, a foreign key to the parent with no index) in `PDB19` of the `CDB19` primary, and starts the transient unit `obenhub-tm-lock` (`RuntimeMaxSec` 1800 as the VM-side net) with four bequeath `sqlplus` sessions: one updates a child row and keeps its transaction open, three delete parent rows that have no child and wait on `enq: TM - contention` (the scenario reads `V$SESSION` and requires requested mode 4 on the child table's object id). `OracleTMLockContention` is expected; `OracleBlockedSessions`, `OracleLongTransaction` and `OracleLongActiveCall` are allowed because the same sessions cross their lab limits (they fired 132, 147 and 162 s after the start in the trial of 2026-12-07). The scenario asserts `oracledb.foreign_key.unindexed.count` for `PDB19` / `LAB_TM_OWNER` is 1 (the 5 minute receiver `sql_query/primary_slow`; first sample 249 s after the tables existed in the trial) and that no other owner has a series, records `V$SYSTEM_EVENT` before, at the alert and at the revert (3 waits and 1223.3 s at the alert in the suite while the three sessions were still waiting: the time of waits still running was already credited, one run, other events not measured), and that the lag stays 0 s. It also requires a [lock record](../../packs/oracledb-dg/README.md#lock-records) of a waiter on `enq: TM - contention` with the child table's object id (suite `oracle-20261231T130845Z-0bd2779`: 39 records). The revert stops the unit, waits for the transaction and sessions to end and drops the user with `CASCADE`. It needs the Collector deployed with `queries-slow.yaml` (`mise run lab:oracle:collector`) and the lab's vmalert recreated. The `RuntimeMaxSec` net was not exercised in the trial.

`cursor-contention` (ADR 0010 tier 2, group 5; suite `oracle-20261209T094632Z-0d3d95f`: mutex alert 519.8 s after the start, version alert 939.8 s, resolved 187.3 s and 262.3 s after the revert started; three trial runs of 2026-12-07 from a worktree came before it, the first failed only on an unexpected `OracleLongActiveCall`, now allowed) creates `LAB_CUR_OWNER` (`NO AUTHENTICATION`, never logged in as; no password anywhere) with one 10-row table in `PDB19` of the `CDB19` primary and starts the transient unit `obenhub-cursor` (`RuntimeMaxSec` 2600 as the VM-side net) with sessions that are bequeath sysdba `sqlplus`, at most 4 (`cpu_count` is 4): one session executes one statement 120 times under 120 values of `optimizer_index_cost_adj` (120 child cursors, 119 with `OPTIMIZER_MISMATCH`) and ends; three execute in a loop a statement of 500 `UNION ALL` branches while the fourth runs `DBMS_STATS.GATHER_TABLE_STATS(..., no_invalidate => FALSE)` on the table every second, and the three wait on `cursor: pin S wait on X` (0.8 to 1.2 s per second in the trials and about 0.9 in the suite, arithmetic in the runbook; which cursor they wait for was not established). The calls are long on purpose (one PL/SQL loop per session) and are bounded by the hold cap of 2400 s and the unit's `RuntimeMaxSec`; that is why `OracleLongActiveCall` is allowed. `OracleCursorMutexContention` and `OracleHighCursorVersionCount` are expected, `OracleLongActiveCall` is allowed (the long calls above). The scenario needs the Collector deployed with `queries-slow.yaml` and the lab's vmalert recreated. The pre-flight is read-only and refuses a lab user, unit, session or cursor that exists, a version gauge for `PDB19` above 20 in the last 10 minutes (the gauge of a run stays up to 15 minutes after the purge: a second run right after the first is refused) and an active version alert. A lab cursor left by a failed purge keeps refusing runs until the shared pool ages it out or it is purged by hand with `DBMS_SHARED_POOL.PURGE` on the rows that the scenario's predicate lists (module `lab-cursor`, parsing schema `LAB_CUR_OWNER`, the two marked statements); the revert of a run that started does this itself. The revert stops the unit (or kills the sessions of module `lab-cursor`), purges the lab rows of `V$SQLAREA` one by one (the two marked statements, module `lab-cursor` and parsing schema `LAB_CUR_OWNER`, so the recursive statistics statements go too; no flush of the shared pool; the rows before and after are logged and each failure is a FAILS entry), drops the user with `CASCADE` (a failure does not skip the later steps) and waits for the pair; the optimizer statistics history of the dropped table (one gather per second of load) is not removed. The whole run takes about 20 minutes because the version alert holds 10 minutes behind a 5 minute receiver. What was not exercised live: a failing stop, purge or drop (the revert paths for them; the failing drop was run against stubs only, which showed that the later steps still run), and `RuntimeMaxSec` as the only way out.

`sequence-contention` (ADR 0010 tier 2, group 6; suite `oracle-20261209T094632Z-0d3d95f`: alert delivered 440.1 s after the start, resolved 296.5 s after the revert started; a trial run of 2026-12-08 from a worktree came before it) creates `LAB_SEQ_OWNER` (`NO AUTHENTICATION`, never logged in as; no password anywhere) with two sequences, `LAB_SEQ_NOCACHE` (`NOCACHE`) and `LAB_SEQ_CACHE5` (`CACHE 5`), in `PDB19` of the `CDB19` primary and starts the transient unit `obenhub-seq` (`CPUQuota` 300 %, `RuntimeMaxSec` 1800 as the VM-side net) with three bequeath sysdba `sqlplus` sessions (`cpu_count` is 4) that each call `NEXTVAL` of the NOCACHE sequence in a PL/SQL loop of 10 seconds, end, and start again until the hold cap of 1500 s: unlike the group 4 and 5 scenarios no call is long and no transaction stays open, so `OracleLongActiveCall` is not allowed. `OracleSequenceContention` is expected; the scenario asserts that a session waiting on `row cache lock` shows cache id 13, `dc_sequences` in `V$ROWCACHE`, and that the inventory (`oracledb.sequence.nocache.count` and `oracledb.sequence.small_cache.count`, the 5 minute receiver) for `PDB19` rises by one each against `DBA_SEQUENCES` read in the pre-flight while neither gauge changes for the other containers. In the runs of 2026-12-08 and the suite run only `row cache lock` appeared, about 1.9 s per second (`enq: SQ - contention` did not: no row in `V$SYSTEM_EVENT`); the scenario records `V$SYSTEM_EVENT`, `redo size` and the `LAST_NUMBER` of the sequence as a measure of the `NEXTVAL` calls (unverified: it may be one above the calls). It also requires an [activity sample](../../packs/oracledb-dg/README.md#activity-samples) of `PDB19` sessions on `row cache lock` (suite `oracle-20261231T130845Z-0bd2779`: 26 records). The pre-flight is read-only and refuses a lab user, unit or session that exists, a recovery area of the primary or the standby above 70 % used (the load writes redo, 200 MB in 157 s in a manual run, 178 MB in 475 s in the trial run and 578 MB in 472 s in the suite run, and the standby archives it; 70 % leaves room for a run under the 85 % of `OracleRecoveryAreaFull`, a project choice, and the percentages of both databases are logged), a 1-minute load average of 1 or more on the primary host for 5 minutes (the scenario before it in the suite leaves it above 1 for a while), a `cpu_count` below 4, an effective `obenhub.oracledb.sequence_wait.limit` above 1 (the load gives about 1.9 s per second), and an inventory gauge for `PDB19` (last 10 minutes) that differs from `DBA_SEQUENCES` (the gauge of an earlier run, which clears 10 minutes after its last sample at most, or a Collector without `queries-slow.yaml`). The revert stops the unit (if that fails, a loop of at most 120 s kills the sessions of module `lab-seq` and tries to drop the user until both are gone: one kill pass is not enough, a worker killed between two sessions starts a new one), drops the user with `CASCADE` (a failure sets the result and does not skip the later steps) and waits for the pair. It needs the Collector deployed with `queries-slow.yaml` (`mise run lab:oracle:collector`) and the lab's vmalert recreated. Not exercised live: a failing stop or drop (the loop was run with stubs only), and `RuntimeMaxSec` as the only way out.

`sql-plan-change` (ADR 0010 tier 2, group 7; suite `oracle-20261209T201542Z-af26038`: the top-query record 529 s after the load started, 42 executions, 108.6 s elapsed, 4.86 million buffer gets, rank 1 of 20, the next 3.2 s in `CDB$ROOT`; the trials of 2026-12-09 from a worktree are described below) expects no alert: several plans per statement are normal under adaptive cursor sharing and top SQL is not alerted (runbook section "Top SQL and statements with several plans"). It creates `LAB_PLAN_OWNER` (`NO AUTHENTICATION`, never logged in as; the sessions are `sysdba` with `current_schema` set to it, so `V$SQL` shows it as the parsing schema; the pack's gauge leaves Oracle-maintained schemas out and `SYS` would not be counted) with a 30000 row table in `PDB19` (50 rows `'Y'`, 29950 `'N'`, index and histogram on `FLAG`) and runs eight calls of one bind statement in one session (`Y,Y,N,N,N,Y,N,N`): three children and two plan hashes (index range scan and full scan, both bind aware) in all three hand trials and in every scenario run. In the transient unit `obenhub-plan` on `ora-au-lab` (`CPUQuota` 100 %, `RuntimeMaxSec` 2000 as the VM-side net, the loop itself capped at 1800 s so that it outlasts the scenario's longest sequence of waits, 1740 s) a loop then runs one self-join of the table (about 2.7 s per execution at that quota) with a 6 s pause after each, about every 9 s. The scenario waits for the primary's `oracledb.sql.multi_plan.count` and `oracledb.sql.max_plan_count` of `PDB19` to rise from 0 to 1 and 2 against `V$SQL` while `CDB$ROOT` stays at 0 statements with several plans and at most 1 plan per statement (`0|1`, the pre-flight baseline), and for the `db.server.top_query` record of the self-join in VictoriaLogs: its fields are compared with `V$SQL` (sql_id, container, plan hash, executions, elapsed time and buffer gets above 0, no plan attribute) and its rank among the 20 records of the same collection is recorded, not asserted. In the run that passed after the audit round (`obenhub-runs/t2g7/new-rows-r2.jsonl`) the gauges rose 330 s after the plan statement and the record arrived 709 s after the load started (39 executions, 116.4 s elapsed, 4.62 million buffer gets, rank 1; the next, 17.0 s, was the pack's own foreign-key query, rewritten since and now 0.06 to 0.32 s per execution in the lab, `packs/oracledb-dg/queries-slow.yaml`); in an earlier run the foreign-key query (one execution of 37 s in that collection) ranked first and the self-join second with 18.3 s. After the revert the gauge of `PDB19` was back at 0 at the first collection after the stop (299 s). The revert stops the unit (if that fails it kills the sessions of module `lab-plan` and drops the user in a loop until the user, the sessions and the unit are gone), drops the user, then purges the cursors of the markers and of the lab module with `DBMS_SHARED_POOL.PURGE` (the same call as `cursor-contention`; the drop comes first so that a background job such as SQL Analyze cannot parse a statement as the owner between the purge and the drop), each step continuing on failure. The first top-query record of a statement is only seen at the second collection after its cursor appeared (receiver, contrib v0.166.0), so the scenario takes up to two 5 minute intervals; the pre-flight needs 10 MB free in the default tablespace of `PDB19`, a quiet host (load average) and the gauge to equal `V$SQL`. The receiver and its grants are described in the pack README.
`open-cursors-exhausted` (ADR 0010 tier 2, group 8; suite `oracle-20261210T041516Z-84a6604`: alert delivered 357.4 s after the start, resolved 97.3 s after the revert started; the trial run of 2026-12-10 from a worktree: alert delivered 362.8 s after the start, resolved 116.0 s after the revert started) creates nothing in the database: no user, no object, no parameter, nothing in the root or on the standby. It starts the transient unit `obenhub-cur` (`CPUQuota` 50 %, `RuntimeMaxSec` 1600 as the VM-side net) with one bequeath sysdba `sqlplus` session of `PDB19` that opens `DBMS_SQL` cursors until its `opened cursors current` is 95 percent of `open_cursors` (read in the session, 300 in the lab; 284 were open at the alert) and then makes one `dbms_session.sleep(45)` call after the other for up to 1500 s, so every call is under the 60 s limit of `OracleLongActiveCall` and the handles are gone while the cursors stay open (a cursor leak). The alert is `OracleOpenCursorsNearLimit` (above 0.9 of `open_cursors` for 5 minutes, group 8): the scenario asserts that the receiver's gauge of `PDB19` read at least 0.9 of the limit at the alert and that no other container was above half of its own. ORA-01000 is not provoked (the manual measurement that it comes at a count of 301 of 300 is in the runbook). The pre-flight is read-only and refuses when the group 8 queries are not deployed (the receiver's `oracledb.session.cursor.limit` of `PDB19` must equal `open_cursors` read in the database), when any user session of `PDB19` or the gauge of the last 10 minutes is still above half of the limit after waiting up to 11 minutes for both to fall (the gauge of an earlier scenario stays up to 10 minutes), or when a lab limit would keep the alert from firing; it does not wait for a quiet host because the session uses no CPU. The revert stops the unit, kills any session of the module `lab-cursors` if that fails (the loop was exercised only with stubs, `obenhub-runs/t2g8/stub-revert.log`), waits until the gauge is back under half of the limit and the pair is healthy, and reports each failing step. Before, at the alert and after figures (cursors of the busiest session from the database and from the receiver, instance-wide cursors, PGA and its over allocation count, lags, heartbeats) are in the `extra` field of the row. The trial row is in `obenhub-runs/t2g8/new-rows.jsonl`; the evidence rule of AGENTS.md still wants the scenario in a full suite on `main`.

`parallel-downgrade` (ADR 0010 tier 2, group 9; suite `oracle-20261210T191557Z-67b8016`: alert delivered 695.5 s after the start, resolved 354.5 s after the revert started; the trial run of 2026-12-10 from a worktree: alert delivered 678.3 s after the start, resolved 384.6 s after the revert started) creates `LAB_PAR_OWNER` (`NO AUTHENTICATION`, never logged in as) with a 1000 row table and a `PARALLEL_ENABLE` function `NAP` that sleeps, in `PDB19` of the `CDB19` primary, and starts the transient unit `obenhub-par` (`CPUQuota` 100 %, `RuntimeMaxSec` 1800 as the VM-side net) with three bequeath sysdba sessions in PL/SQL calls of 20 seconds (under the 60 s limit of `OracleLongActiveCall`): the blocker runs `/*+ parallel(t 80) */` statements, 80 being `parallel_max_servers` (read, never changed), each holding all servers for about 7 seconds, and two probers run `/*+ parallel(t 8) */` queries every 2 seconds, which get no server and run serial. `OracleParallelDowngradedToSerial` (more than 5 in each 5 minute window for 10 minutes, group 9) is expected; the scenario asserts that the receiver's 5 minute increase for `PDB19` was above 5 at the alert and records the other containers' increase (the root's counter moves too, 535 against 288 in the trial; not asserted). The parallel servers are processes of the instance, not of the unit: `CPUQuota` does not bound them, the statements sleep instead of computing, and the servers stay idle after the revert (80 of 80 at the alert, 0 `IN USE` after, 10 left between 4 and 5.5 minutes after the last statement in a later manual poll, `fixB2-px-shrink.log`); the pre-flight refuses a `parallel_max_servers` outside 16 to 100, a `parallel_degree_policy` other than `MANUAL` (with AUTO statements are queued, not downgraded), less than 3000 MB available on the host, servers `IN USE`, a load average of 1 or more after 5 minutes, and a downgrade series that rose in the last 10 minutes (waited for up to 11 minutes, because an earlier run or a Collector restart keeps the 5 minute increase true). There is no redo retries alert (dropped: the counter also rises under ordinary scenario load, see the pack README); the scenario records the counter `oracledb.redo.retries` in its extra JSON. Revert: `systemctl stop` of the unit, else the sessions are killed and the user dropped in a loop (not exercised, neither live nor with stubs), then `DROP USER ... CASCADE`, no server `IN USE`, the pair healthy.

`scheduler-job-failing` (ADR 0010 tier 3, group 1; suite `oracle-20261212T175207Z-4bd4df9`: `OracleSchedulerJobFailed` and `OracleSchedulerJobRunningLong` delivered 732.1 s after the start, `OracleSchedulerJobBroken` 1032.1 s, resolved 596.4 s after the revert started; two trials on 2026-12-12 from a worktree, the second passed: logs `trial1.log` and `trial2.log` under `obenhub-runs/t3g1`, not in git) creates `LAB_SCHED_OWNER` (`NO AUTHENTICATION`, `CREATE JOB` only: jobs ran without `CREATE SESSION` in a manual test, never logged in as) in `PDB19` of the `CDB19` primary with two jobs made by `SYS`: `LAB_SCHED_FAIL` raises ORA-20001 every minute (`max_failures` 3, `auto_drop` FALSE) and `LAB_SCHED_LONG` sleeps 2400 s with `max_run_duration` 60 s. `OracleSchedulerJobFailed`, `OracleSchedulerJobBroken` and `OracleSchedulerJobRunningLong` (warning, each after the 5 minute receiver and a 10 minute hold) were delivered 695 s, 995 s and 995 s after the start in the second trial (902.9 s all three in the first) and resolved 594.2 s (first 611.2 s) after the revert started; detection is waited for up to 1500 s and the second trial took 27 minutes from the start to the result (inject 125 s, detection 995 s, revert and resolution about 10 minutes). The job was `BROKEN` with `FAILURE_COUNT` 3 after 125 s; the sleeping job ran on to 943 s past its 60 s maximum. No other alert fired (`OracleLongActiveCall` does not: the job slave's session shows `SYS` and the wait class Idle). It changes no parameter and touches nothing but `PDB19` of the primary. The pre-flight refuses a run while any `oracledb.scheduler.job.*` series has a sample in the last hour, an alert of the three is pending or firing, the user exists, a net unit is loaded, or `job_queue_processes` of `PDB19` is 0; the run details of a dropped user's jobs stay in the log for the one-hour window of `failed_runs` (trial 2 counted the failed runs of trial 1 in the same names), so a second run is refused for an hour. Revert: stop and drop both jobs (force), kill the job slave's session (`STOP_JOB` leaves the session of a sleeping job, which blocks `DROP USER` with ORA-01940), `DROP USER ... CASCADE`, wait for no running job and no session, stop the net timer `obenhub-sched-net` only if the drop and the wait succeeded (otherwise it stays armed and the run says so; a transient timer on `ora-au-lab` that 3000 s after the start stops every job of the user, sleeps 10 s, kills the user's sessions once, sleeps 3 s and drops the user, without `DROP_JOB` or a wait for the sessions, so a surviving session makes its drop fail; not exercised), pair healthy; each failing step is reported and the next still runs. In `suite.txt` before `control`: the suite grows by about 27 minutes.

`invalid-objects-unusable-index` (ADR 0010 tier 3, group 2; suite `oracle-20261213T070318Z-de057d4`: `OracleUnusableIndex` delivered 851.0 s after the start, resolved 596.6 s after the revert started; two trials on 2026-12-13 from a worktree: logs `trial1.log` and `trial2.log` under `obenhub-runs/t3g2`, not in git; both passed: trial 1 in suite mode, trial 2 with `INVALID_FIRE=1`) creates `LAB_INV_OWNER` (`NO AUTHENTICATION`, quota 20 MB on `USERS`, never logged in as; without the quota the table is created but its `INSERT` fails with ORA-01950, `m5.log`) in `PDB19` of the `CDB19` primary with a 5000 row table `ITEMS` (primary key `ITEMS_PK`, non-unique index `ITEMS_CODE_IX`), a procedure `ITEMS_EXTRA_SUM` and a view `ITEMS_V` that read its column `EXTRA`, all made by `SYS` through `ALTER SESSION SET CURRENT_SCHEMA`. The injection drops `EXTRA` (the procedure and the view are `INVALID` at once; a call and a select each fail, ORA-06550 with PLS-00905 and ORA-04063, and both are still `INVALID` after them, so nothing recompiles them) and runs `ALTER TABLE ITEMS MOVE` without `UPDATE INDEXES` (both indexes `UNUSABLE`); one `INSERT` then fails with ORA-01502 (recorded in the extra JSON with the four states). `OracleUnusableIndex` (warning, 10 minute hold) is expected: delivered 775.4 s (trial 1) and 756 s (trial 2) after the start, resolved 595.8 s after the revert started in trial 1. In trial 2 `OracleInvalidObjects` was delivered 3755.6 s after the start and resolved 611.0 s after the revert started (the scenario took 73 minutes from the start to the result line). `OracleInvalidObjects` (info, hold 1 hour) is not waited for in the suite, which would add about an hour: the scenario asserts that the series exist for `PROCEDURE` and `VIEW`, that the rule has the owner pending (vmalert's `ALERTS` series), that the unusable count peaked at 1 and the invalid count at 1 and that no other owner has a series since the start; with `INVALID_FIRE=1` in the environment it waits for the info alert as well (up to 4800 s, the net timer 7800 s). The scenario takes about 24 minutes in the default mode (trial 1: start 03:41:46, result 04:05:10 UTC, detection 13 minutes, resolution 10 minutes); both trials were smoke runs from the worktree (`suite` null in their rows); in suite `oracle-20261213T070318Z-de057d4` it took 25 minutes (start 13:54:31, end of its row 14:19:09 UTC). No parameter is changed and nothing but `PDB19` of the primary is touched; the standby is `MOUNTED` and cannot read the `CDB_` views (ORA-01219) and the slow receiver reads the primary only, so each alert exists once. The pre-flight refuses a run while a series of the group has a sample in the last 10 minutes, one of the two alerts is pending or firing, the user exists or a net unit is loaded. Revert: kill the user's sessions (none expected), `DROP USER ... CASCADE` (the objects go with it), wait for no user and no session, stop the net timer `obenhub-invalid-net` only if the drop succeeded (otherwise it stays armed and the run says so; a transient timer on `ora-au-lab` that drops the user itself 3000 s after the start, 7800 s with `INVALID_FIRE=1`, and exits non-zero if the drop fails; this path was not exercised), pair healthy.

`stale-statistics` (ADR 0010 tier 3, group 3; suite `oracle-20261213T200812Z-e306862`: series read 234.1 s after the start, pending state ended 587.7 s after the revert started; one trial on 2026-12-13 from a worktree: log `trial1.log` under `obenhub-runs/t3g3`, not in git; passed, a smoke run, `suite` null) creates `LAB_STALE_OWNER` (`NO AUTHENTICATION`, quota 20 MB on `USERS`, never logged in as) in `PDB19` of the `CDB19` primary with `ORD` and `LCK` (5000 rows each, statistics gathered, `LCK` locked with `DBMS_STATS.LOCK_TABLE_STATS`) and `NOSTAT` (100 rows, never gathered), then updates 600 rows of `ORD` (12 percent; STALE_PERCENT is 10 and 501 of 5000 was stale, 500 not, measured) and 2500 of `LCK`. No parameter or preference is changed. `OracleStaleStatistics` (info) holds 26 hours, so no run of the scenario waits for it: the scenario takes the three series (stale 2, missing 1, locked and stale 1, read by the 5 minute receiver) as its detection, so `seconds_to_detect` is the time to the series (285.3 s in the trial, the first collection after the injection, and `extra.detect_kind` says `series`), asserts that the rule is pending exactly once for the owner, that the standby has no series and no other owner has one, and waits after the drop until the pending state has ended (583.6 s in the trial); the hold is proven by the unit tests. The suite grows by about 15 minutes (the trial took 15.5 minutes from the start to the result; in suite `oracle-20261213T200812Z-e306862` it took 15 minutes, start 02:49:31, end of its row 03:04:09 UTC). The automatic statistics job is not stopped and no maintenance window is closed: the scenario waits up to 600 s for a running job (`ORA$AT_OS_OPT`) before it starts and fails with a reason when the statistics operations on the owner's tables change during the run, so a job that starts inside the 15 minutes (an estimate, 15 to 20 minutes of a 4 hour job interval, so 6 to 8 percent of the runs that fall in a window and none outside; not measured) is reported as that and not as a missing series. The user is dropped by the exit trap and by a VM-side transient timer `obenhub-stale-net` after 3000 s.

`guaranteed-restore-point` (ADR 0010 tier 3, group 4; suite `oracle-20261214T211412Z-2a2f68a`: series read 48.6 s after the start, pending state ended 92 s after the restore point was dropped; two trials on 2026-12-14 from a worktree, logs `trial1.log` and `trial2.log` under `obenhub-runs/t3g4`, not in git; trial 2 passed, a smoke run, `suite` null; trial 1 failed in the revert on a flashback-log-count check that was then removed) creates `LAB_GRP_OWNER` (`NO AUTHENTICATION`, quota 400 MB on `USERS`, never logged in as) in `PDB19` of the `CDB19` primary with a table `T` of 400000 rows (about 50 MB), then a guaranteed restore point `LAB_GRP_<time>` of the whole CDB (`CREATE RESTORE POINT ... GUARANTEE FLASHBACK DATABASE` in the root), then updates every row, so the flashback logs grow (`STORAGE_SIZE` 200 MB at the creation, 400 MB after the update, recovery area use about +390 MB per run). Expected from the fast receiver: `oracledb.restore_point.guaranteed.count` 1, `.oldest_age` growing and `.storage` above 0 for container `CDB` on `CDB19`, none from the standby (its copy `LAB_GRP_<time>_PRIMARY` is a normal restore point). `OracleGuaranteedRestorePointOld` has a production threshold of 86400 s; the lab records 120 s in its `inventory.yml`, so in suite mode the rule is asserted pending once the oldest age has passed 120 s (no log records the pending time) and the run ends before the 10 minute hold; `GRP_FIRE=1` waits for the delivered alert (about 15 minutes, not run yet). Flashback Database is not switched and no parameter is changed. Pre-flight refusals (all before any change): a restore point on either database, the user, a loaded `obenhub-grp-net` unit, a series of the group in the last 10 minutes (so a second run needs 10 minutes after the first), the alert pending, a pair not synchronized, less than 4096 MB free in the primary's recovery area (7409 MB free at the feasibility read of 2026-12-14, `p1-primary.log`; 7830 MB at the pre-flight of trial 1) or a standby area over 70 percent unreclaimable. The revert drops the restore point and the user (three attempts each, a failure does not stop the next step), waits until the pending state ends and keeps a transient timer `obenhub-grp-net` (3000 s) on `ora-au-lab` as a net. The flashback logs are not asserted: they stayed (8 files, 13217 MB) 5 minutes after the drop in trial 1, so the suite grows the recovery area by about 390 MB until they age out of the 24 hour retention target (inferred). The suite grows by about 5 minutes. `stby_rp` (the scenario's read of the standby's restore points) was changed after both trials (empty-row output under `pipefail`, tested with a stub, not live), and the net timer's exit-code form and the validation of the recovery area figures were written after them, so the first suite run is the first live run of the current script. Repeated runs: each run leaves about 390 MB of flashback logs for the retention target (inferred), and with 6873 MB free after trial 2 and a 4096 MB margin about the 7th run within a day refuses itself in the pre-flight (fail-closed).

`tablespace-offline` (ADR 0010 tier 3, group 5; suite `oracle-20261215T212039Z-2363d47`: series read 87.5 s after the start, pending state and series ended 96 s after the tablespace was dropped; trials on 2026-12-15 from a worktree, logs `trial1.log` and `trial2.log` under `obenhub-runs/t3g5`, not in git; smoke runs, `suite` null) creates `LAB_TS5` (one datafile of 5 MB, `AUTOEXTEND OFF`, in the directory of PDB19's own datafiles, no other object) and reads one more datafile in PDB19 on both databases (`oracledb.datafile.count`, `queries.yaml`, 15 seconds). It takes the tablespace `OFFLINE NORMAL`, waits for `oracledb.tablespace.not_online.count` with status `OFFLINE` (`queries-primary.yaml`, 15 seconds, primary only), checks the primary's `oracledb.datafile.not_online.count` of 1, records the standby's `V$DATAFILE` status of the file, checks that `OracleTablespaceOffline` is pending exactly once and not firing, then brings it online and `READ ONLY`, checks the series with status `READ ONLY` and that the offline series and the pending state end (read only is not alerted), and drops it with its datafile; the revert also checks the file is gone on both VMs and the pair healthy. The stock `oracledb.tablespace.status` metric was tried first and is not used: an offline or read only tablespace has null usage columns and the receiver skips it (runbook section `OracleTablespaceOffline`). `TS5_FIRE=1` instead waits for the delivered alert and skips the read only step (not run). `OracleDatafilesNearLimit` is unit-test only: `DB_FILES` is static and the lab is at 11 of 200 files (12 while `LAB_TS5` exists), so no lab limit is recorded (it would hold the alert pending in every other scenario); the run asserts the `DB_FILES` series equals the parameter and the ratio read from the series. Prerequisites: `STANDBY_FILE_MANAGEMENT` `AUTO` on both databases, every tablespace ONLINE, 1 GB free in the datafile directory of both VMs, a net unit `obenhub-ts5-net` not loaded, no `oracledb.tablespace.not_online.count` sample in the last 10 minutes (a second run right after the first refuses), the Collector deployed with the new `queries.yaml` and `queries-primary.yaml` (`mise run lab:oracle:collector`). The unit `obenhub-ts5-net` drops the tablespace 3000 seconds after the start if the script is killed.
`sysaux-growth` (ADR 0010 tier 3, group 6; suite `oracle-20261215T212039Z-2363d47`: growth read 89.4 s after the start, released 46 s after the drop; one trial on 2026-12-15 from a worktree, log `trial1.log` under `obenhub-runs/t3g6`, not in git; passed, a smoke run, `suite` null) creates `LAB_SX6` (`NO AUTHENTICATION`, quota 200 MB on `SYSAUX`, never logged in as) in `PDB19` of the `CDB19` primary with a table of 60000 rows of about 1000 bytes in the tablespace `SYSAUX`. It asserts that `oracledb.tablespace_size.usage` of `SYSAUX` rises, that the sum of `oracledb.sysaux.occupant.usage` for `PDB19` does not (a user table is no occupant of `V$SYSAUX_OCCUPANTS`: the trial measured a change of 0 against a table of 75497472 bytes), that the occupant series number as many as the rows of the view, that the standby has no series of the group, and after the drop that the space and the series come back. The thresholds in the script header were set before the trial and the trial passed with them (the usage series was read 89.1 s after the start). No alert is expected: `OracleTablespaceUsageHigh` is the tablespace rule and `SYSAUX` of `PDB19` is 2 percent full.

`idle-session` (ADR 0010 tier 3, group 8; suite `oracle-20261215T212039Z-2363d47`: series read 204.7 s after the start, pending state ended 287 s after the session was stopped; two trials on 2026-12-15 from a worktree, logs `trial1.log` and `trial2.log` under `obenhub-runs/t3g8`, not in git; both passed, smoke runs, `suite` null) creates `LAB_IDLE8_OWNER` in `PDB19` with a random password that exists only in the scenario shell and on the stdin of `sqlplus` (a `SYS` session would not be counted: `SYS` is Oracle-maintained), logs in once through the listener, runs one statement and leaves the session idle through a named pipe whose write end the shell holds, so the session ends when the shell does. The slow receiver reads `oracledb.session.idle.count` 1 and `oracledb.session.idle.oldest_age` for `PDB19` every 5 minutes, the root reads 0 and 0, and the standby has no series; `OracleSessionIdleLong` is pending at the lab limit of 60 s (inventory only; the production default is a day) and the suite stops before its 10 minute hold ends; `IDLE8_FIRE=1` waits for the delivered alert. The suite grows by about 10 minutes (trial 1: series read back after 276 s, pending state ended 292 s after the stop, 10.5 minutes in all; the series is up to 5 minutes late and a first sample can read less than the limit). Trial 2 with `IDLE8_FIRE=1` took 19.3 minutes (firing delivered after 832.5 s, resolved 297.4 s after the revert). Pre-flight refusals, revert and the net timer `obenhub-idle8-net` are described at the top of `scenarios/idle-session.sh`. The 60 s lab limit does not touch the other scenarios by reading: only `private-memory-exhausted` and this one log in as an application user, and the first holds its session in one active call; every other scenario uses bequeath `SYS`, a schema-only user that never logs in, or `C##OBENHUB_MON` (all left out by the query). Read from the scripts; in suite `oracle-20261215T212039Z-2363d47` no other scenario reported `OracleSessionIdleLong` as an unexpected alert.

`failed-logins` (ADR 0010 tier 3, group 7; suite `oracle-20261216T163536Z-1bfb12e`: 15 failures read 228.8 s after the start, alert not pending; trials on 2026-12-16 from a worktree, logs under `obenhub-runs/t3g7`, not in git; all passed, smoke runs, `suite` null) creates the profile `LAB_FL7_PROF` (`FAILED_LOGIN_ATTEMPTS UNLIMITED`, so the account never locks and `OracleApplicationAccountNotOpen` stays quiet) and the user `LAB_FL7_USER` in `PDB19`, then sends 15 logins with a wrong password through the listener from the observer VM (50 with `FL7_FIRE=1`). Each is an ORA-01017 and a `LOGON` record of the unified audit trail, written by the policy `ORA_LOGON_FAILURES` that the lab already has enabled: nothing is enabled or changed. It asserts that the trail holds exactly that many rows of the user, that the slow receiver's `oracledb.logon.failed.count` for `PDB19` reads that number for `bad_credentials` and 0 for the other classes, that the account is still open, that the standby has no series, and that `OracleFailedLoginsHigh` is not pending in suite mode (15 is under the lab limit of 40) or fires and resolves with `FL7_FIRE=1`. The pre-flight waits up to 25 minutes for the 15 minute window to hold no other failed login (a previous run's records stay in the trail: this scenario never purges) and refuses if it does not clear. The user and profile are dropped afterwards; the audit records remain. Suite mode on the final script (15 logins): the sample about 235 s after the last login read 15, alert not pending. `FL7_FIRE=1` (50 logins, run before the audit fixes, not repeated): the first sample that read 50 came 59 s after the last login, alert firing 461 s after the start, resolved 596 s after the revert. The pre-flight waited 18 minutes (08:09 to 08:27) in trial 2's second attempt for the previous attempt's records to leave the window. Time in the suite: suite mode takes about 7 minutes of its own (441 s from the start to the end of the revert on the final script) plus the pre-flight wait, which is 0 when nothing failed in the last 20 minutes and up to 25 minutes otherwise; `FL7_FIRE=1` takes about 18 minutes (trial 2: 461 s to the alert and 596 s more to its resolution). A container open in `RESTRICTED` mode has no `oracledb.logon.failed.count` series.

`private-memory-exhausted` (ADR 0010 tier 1, group 9) changes no parameter. It creates the user `LAB_PGA_OWNER` with a random password that exists only in the scenario shell and the stdin of `sqlplus` (a SYS session would not be terminated by the limit, Database Reference 19c), and that user fills a PL/SQL collection in PDB19 until the instance `pga_aggregate_limit` (2 GB, read, never changed) ends its call. `ALLOC_STEPS` is computed from the limit and the total PGA allocated, read again before every attempt (a step of the collection is about 1.27 MB of PGA, read from the trace of incident 41269), and the call holds 30 s after the allocation as a safeguard. The pre-flight refuses a limit of 0 or above 4 GB, a total PGA at 80% of the limit, a host with less than twice the span in `MemAvailable`, a PDB19 that sets its own `pga_aggregate_limit` (the breach would take the PDB path, no alert log entry) and any other process above 200 MB of PGA (it could be the victim); the same size and consumer check runs before each attempt. The PDB-level limit of the first design is not usable: it is enforced (`ALTER SYSTEM SET pga_aggregate_limit ... SCOPE=MEMORY` inside PDB19, "Modifiable in a PDB: Yes", Database Reference 19c), the session waits in `acknowledge over PGA limit` and ends with `ORA-04036` on the client, but its trace says "Not creating incident for ORA-04036 error as application usage of PGA is at or above threshold" ("97% of process PGA usage is in application categories", quoted from the trace) and the alert log gets no entry, so the alert cannot see it; this made suite `oracle-20261206T131600Z` fail at all four steps (1536M and 1024M ended MISS: the call finished, and why the throttle did not kill it within 15 s is not explained; 768M and 512M ended it without an entry). The incident 44159 pass with a PDB limit of 1536M is traced as an instance limit breach ("Instance is using 2069 MB of PGA and instance limit is 2048 MB", the PDB at 1426 of 1536 MB); the other earlier pass is inferred from the same `ALLOC_MB` (assumption); the old arithmetic took 1100 steps for 1100 MB. A breach of the instance limit wrote `ORA-04036` to the alert log with an incident in every lab breach so far (2 hand runs, the 2 trial runs of 2026-12-06 and the run of suite `oracle-20261207T053106Z-2badb76`), not guaranteed (`OracleDiagIncidentNew` is allowed), and ends the session without running its exception handler, so the scenario reads the error from the `sqlplus` output and takes the alert log entry as proof, with one repeat if it is missing; a run is also refused when no other consumer may be the victim (above). Two runs of 2026-12-06 with the earlier revision of the scenario (a run between them was refused by the pre-flight, the 20-minute quiet rule, and injected nothing; the CDB19 total PGA allocated 680 and 650 MB, `ALLOC_MB` 1368 and 1398) each ended on the first attempt with `ORA-04036` returned to the client; the alert was delivered 96.1 s and 91.0 s after the injection and resolved 894.8 s and 893.2 s after the revert started (15 minutes after the entry); transport and apply lag 0 s. The current revision (per-attempt re-sizing, refusal of a PDB-level limit and of another process above 200 MB of PGA) ran in suite `oracle-20261207T053106Z-2badb76`: total PGA 728 MB, 1320 steps, `ORA-04036` with the alert log entry on the first attempt, the alert delivered 135.4 s after the injection and resolved 896.7 s after the revert started (an earlier trial run of 2026-12-06 22:51Z: total PGA 661 MB, 1387 steps, 145.3 s and 896.2 s). A second run needs 20 minutes of quiet after the first (the pre-flight refuses a memory error in the last 20 minutes). The shared pool counterpart was tried and dropped: no `ORA-04031` could be induced safely, see the comment of `OracleSharedPoolExhausted` in `packs/oracledb-dg/log-rules.yml`.

`slow-redo-and-reads` (ADR 0010 tier 2, groups 1 and 2) creates the tablespace `LAB_WAITLAT` (256 MB, one datafile in the directory of PDB19's `system01.dbf`) with the user `LAB_WAITLAT_OWNER`, a table of 40000 rows of 3000 bytes loaded direct-path (about 20000 blocks; the scenario gathers no statistics, a gather read the whole table through the buffer cache in a failed run, locks the ones the load gathers online, and checks before the load that at most 5 percent of the table blocks are cached; the readers warm the cache as they go) and a one-column commit table, drops the operating system's cached pages of that datafile, and then, on `ora-au-lab` only: (1) a transient unit `obenhub-slow-redo` (root, `IOAccounting`) makes the top-level cgroup `/sys/fs/cgroup/obenhub-slow-redo` with `io.max` `wiops=20` on the `/u02` device and moves LGWR and the `LGnn` workers of CDB19 into it (the redo logs and data files are opened `O_DSYNC` without `O_DIRECT`, so their writes are throttled in the writer's cgroup; DBWR, the archivers and every other process stay where they are, so LGWR never queues behind checkpoint writes; it is a plain cgroup and not a unit because stopping a unit kills every process in its cgroup); the unit's guard reads `V$SYSTEM_EVENT` every 5 s and releases the throttle when the average `log file parallel write` of the interval (completed writes only; bios already queued drain at the cap) passes 1 s or the read does not answer, and the unit runs the same release as `ExecStopPost`, so a killed guard still hands the processes back; a write is at most `log_buffer` (7 MB) in bios of at most 1280 KB, at most 6 bios or 0.3 s at the cap, and the pre-flight refuses a run while an RMAN or Data Pump session exists or redo is generated above 1 MB/s; (2) `obenhub-slow-commit-load`, three bequeath sessions that insert and `COMMIT WRITE IMMEDIATE WAIT` in blocks of 5 (a PL/SQL `COMMIT` alone does not wait for LGWR); (3) `obenhub-slow-read-load`, two sessions that read random rows by primary key, with `IOReadIOPSMax` 20 on `/dev/block/MAJ:MIN` of the device for the unit (the scenario reads the unit's `io.max` back). It expects `OracleCommitLatencyHigh` and `OracleSingleBlockReadSlow` and requires the pair to stay healthy. The revert stops the three units, releases the cgroup a second time from the scenario if it is still there, checks by `/proc` that every writer is back in the cgroup of PMON, drops the lab user and tablespace (datafile on both hosts) and waits for the pair. The single-block default (10 ms) holds in the lab; the commit share is overridden in `inventory.yml` to 0.7 (`obenhub.oracledb.commit_latency.limit`) because the unthrottled baseline under the same commit load (10 minutes, 2026-12-06) was a `log file sync` mean of 32.3 ms with 38.2 % of the waits at 32 ms or more, against the default of 50 %, from one sample (the throttled run of suite `oracle-20261207T053106Z-2badb76` reached 98.2 %), and the unthrottled readers averaged 1.74 ms (rule: above 10 ms). `CDB19B` and `CDB26` on the same VM have their own cgroups and are never listed. Pre-flight refuses a run while the last 5 minutes hold 300 or more `log file sync` waits (an earlier load would sit in the rule's window).

`processes-exhausted` starts up to about 250 holder sessions (one bequeath `sqlplus` and its server process each, about 10 MB per holder) in the transient systemd unit `obenhub-processes-exhausted` on `ora-au-lab`, so that stopping the unit removes them; it refuses to start with less than 4.5 GB `MemAvailable` there, and the holders end by themselves after 900 s. After the ramp the unit tries one more holder every 3 s so that a slot freed by an ending background process is taken again; the record counts them (`refill_after_ramp`). After the alert the scenario checks that at least one of the two fresh logins fails, in up to three rounds, each after a new refill tick (one refill attempt unless the holders are at their maximum or memory is short) (`after_alert_login_rounds`): a slot that comes free between an attempt and the check lets both logins through, as in suite `oracle-20261209T023203Z-711153c`. While the limit is reached the scenario's own bequeath logins fail too.

`fsfo-failover` aborts the `CDB19` primary (`SHUTDOWN ABORT`) and is the one scenario that swaps the roles of the pair: the observer fails over to `CDB19_STBY`, and the revert mounts `CDB19`, lets the observer reinstate it (the command is run when it does not within 180 s) and switches over back. [scripts/restore-roles.sh](scripts/restore-roles.sh) is that revert as a script that is safe to rerun by hand from any intermediate state (old primary down, mounted and not yet reinstated, reinstated, roles swapped); `restore-roles.sh status` only prints the states. The switchover and a manual reinstate are run logged on as `C##OBENHUB_DG` AS SYSDG (password from `.env`, on stdin only): with operating-system authentication the broker refuses a switchover (ORA-01017). Lab finding (suite run of 2026-11-16): a managed archived log backup shortly before the failover (`delete all input`, which under the deletion policy `APPLIED ON ALL STANDBY BACKED UP 1 TIMES TO DISK` removes the logs already applied on the standby and backed up once, [files/rman-backup.sh](files/rman-backup.sh)) removes archived logs that flashback of the old primary still needs, and the reinstate fails with ORA-16653 and ORA-38761 in the broker log of CDB19; the script reads the sequence from that log, restores the archived logs on CDB19 with RMAN from the backup (from 10 sequences below it, up to 4 rounds, the needed sequence can move back between rounds) and retries the reinstate at once. The rounds are in the run record as archivelog_restore_rounds. It refuses to touch two databases that are both open read write as primary, and run by hand it takes the lab lock, so it cannot start in the middle of a scenario or suite of this lab. Before the abort the scenario arms a transient user timer (`obenhub-fsfo-restore`, about 108 minutes, computed from the scenario's own timeouts) that runs the script if the scenario's shell is killed; it is stopped after a good revert and does not survive a reboot of the box. The scenario refuses to start while a managed backup cron job is due within its window, and it restarts the Collector on `ora-dg-obs` after the switchback only if the `oracledb` receiver's role labels differ from the database.

`planned-switchover` runs the broker `SWITCHOVER TO cdb19_stby` (as `C##OBENHUB_DG` AS SYSDG, after `VALIDATE DATABASE` reports it ready), holds the swapped roles for 4 minutes and switches back with `restore-roles.sh`; the helpers it shares with `fsfo-failover` (pre-flight, safety net, the settled check after the restore) are in [scenarios/lib-roles.sh](scenarios/lib-roles.sh). `OraclePrimaryChanged` and `OracleInstanceRestarted` for `CDB19` (the old primary restarts as a standby) are expected. A loop on `ora-au-lab` and `ora-dg-stby` reads role and open mode twice a second and records the time without an open primary. Trials of 2026-12-17 and 2026-12-18 from a worktree (no suite yet): the switchover command took 47 to 55 s, there was no open primary for 6.4 to 7.0 s in the last trial (the two bounds come from the sample spacing; about 30 samples of `CDB19` are unreadable while it restarts as a standby and are skipped, the record counts them; the first trial, which still took them as closed, gave 8.6 to 9.7 s), `OraclePrimaryChanged` fired 54 s after the command started in the first, the switchback took 75 to 95 s. Findings of that trial, rules unchanged: `OracleBackupStale` fired for `CDB19_STBY` after a clean switchover (it reads the backup history of the new primary's control file; the alert said no archived log backup for 1412379 s, about 16 days, while the backup series of `CDB19` showed one 4.3 hours old), so it is allowed here; and the `oracledb` receiver of `ora-dg-obs` stays pointed at `ora-au-lab` ([files/otelcol-obs.yaml](files/otelcol-obs.yaml)), so the deep signals follow the host, not the role. Counted in the lab VictoriaMetrics for that trial (distinct `oracledb.*` metric names per database over 2 minutes): 87 for `CDB19` as primary before the switchover, 25 for `CDB19_STBY` as primary (21:06:30 to 21:08:30 UTC, the same 25 it has as a standby); series with the receiver's `oracle.db.role` attribute: 32 names for `CDB19` before, none for either database in that window.

`redo-gap` hides one archived log the standby has not received: with the redo transport off (broker `TRANSPORT-OFF`), it switches logs until the sequence is archived and no longer online, renames that archived log in the same recovery area directory (`mv -n` as oracle, never deleted, never an online log, refused when the standby already has it), and turns the transport on. Data Guard cannot fetch it, so `V$ARCHIVE_GAP` on the standby names it and destination 2 reports `UNRESOLVABLE GAP`. `OracleRedoGap` for both databases, `OracleProtectionDegraded` and `OracleFastStartFailoverNotSynchronized` for `CDB19` are expected. The revert renames the log back (checking inode and size), catalogs it if the record was lost, turns the transport on and waits for the gap to close. A transient timer on `ora-au-lab` (`obenhub-redo-gap-net`, 25 minutes) renames it back and turns the transport on if the scenario's shell cannot. Two trials of 2026-12-17 from a worktree (no suite yet): the gap appeared 7 s after the transport came back, the primary's alert log had ORA-00308 and ORA-27037 for the hidden file and the standby's `FAL: Failed to request gap sequence`; the gap closed 5 s after the log was back without any further step (the alert logs show no other copy being fetched); the alerts came 149 to 192 s after the start and resolved 67 to 83 s after the revert. The scenario refuses to start while a managed backup is due within 35 minutes or an RMAN process runs: `rman-backup.sh arch` backs up every log not backed up yet and then runs `crosscheck archivelog all` and `delete noprompt expired archivelog all` ([files/rman-backup.sh](files/rman-backup.sh)), which would fail on the renamed log or drop its record (Oracle behaviour, not run in the lab).

`pair-down` stops the observer, shuts `CDB19` down (`SHUTDOWN IMMEDIATE`), and after the alerts of that stage shuts `CDB19_STBY` down too. `OracleNoPrimary` (stage 1, the standby still reports) and `OracleTargetAbsent` for both databases are expected. The revert ends an instance stuck in the shutdown with `SHUTDOWN ABORT`, mounts both, opens `CDB19`, and starts the observer only once the states show `CDB19` open as primary and `CDB19_STBY` mounted as standby (otherwise the run fails with the observer stopped and the safety net armed; `restore-roles.sh` run by hand or by the net starts it once the roles are back), and puts the pluggable databases back in their open modes. First of two trials of 2026-12-17 from a worktree (no suite yet): `CDB19` was down in 36 s and `CDB19_STBY` in 23 s; `OracleNoPrimary` fired 125 s after the primary was down and `OracleTargetAbsent` 185 s and 197 s after each database; all resolved 115 s after the revert started. Rule finding, fixed: `OracleNoPrimary` resolved 77 s (88 s in the second trial) after the standby went down too, because it was gated on a heartbeat of the cluster; it is now gated on the inventory (`obenhub.expected_target` with a live Collector, `OracleTargetAbsent`'s set) and on a heartbeat only for a deployment without the inventory, and the scenario fails when a resolved notification of `OracleNoPrimary` arrives in the 240 s after the standby was down. Trial of 2026-12-18 from a worktree with the new rule (no suite yet): `CDB19` down in 29 s and `CDB19_STBY` in 26 s, `OracleNoPrimary` fired 126 s after the primary was down, `OracleTargetAbsent` 186 s and 193 s after each database, and `OracleNoPrimary` was still firing 438 s after the standby was down (240 s of them watched), until the revert; all resolved 84 s after the revert started.

Only the `CDB19` configuration is touched, never `CDB19B` or `CDB26`, with one exception: `listener-stopped` stops the listener of `ora-au-lab`, which all three databases share, so their new connections fail during the outage (about 3 minutes). That includes the fast-start failover pair `CDB19B` (its own configuration and observer, Shutdown Primary TRUE): the scenario refuses to start unless `CDB19B` is SYNCHRONIZED with a SUCCESS configuration, guards it like `CDB19` (a role change, or two failed reads in a row, restarts the listener at once and fails the run) and records its states in `extra`. The listener is restarted with the `TNS_ADMIN` of the running one; without it a started listener reads no `listener.ora` and lacks the static `*_DGMGRL` services (found in the first trial, 2026-11-14T17:50Z, recorded as a failed run). Both trials read `TNS_ADMIN` from a listener the scenario or a manual repair had started, not from one started by `oracle-db.service` (`start_all.sh` exports it, so it is expected to work).

`fsfo-failover` and `planned-switchover` change roles. The `oracledb` receiver reads the database role and open mode only when the
Collector starts ([role-staleness-2026-11-13](results/role-staleness-2026-11-13)), so its
`oracle.db.role` labels cannot be trusted after a role change: the scenario records what the receiver and the
`sql_query` pack (role read again on every collection) report after the failover and after the
switchback, and restarts the Collector only if the receiver's labels then differ from the database.
`fsfo-failover` also checks the receivers that follow the primary (Collector above): one series of
each of `sql_query/primary_account` and `primary_slow` must have a sample with
`service.instance.id` `CDB19_STBY` within the receiver's interval plus 60 s of the new primary being
open, read before the roles are moved back, and again with `CDB19` after the switchback, with no
Collector restart in between; the times are in `extra.follow_primary`.

`parameter-drift` (ADR 0010 tier 3, group 9; suite `oracle-20261216T163536Z-1bfb12e`: alert 147.0 s after the start, resolved 1208.9 s after the revert; trial run 2026-12-16: alert 296.3 s after the start, resolved 1197.6 s after the revert, about 25 minutes in all) changes one harmless dynamic parameter of the primary in memory only (`ALTER SYSTEM SET ... SCOPE=MEMORY`, never the server parameter file), records the old value and the server parameter file's value, waits for `oracledb.parameter.value` at the new value and `oracledb.parameter.drifted` at 1 (the slow receiver, every 5 minutes), expects `OracleParameterChanged`, sets the exact old value back and proves it by `V$SYSTEM_PARAMETER`, `V$SPPARAMETER` and the series; a transient timer unit `obenhub-pd9-net` sets it back too after 3000 seconds. The standby has no series of the group (not read). Version change and the redo and control file standards are unit-tested only. The lab's three single-member redo groups are tolerated (3) by `obenhub.oracledb.redo_single_member.limit`.
