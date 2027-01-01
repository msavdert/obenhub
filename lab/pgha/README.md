# pgha: the Patroni cluster on three Debian VMs

Three VMs (`pgha-1..3`, addresses in `nodes.sh`) each run etcd, Patroni,
PostgreSQL 18 and one Collector. The Collectors push to a gateway Collector
and a backend that run in Compose on this repository's host, so the VMs carry
no database for telemetry.

```text
pgha-N  Collector --OTLP/HTTP, mutual TLS--> gateway :34318 (LAN address of the host)
                                               |-> VictoriaMetrics, VictoriaLogs (127.0.0.1)
                                               '-> vmalert -> Alertmanager -> VictoriaLogs
```

## Prerequisites

What `scripts/provision.sh` and the scenarios require; nothing else is
assumed.

- `nodes.sh`, your addresses: `cp nodes.example.sh nodes.sh` in this
  directory and edit it (untracked; the scripts stop without it).
- Three Debian 13 amd64 VMs with the addresses in `nodes.sh` (the
  owner's lab: `pgha-1=10.0.0.16`, `pgha-2=10.0.0.17`, `pgha-3=10.0.0.18`,
  subnet `10.0.0.0/24`), able to reach the internet over https (apt, PGDG, GitHub
  release downloads) and the gateway at `GATEWAY_IP:GATEWAY_PORT` of
  `nodes.sh` (this box; the owner's lab uses `10.0.0.11:34318`).
- ssh aliases `pgha-1`, `pgha-2` and `pgha-3` (the node names) in the ssh
  configuration of the user who runs the scripts, key login without a
  prompt (`BatchMode=yes`), to a user with passwordless `sudo`. The scenarios
  use the same aliases.
- A watchdog device: Patroni runs with watchdog mode required and
  `provision.sh` stops when `/dev/watchdog` is missing; it only changes the
  group of an existing device (udev rule, group `postgres`) and loads no
  module. On the lab VMs the device comes from the kernel module `i6300esb`
  (the virtual watchdog of the hypervisor; observed on `pgha-1`, 2026-11-11).
  `softdog` would also create it (assumption: not used here).
- On this box: Docker (backend Compose project), `openssl` (certificates),
  `curl`, `jq` and the tools of [`mise.toml`](../../mise.toml); the backend
  and scenarios are run through `mise run` (`mise install` first).

## Commands

```sh
mise run lab:pgha:mon:up        # backend; creates mon/.env and the gateway certificates
mise run lab:pgha:provision     # VMs: converge over ssh, idempotent
mise run lab:pgha:mon:ps
mise run lab:pgha:mon:down      # also deletes the backend volumes
```

`bootstrap.dcs` of `files/patroni.yml.tmpl` reaches only a new cluster. One
bootstrapped before 2026-12-26 has no `pg_stat_statements`, and `control` then
fails for want of `db.server.top_query` records of its marker statement. On one node, as `postgres`:

```sh
P="patronictl -c /etc/patroni/config.yml"
$P edit-config --force -s postgresql.parameters.shared_preload_libraries=pg_stat_statements
$P restart pgha --role replica --force
$P restart pgha --role primary --force
```

on the leader: `psql -c 'CREATE EXTENSION pg_stat_statements'`, and then `mise run
lab:pgha:provision` for the Collectors' `postgresql/topquery` receiver.

### DDL log

`bootstrap.dcs` sets `log_statement: ddl` for the diagnosis event ([agent](../../agent/README.md#ddl-log)); a cluster
that is already bootstrapped gets it through the dynamic configuration (a reload, no restart), on one node as
`postgres`, and `mise run lab:pgha:provision` gives the Collectors the cut of secrets and the WAL records:

```sh
patronictl -c /etc/patroni/config.yml edit-config --force -s postgresql.parameters.log_statement=ddl
```

The sessions that set a password keep it out of the log: `files/post-bootstrap.sh` sets `log_statement = none`, and
so does Patroni 5.0.0 for the roles it creates (`create_or_update_role`, `patroni/postgresql/bootstrap.py`). Provision
first, then the edit: the old Collector configuration cuts nothing.

The backend services extend `lab/mon/compose.base.yaml`; the Alertmanager
config and Grafana provisioning are the shared ones in `lab/mon/`.

Backend ports, all on 127.0.0.1 except the gateway: VictoriaMetrics 38428,
VictoriaLogs 39428, vmalert 38880, vmalert-logs 38881 (the LogsQL rules of
`packs/postgresql/log-rules.yml` and `packs/host/log-rules.yml`), Alertmanager 39093, Grafana 33000.

## What each node's Collector reads

It scrapes only its own node (`files/otelcol.yaml.tmpl`):

- PostgreSQL through the `postgresql` receiver and the shared `sql_query` pack
  (`packs/postgresql/queries.yaml`), over `hostssl` with the lab CA.
- The top statements of the node as `db.server.top_query` log events
  (`postgresql/topquery`, configured as in [slice1](../slice1/README.md)), and the
  [lock and sequence records](../../packs/postgresql/README.md#lock-records) of the pack.
- The expiry of the server certificate the node serves (`tls_check`, every 60 s,
  a lab value; [PostgreSQL pack](../../packs/postgresql/README.md#server-certificate)).
  Each check is one `LOG` line of the server.
- The Patroni REST API `/metrics` over https.
- etcd `/metrics` on `http://127.0.0.1:2381` (`--listen-metrics-urls`), so the
  Collector needs no etcd client certificate.
- The PostgreSQL `jsonlog` files.
- Host metrics (cpu, load, memory, paging, filesystem, disk, network,
  processes) and the journal (units `patroni`, `etcd`, `otelcol-contrib`, and
  the kernel ring buffer).
- Its own metrics, as `service.instance.id` `otelcol-<node>`.

Resource attributes follow `lab/stage3/otelcol/config.yaml`, with
`service.instance.id` `pgha-N` for `postgresql`, `patroni`, `etcd` and the
`host` service (host metrics and journal), and `obenhub.cluster.name` `pgha`,
except `etcd`, which is its own cluster, `pgha-etcd` (ADR 0006, decision 7).

The monitor password reaches the node in `/etc/otelcol-contrib/monitor.env`
(root only, read by systemd); it is not in the config.

## Alerts

vmalert loads the shared packs `packs/{postgresql,patroni,etcd,host}/rules.yml`
and `mon/vmalert/inventory.yml` (the Collectors and nodes this lab expects).
The Grafana instance provisions the Patroni dashboard
([patroni.json](../../packs/patroni/dashboards/patroni.json)) and the
shared host dashboard, `packs/host/dashboards/host.json` (filesystem,
memory, uptime, CPU, load, network, disk, clock, systemd units; the host alerts' expressions) and the
shared PostgreSQL dashboard
([postgresql.json](../../packs/postgresql/dashboards/postgresql.json)).
`mise run lab:pgha:panels` runs the queries of all three dashboards against the live Grafana.

`CollectorAbsent` fires per Collector. Each node's targets are tagged with its
own Collector, so a stopped node Collector raises only its alert, and a stopped
gateway (which carries every node's telemetry) only the gateway's.
`mise run lab:pgha:rules-test` covers these cases.

The host pack (`packs/host/rules.yml`, tests with `mise run
lab:host:rules-test`) reads the series of the Collector's hostmetrics receiver
(`host_metrics` in the config). The two
memory metrics it needs are off by default and enabled in
`files/otelcol.yaml.tmpl`, as is the `system` scraper for `system.uptime`
(`HostRebooted`, uptime below 300 s). The `chrony` receiver reads each node's
chronyd over `udp://127.0.0.1:323` (`packs/host/otelcol-clock.yaml`). The
`systemd` receiver reads the state of `patroni`, `etcd`, `chrony`, the
Collector and the scenario's unit over D-Bus (`packs/host/otelcol-systemd.yaml`).

## Fault scenarios

`mise run lab:pgha:scenario <name>` runs one scenario against the VMs;
`mise run lab:pgha:scenarios` runs all of them, `control` last, as a suite
(see [lab/README.md](../README.md)). Each result is one line in
`results/runs.jsonl`, with the same fields as
`lab/stage3/results/runs.jsonl` (component versions, read from the nodes, sit
under `images`). The machinery is `lab/scenarios/lib-core.sh`, shared with
slice 1, stage 3 and k8s; `scenarios/lib.sh` is the adapter that reaches the nodes over ssh.

| Scenario | Fault |
| --- | --- |
| `quorum-lost` | `systemctl stop etcd` on pgha-2 and pgha-3 |
| `failsafe-active` | `failsafe_mode` on for the run, then `systemctl stop etcd` on pgha-2 and pgha-3; the leader stays writable |
| `etcd-member-down` | `systemctl stop etcd` on one non-leader member |
| `etcd-leader-changes` | `etcdctl move-leader` four times, 15 s apart |
| `patroni-down` | nftables drops the Collector's scrape of Patroni `:8008` on one replica |
| `filesystem-filling` | `fallocate` on one replica until 7 % of `/` is available (`HostFilesystemSpaceLow`) |
| `filesystem-growing` | one file on one replica grows by 12 MiB/s, to at most 80 % of `/` in use (`HostFilesystemFillingUp`) |
| `filesystem-full` | a root-owned file on the leader takes all of `/` that is available to other users, and what becomes available again, until Patroni hands over (at most 15 minutes), with the client writer running (`HostFilesystemSpaceLow`, `HostFilesystemNearlyFull`, `EtcdMemberAbsent`, `PatroniPrimaryNotRunning` while the leader keeps its key, `PatroniFailoverHappened`; see below) |
| `filesystem-inodes` | an ext4 file system of its own (in a file, at `/mnt/obenhub-fault`, on one replica) is filled with empty files until no inode is left (`HostFilesystemInodesLow`) |
| `filesystem-read-only` | such a file system is switched with `mount -o remount,ro` (`HostFilesystemReadOnly`) |
| `filesystem-shutdown` | such an XFS is shut down with `xfs_io`, then such an ext4 aborted through `trigger_fs_error`; both stay mounted rw (`HostFilesystemShutdown`; needs xfsprogs, which `provision.sh` installs) |
| `memory-pressure` | a resident memory hog (`obenhub-memhog`, OOM score 1000) on one replica until MemAvailable is about 6 % of MemTotal (`HostMemoryAvailableLow`) |
| `disk-saturated` | 64 parallel `dd bs=1M oflag=direct` loops (`obenhub-disksat`, one 256 MiB file in `/var/tmp`) on one replica keep about 62 requests in flight on its disk (measured on pgha-2, 2026-11-28; inject waits for at least 20) (`HostDiskIOSaturation`, which needs 30 minutes above 10; `HostDiskLatencyHigh` is allowed: the mean write came near its limit) |
| `disk-latency` | a disk of its own on one replica that answers every command after 200 ms (`scsi_debug`, 64 MiB in RAM, needs that module of the node's kernel) under two streams of 4 KiB direct reads and two of writes (`obenhub-slowdisk`), about 4 requests in flight (`HostDiskLatencyHigh` alone, both directions, about 17 minutes; a new device name each run within 8 days) |
| `disk-stalled` | such a disk that takes 20 s for every command, after three minutes of the same four streams at 1 ms (`HostDiskStalled` alone: busy all the time, about 0.2 operations a second; within 5 minutes; it reads the disk's SCSI timeout first) |
| `cpu-saturated` | one busy loop per CPU in a unit with `CPUWeight=idle` (`obenhub-cpuhog`) on one replica, never the leader, so everything else keeps its time (`HostCPUSaturated`, about 20 minutes; inject refuses when, on both replicas, the 4 hours around the last 2 yesterday or a week ago were full enough that the rule would stay silent past the detection timeout, or when it cannot read the history) |
| `clock-offset` | the chronyd of one replica is stopped and a second one, with `-x` and so without control of the clock, answers on its command port that the clock is 0.5 s off (`obenhub-clockfault`, which starts chrony again when it ends) (`HostClockOffset`, about 11 minutes) |
| `unit-failed` | a transient unit (`obenhub-unitfault`) on one replica runs `false` and is restarted every 5 s (`HostUnitFailed`, a few minutes); patroni and etcd are not touched |
| `file-descriptors` | the two lines `HostOutOfFileDescriptors` reads are written by hand on one replica, to `/dev/kmsg` and by `RAISE LOG` with SQLSTATE 53000: the signal, not an outage |
| `network-errors` | an ipip tunnel of its own on one replica, `enobfault0`, whose far end has no route, is pinged ten times a second (`obenhub-nicfault`): a transmit error each (`HostNetworkErrorsPersistent`, about 35 minutes by the model, and `HostNetworkErrors`, about 63 minutes; about an hour more after the revert until the first resolves; in `scenarios/long.txt`, not in the suite, run it by name) |
| `oom-kill` | a transient unit (`obenhub-oomhog`, `MemoryMax=64M`, OOM score 1000) on one replica writes 256 MiB and is OOM-killed inside its memory cgroup; host MemAvailable stays high (`HostOOMKill`, a LogsQL rule on the kernel log) |
| `replica-not-eligible` | nftables drops tcp 5432 between one replica and the leader, 100 MB written |
| `replay-paused` | `pg_wal_replay_pause()` on one replica, cluster paused |
| `cluster-paused` | `patronictl pause` |
| `pending-restart` | `patronictl edit-config` of `shared_buffers` |
| `network-partition` | nftables on the leader and on the other two nodes drops all traffic between the leader and them (ssh and OTLP stay open) |
| `network-partition-replica` | the same on the first replica |
| `synchronous-standby-cut` | `synchronous_mode` and strict on, then the synchronous standby is isolated, then the leader loses the other replica on tcp 5432 (see below) |
| `leader-killed` | `kill -STOP` on the leader's Patroni main process (PostgreSQL keeps running); the hardware watchdog resets the VM |
| `switchover` | `patronictl switchover` |
| `lock-blocked` | one session blocks another on a scratch table of the leader |
| `sequence-near-exhaustion` | an identity column at 80 % of the `int` range |
| `server-certificate-expiring` | on one replica, a server certificate of the lab CA with 5 days of validity and a reload; a `verify-full` connection still works; revert puts the original files back (`PostgresCertificateExpiring`; needs the CA of `scripts/pki.sh` on this box) |
| `control` | no fault, 10 minutes of load; a secret in DDL must not reach the log store |

In `failsafe-active` the hardware watchdog did not reset the leader (one run,
2026-12-23): same leader and timeline, no VM rebooted. From the Patroni 5.0.0
source, the failsafe check feeds the watchdog, with a few seconds of slack in the
first cycle without quorum (the scenario's header).

The three `filesystem-inodes`, `filesystem-read-only` and `filesystem-shutdown`
scenarios touch neither `/` nor PostgreSQL: they prove the signal, not the outage
(`scenarios/lib-filesystem.sh`, with the transient unit that cleans up after a run that died).

The nftables scenarios add one table, `inet obenhub_fault`, on the victim
and delete it on revert; a left-over table fails the next run's precondition.
Patroni is stopped by no scenario except `leader-killed`, which freezes it on
purpose: its hardware watchdog (mode `required`) resets the VM.
`leader-killed`, `switchover`, `network-partition` and `filesystem-full` also write from this box as role `app` (they need `psql` here
and `APP_PASSWORD` in `lab/pgha/.env`). Client load is `obenhub-load.service` on every node (`files/load.sh`): the
same pgbench pattern as stage 3, as role `app` over TLS to the node IP
(`sslmode=require`, no CA verification), and only while the node is the primary.

`switchover`, `network-partition`, `leader-killed` and `filesystem-full` run the same client
writer from this box (`writer` in `scenarios/lib.sh`: one insert at a time as
role `app` through a multi-host connection that follows the primary), which
logs every acknowledged id and every attempt. Each records under
`extra.client_writes` (F9): attempts, acknowledged and failed writes from 60 s
before the fault; `committed_unacknowledged`, the failed attempts since the
fault whose id is in the table on the new leader (read after the cluster is
healthy again; recorded, never a failure); the outage measured two ways,
`outage_seconds_gap` (longest gap between acknowledged writes) and
`outage_seconds_errors` (first failed attempt to the first later success), with
`outage_episodes` and `outage_seconds_errors_longest_episode` (the same measure
for each run of failed attempts, the longest one; equal to
`outage_seconds_errors` with one episode); and `promoted_at`, `accepting_connections_at` (the new
leader's PostgreSQL log in VictoriaLogs) and `first_client_commit_at`, null when
no node was promoted (`leader-killed` outcome A); the last one also when no
outage was seen (longest gap within one sampling interval). The run fails when the longest
gap and the longest episode differ by more than `sampling_interval_seconds` (the writer's
constant, `WRITER_SAMPLING_INTERVAL` in `scenarios/lib.sh`, recorded next to
the measured spacing of acknowledged writes before the fault: median 0.21 to
0.25 s, p95 0.29 to 0.32 s, longest 0.71 s in the three trials of 2026-12-17), and fails
closed on an unreadable or empty log and on a writer that went silent before its
stop. `clock_note` records whether the box and
the nodes report NTP synchronisation; no order of events across hosts is
asserted. In `switchover` a missing acknowledged row fails the run; in
`network-partition` the isolated leader stays reachable from this box, so
missing rows are recorded (`writer_missing`), not failed. `inject_seconds` of
`switchover` and `network-partition` now includes the writer's warm-up (table,
connection check, 5 s of writes), so rows from before F9 are not directly
comparable. The analysis is
`lab/scenarios/write-accounting.py`, shared with k8s and unit-tested; the
method is from github.com/Sajish85/client-observed-write-unavailability (MIT,
paper and CSVs only; nothing is copied).

Suites are recorded in `results/runs.jsonl` (the latest,
`pgha-20261112T105036Z-2d9245b`, has all sixteen scenarios, `pass` true, no
unexpected alert). Rows before 2026-11-12 have `suite` null and are told apart
by date and scenario. What the rows cannot show is below.

- `memory-pressure`: the replica did not reboot and `oom_kill` stayed 0, so the
  OOM settings of the hog unit were not exercised.
- `quorum-lost` demoted the leader without a watchdog reset (boot ids of the
  three VMs unchanged).

### Network partition

The table `inet obenhub_fault` is installed on all three nodes: on the
isolated node it drops packets from and to the two peers, on each peer it
drops packets from and to the isolated node. The first version had it on the
isolated node only, and nftables rules do not survive a reset: in the
`network-partition` row of 2026-11-10T21:25 (`pass` false) the reset of the old
leader ended the partition, it won the leader race again and the run failed
with "poller never saw a new writable leader". The proof reads the counters of
all three tables and requires drops on every output chain; input chains are
recorded only. The counters are read again in revert (`nft_drops_at_revert`).
The `extra` fields changed between script versions.

When the isolated node is the leader its VM is reset (row of 2026-11-10T22:24;
Patroni logs "Demoting self" about 12 s after the partition and the new
boot's first kernel line follows about 12 s later). The most likely cause is the
hardware watchdog (assumption, not read from Patroni source). Hypothesis for
why the demotion does not finish: dropped packets make every etcd call wait for
its timeout, so the HA loop overruns the watchdog timeout. The lab values are
ttl 30, loop_wait 10, retry_timeout 10, which meet the documented constraint
`loop_wait + 2 * retry_timeout <= ttl` with equality
([dynamic configuration](https://patroni.readthedocs.io/en/latest/dynamic_configuration.html),
`latest` docs, read 2026-11-12). `quorum-lost`, where connections are refused
at once, demotes without a reset. `pg_rewind` ran on the old leader. At
revert the surviving peers' tables still dropped what the rebooted node sent
(counters 280 in on both), so the partition outlived the reset. The branch
without a reset has never run.

`network-partition-replica`: the leader and timeline do not change and no VM
reboots (the watchdog is armed on the leader only: an assumption the boot ids
are consistent with, not proof). The slot alert on the leader sets
`seconds_to_detect` (about 300 s).

### Leader killed

Patroni's main process on the leader is frozen; its last journal line is the
loop before the freeze, PostgreSQL stays writable until the watchdog fires
(25 s timeout of the i6300ESB device, `timeout_seconds` read from sysfs before
the fault), and the new boot's first kernel line is about 33 s after the freeze.
The writer, through `target_session_attrs=read-write` from this box, lost none
of its acknowledged rows. `primary_gap_seconds` from `patroni_primary` is an
upper bound from 15 s steps.

Of the six recorded rows (2026-11-11 to 2026-11-19, `extra.outcome`), five
are outcome A: the old leader came back and kept the leader key, and no
replica took over (the writer saw no writable primary for 18.8 to 26.4 s).
The timeline still rose by one, which is what `PatroniFailoverHappened`
fires on; why is not confirmed from a log. One, in
suite `pgha-20261118T225346Z-e47dc14`, is outcome B: `pgha-1` took over from
the frozen `pgha-3`, which rejoined with `pg_rewind` (8.7 s, 389 of 389 rows
kept). Which outcome a run gets is a race, so the scenario does not assert a
leadership change.

### Full filesystem

`filesystem-full` takes every block of the leader's `/` that is not reserved
for root. `/` holds PostgreSQL's data, WAL and server log and etcd's database.
Five trials on 2026-12-17 (not suite rows):

- Statements that extend a table fail at once (`could not extend file`,
  SQLSTATE 53100); inserts that still find room in a page are acknowledged.
  PostgreSQL crashes within about a minute of the fault; why is not in the
  log, which is on the same filesystem, so lines of the fault can be missing.
- Three times the crash recovery failed as well, the restart could not write
  `postmaster.pid`, and Patroni removed the leader key: another leader 35 to
  68 s after the fault, client writes stopped for 4.5 to 11.7 s.
- Twice the leader kept its key with PostgreSQL down. In the first trial the
  recovery succeeded and client writes failed and worked in turns, then the
  checkpointer stopped the server with `PANIC: could not write to file
  "pg_logical/replorigin_checkpoint.tmp"` in every recovery; that trial freed
  the space after 183 s without writes. In the second, Patroni listed the
  leader as `starting` for 306 s and then gave the key up
  (`primary_start_timeout`, 300 s by default): another leader 396 s after the
  fault, client writes stopped for 344 s. `PatroniNoWritablePrimary` does not
  fire then, Patroni's `patroni_primary` stays 1 while
  `patroni_postgres_running` is 0; `PatroniPrimaryNotRunning` fired 149 s
  after the fault.
- etcd on the node exits when its database needs a block and is restarted by
  systemd until the space is back (`EtcdMemberAbsent`); the other two members
  keep the quorum. The node's Collector kept running and its host metrics had no
  gap.
- No acknowledged row was missing and no two nodes were writable. After the file
  was gone the cluster was healthy in 11 to 26 s without any action; the old
  leader rejoined as a replica.

The scenario waits until Patroni has handed over, at most 15 minutes, and
expects `PatroniFailoverHappened` only then. It expects `PatroniPrimaryNotRunning`
when `patronictl list` showed the victim as leader with PostgreSQL not running
for 120 s in a row, and only allows it otherwise. With several error episodes
the accounting compares the longest gap with the longest episode
(`outage_seconds_errors_longest_episode`).

### Synchronous standby cut

The lab runs asynchronously. `synchronous-standby-cut` sets `synchronous_mode`
and `synchronous_mode_strict` through `patronictl edit-config`, removes both
keys again in revert, and refuses to start while either key or the table
`inet obenhub_fault2` is left over. Strict mode is part of it: the
[Patroni replication modes page](https://patroni.readthedocs.io/en/latest/replication_modes.html)
(the `latest` docs, read 2026-11-11; no version stated, the pinned Patroni was
then 4.1.5) says that without strict the primary falls back to asynchronous
replication after the HA loop; that case was not run.
Step 1 isolates the synchronous standby (`isolate_node`, as
`network-partition-replica`); step 2 then drops tcp 5432 between the leader and
the other replica (`inet obenhub_fault2`, etcd stays reachable, no failover).
A sampler on the leader records `synchronous_standby_names`, the `sync_state`
of every WAL sender and the duration of a transactional
`pg_logical_emit_message` commit once per second. A commit wait shows as 8.0 s,
the client's limit (`statement_timeout` does not cut it); the probe stops after
20 waiting samples so that a long hold cannot exhaust connections.

Three smoke runs (2026-11-12 01:03, 01:38 and 02:08 UTC, Patroni 4.1.5) showed
the same sequence. The raw sampler data was not kept, so what follows is "observed in
smoke runs" unless it names the Patroni journal of the 01:38 run (VictoriaLogs):

- Commits waited from the cut until Patroni changed the setting (37.8 s after
  the cut: `Updating synchronous privilege temporarily from ['pgha-3'] to []`,
  then `Assigning synchronous standby status to ['pgha-2']`). The other
  replica was listed `sync` 39.8 to 42.8 s after the cut and commits resumed.
  The delay is consistent with ttl 30 s and loop_wait 10 s (inferred, not
  proven).
- Step 2: the other replica's `sync` row disappeared about 65 s after its
  table was in place, consistent with `wal_sender_timeout` = 60 s (read with
  `SHOW` on pgha-2 on 2026-11-12). Patroni then logged `Updating synchronous
  privilege temporarily from ['pgha-2'] to []` and `Assigning synchronous
  standby status to ['*']`, repeated every 10 s until revert: strict mode
  leaves the setting at `*` and does not fall back. No commit succeeded from
  then until revert. Patroni 5.0.0 does not write `*`: in the run of
  2026-12-22 the setting stayed on the last synchronous standby (`pgha-3`) from
  the moment it was cut off until revert, and no commit succeeded in that time.
  When the `/sync` key names no standby, 5.0.0 writes
  `__patroni_strict_sync_replica_placeholder__`
  ([the upgrade guide](../../docs/guides/upgrade/patroni-4-to-5.md#6-if-you-use-synchronous-replication)
  has both cases).
- Leader, timeline and boot ids did not change in any run.
- Alerts: `EtcdNoLeader`, `PostgresStandbyNotStreaming` for both standbys,
  `PostgresPhysicalSlotInactive` for the leader, and
  `PostgresSynchronousStandbyMissing` for the leader about 3 minutes after
  step 2 (the row has to vanish, then `for: 1m`). In the first two runs
  `PostgresSnapshotHeldTooLong` and `PostgresBlockedSessions` also fired on
  the leader; waiting commits keep snapshots and row locks, the likely cause
  (not checked). The scenario allows both. `PatroniReplicaNotEligible` never
  fired.
- Patroni's `/metrics` has `patroni_sync_standby` per node (Patroni 4.1.5
  `api.py` on the nodes) but no flag for whether synchronous mode is on, so an
  alert on "no synchronous standby" from Patroni alone cannot tell the
  asynchronous lab from a failure. The alert therefore reads PostgreSQL: the
  pack metrics `postgresql.replication.synchronous_standby.required` (the
  `num_sync` of `synchronous_standby_names`) and `.count` (`sync` or `quorum`
  rows of `pg_stat_replication`), and fires when count is below required.
  Without strict mode Patroni empties the setting and this alert is silent
  (not run; from the Patroni page).
