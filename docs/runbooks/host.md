# Host pack runbook

One section for each alert of `packs/host/rules.yml` that a lab scenario fires; the other alerts are only in the [generated reference](../reference/host-pack-alerts.md). Each section gives what the alert means, the query or command to run first with the file it comes from, and the scenarios that fire it (scripts in `lab/<lab>/scenarios/`) with the latest passing run, named by its `suite` field in `lab/<lab>/results/runs.jsonl`.

## HostFilesystemSpaceLow

Under 10 % of a mounted ext4, xfs or btrfs filesystem is free. Reference: [HostFilesystemSpaceLow](../reference/host-pack-alerts.md#hostfilesystemspacelow).

Look first: On the host, for the mount point in the alert.

```bash
df -B1 --output=avail,used <mountpoint>
```

Form from `fs_share` in `lab/pgha/scenarios/filesystem-filling.sh`, which computes the same share the rule does.

On a database host act before `avail` reaches 0. In `filesystem-full` a PostgreSQL 18 primary crashed within seconds to about five minutes after that and could not always recover until space was free. The PostgreSQL log is on the full filesystem, so lines of the fault can be missing from it; the line that says why it crashed was lost. On ext4 the blocks reserved for root stay usable, so root can still log in and free space (observations: `lab/pgha/README.md`, "Full filesystem").

After a hard kill of a `filesystem-full` run, or a reset of the box that runs it, the fill on the node outlives the run until its unit ends (`RuntimeMaxSec`, 40 minutes). After a hard reset of the node the transient unit is gone but the file stays (`/var/tmp` is on the disk). Stopping the unit removes the file; remove it by hand if it is left:

```bash
systemctl stop obenhub-fsfull
rm -f /var/tmp/obenhub-fill
```

As root on the node; the unit and the file are `UNIT` and `FILL` in `lab/pgha/scenarios/filesystem-full.sh`.

Seen in the lab:

- pgha: `filesystem-filling` (suite `pgha-20261118T225346Z-e47dc14`)
- pgha: `filesystem-full` (suite `pgha-20261227T085935Z-00895a0`)

## HostFilesystemNearlyFull

Under 5 % of a mounted ext4, xfs or btrfs filesystem is free. Reference: [HostFilesystemNearlyFull](../reference/host-pack-alerts.md#hostfilesystemnearlyfull).

Look first: the same as [HostFilesystemSpaceLow](#hostfilesystemspacelow), but free space before looking for the cause. Never delete files under `pg_wal`; a slot that keeps WAL ([PostgresReplicationSlotRetainingWAL](postgresql.md#postgresreplicationslotretainingwal)) is dropped in SQL.

Seen in the lab:

- pgha: `filesystem-full` (suite `pgha-20261227T085935Z-00895a0`)

## HostFilesystemFillingUp

At its present rate a filesystem is full within 4 hours, however much is free now, and the growth is not the usual one of this hour yesterday or a week ago. Reference: [HostFilesystemFillingUp](../reference/host-pack-alerts.md#hostfilesystemfillingup).

Look first: On the host, what was written in the last half hour under the mount point.

```bash
find <mountpoint> -xdev -type f -mmin -30 -size +50M -printf '%s %TT %p\n' | sort -rn | head -20
```

- Files under `pg_wal`: WAL is kept or written faster than it is recycled. Look for a slot, a failing archiver ([PostgresArchivingFailing](postgresql.md#postgresarchivingfailing)) or [PostgresWalSpike](postgresql.md#postgreswalspike).
- Files under `pgsql_tmp`: a query that sorts or hashes on disk ([PostgresTempFileSpill](postgresql.md#postgrestempfilespill)); the space is back when it ends.
- Files under `base`: a table or index that grows, or one being rebuilt.

A load or an index build that ends before the disk is full needs no action; compare what it still has to write with `df`.

A nightly or weekly backup fires the first time only, if it left room for an hour of writing at its fastest. One that fires again goes lower than last time (it grew, or old copies were not removed), ends within an hour of full, started more than an hour earlier or later than last time, or runs in another rhythm, such as every second day. The other side of this: a runaway at that hour is reported only when it goes under the earlier low, whatever caused that one, with about an hour left. Growth in large steps 5 minutes or more apart does not fire this alert.

Seen in the lab:

- pgha: `filesystem-growing` (suite `pgha-20261227T085935Z-00895a0`)

## A filesystem that fills within days

[HostFilesystemFullWithinDays](../reference/host-pack-alerts.md#hostfilesystemfullwithindays): the last 7 days took more free space than is left. No lab scenario runs for a week, so it has unit tests only.

Look first: the panel Time to full at the rate of the last 7 days of the host dashboard, then what is large under the mount point.

```bash
du -xh --max-depth=3 <mountpoint> 2>/dev/null | sort -rh | head -20
```

- PostgreSQL data: the panels Database size, Database growth and Tables that grew most of the PostgreSQL dashboard. Growth with a steady number of rows is bloat or a new index; growth with the rows needs a retention rule, partitions to drop, or space.
- `pg_wal`: a slot or a failing archiver, as for [HostFilesystemFillingUp](#hostfilesystemfillingup).
- Backups, dumps and logs: old copies that are no longer removed.

A purge that runs less than weekly, or every few days, brings the space back: if it is due before the disk is full, silence the alert until then. After a large clean-up the alert is quiet for up to a week although the growth may go on; look at the panel again after two days.

Seen in the lab:

- pgha: `control` (suite `pgha-20261228T082148Z-dd24260`), loaded and silent; never seen firing

## HostMemoryAvailableLow

`MemAvailable` is under 10 % of the host's memory for 2 minutes. Reference: [HostMemoryAvailableLow](../reference/host-pack-alerts.md#hostmemoryavailablelow).

Look first: On the host.

```bash
grep -E '^(MemAvailable|MemTotal):' /proc/meminfo
```

`memkb` and `avail_share` in `lab/pgha/scenarios/memory-pressure.sh` read the same two fields.

Seen in the lab:

- pgha: `memory-pressure` (suite `pgha-20261118T225346Z-e47dc14`)

## HostDiskIOSaturation

A whole disk had more than 10 requests in flight on average for 30 minutes. Reference: [HostDiskIOSaturation](../reference/host-pack-alerts.md#hostdiskiosaturation). The metric is iostat's `aqu-sz`: requests arrive faster than the disk completes them, so each waits longer in the queue. The rule, threshold and duration follow node_exporter's `NodeDiskIOSaturation` (source in `packs/host/rules.yml`).

Look first: On the host, for the device in the alert, the average number of requests in flight over 10 seconds (field 11 of the device's `stat`, milliseconds weighted by the requests in flight), then which process does the I/O.

```bash
a=$(awk '{print $11}' /sys/block/<device>/stat); sleep 10; b=$(awk '{print $11}' /sys/block/<device>/stat); echo $(( (b - a) / 10000 )) requests in flight
```

Form from `queue_depth` in `lab/pgha/scenarios/disk-saturated.sh`, which reads the same counter the metric comes from (Linux `Documentation/admin-guide/iostats.rst`, field 11). `iotop -oPa` or `pidstat -d 5` (not installed on the lab VMs) name the process.

Seen in the lab:

- pgha: `disk-saturated` (suite `pgha-20261128T040758Z-8b8aa66`)

## HostOOMKill

The kernel's OOM killer killed a process on the host in the last 5 minutes, either because the host ran out of memory or inside a memory cgroup (a unit with `MemoryMax`, a container). Reference: [HostOOMKill](../reference/host-pack-alerts.md#hostoomkill). A LogsQL rule (`packs/host/log-rules.yml`) on the kernel log in VictoriaLogs, so it needs the host Collector's `journald/obenhub-host-kernel` receiver.

Look first: The kernel lines of the kill, which name the victim and the memory state (`<host>` is the `host.name` of the alert).

```logsql
host.name:=<host> journald._TRANSPORT:=kernel syslog.identifier:=kernel _time:1h ("Killed process" or "invoked oom-killer")
```

Form from the rule's own filter; `oom_kill` in `/proc/vmstat` counts the kills since boot. Which unit lost a process is in `systemctl show -p Result <unit>` (`oom-kill`).

Seen in the lab:

- pgha: `oom-kill` (suite `pgha-20261130T053909Z-a08712a`)

## HostRebooted

The host booted less than 5 minutes ago, whatever the reason. Reference: [HostRebooted](../reference/host-pack-alerts.md#hostrebooted).

Look first: First kernel line after the boot.

```logsql
host.name:=<host> _time:>$T_START "Linux version" | sort by (_time) | limit 1 | fields _time
```

`first_line_time` and its `"Linux version"` filter in `lab/pgha/scenarios/leader-killed.sh`, which find the boot of the old leader; run through the VictoriaLogs query endpoint `/select/logsql/query`, as `vl` in `lab/scenarios/lib-core.sh`. Lines before it are the last ones of the previous boot.

Seen in the lab:

- pgha: `leader-killed`, `network-partition` (suite `pgha-20261118T225346Z-e47dc14`)
