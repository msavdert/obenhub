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

## HostFilesystemInodesLow

Under 10 % (critical: under 5 %) of the inodes of a mounted ext4, xfs or btrfs filesystem are free. Reference: [HostFilesystemInodesLow](../reference/host-pack-alerts.md#hostfilesysteminodeslow). The alert names the host and the mount point.

Look first: On the host, for the mount point in the alert: the inodes, then the directories with the most files.

```bash
df -i <mountpoint>
du --inodes -x -d 3 <mountpoint> | sort -rn | head -20
```

An application that cannot create a file says "No space left on device", as for a full disk, while `df` shows space. ext4 fixes the number of inodes at `mkfs`, so delete files or move to a new filesystem. btrfs reports no inode counts and never fires. XFS takes inodes from free space: there the alert is silent while the free space is under the limit of [HostFilesystemSpaceLow](#hostfilesystemspacelow), which speaks instead.

When the collection fails: a filesystem whose `statfs` fails has no series and no alert, the others are still reported and the Collector logs the error (the filesystem scraper of `hostmetrics`, contrib v0.167.0). A stopped Collector is [CollectorAbsent](collector.md#collectorabsent).

Seen in the lab:

- pgha: `filesystem-inodes` (suite `pgha-20261229T225257Z-f4a40b9`, delivered after 35 s)

## HostFilesystemReadOnly

A mounted ext4, xfs or btrfs filesystem is read-only and was writable within the last 7 days. Reference: [HostFilesystemReadOnly](../reference/host-pack-alerts.md#hostfilesystemreadonly). The alert names the host and the mount point.

Look first: On the host, the options and the kernel's reason.

```bash
findmnt <mountpoint>
journalctl -k | grep -iE 'fs error|read-only|re-mounted' | tail -20
```

A mount made read-only on purpose after it was writable within 7 days pages too: a snapshot on a mount point used writable before, a backup volume made writable for a nightly job, maintenance. Silence it.

It stays critical because on kernels such as 6.8 (Ubuntu 24.04; v5.14 too) an ext4 error can turn the mount read-only, and when the journal is on that filesystem the kernel's line for [HostFilesystemShutdown](#hostfilesystemshutdown) may never arrive (assumption, not tried). That alert also ends 5 minutes after the line. The alert ends 7 days after the last writable sample, also when nothing was repaired. An error does not always show here: ext4 on Linux 6.12.122 and XFS stop a filesystem and leave the mount rw ([HostFilesystemShutdown](#hostfilesystemshutdown)); tried on a Debian 13 VM, 2026-12-29.

When the collection fails: as for [HostFilesystemInodesLow](#hostfilesysteminodeslow). The alert ends 1 minute after the last read-only sample, so a Collector that stops ends it: [CollectorAbsent](collector.md#collectorabsent) then speaks.

Seen in the lab:

- pgha: `filesystem-read-only` (suite `pgha-20261230T221901Z-8f95641`, delivered after 116 s)

## HostFilesystemShutdown

The kernel stopped a filesystem after an error: XFS shut down, or ext4 aborted its journal. Reference: [HostFilesystemShutdown](../reference/host-pack-alerts.md#hostfilesystemshutdown). A LogsQL rule (`packs/host/log-rules.yml`) on the kernel log, so it needs the `journald/obenhub-host-kernel` receiver. The alert names the host and the kernel's device name (`dm-2`, `loop0`).

Look first: The kernel lines before the stop, which name the cause, and what was mounted from the device (`<host>` is the `host.name` of the alert).

```logsql
host.name:=<host> journald._TRANSPORT:=kernel syslog.identifier:=kernel _time:1h ("XFS" or "EXT4-fs" or "I/O error")
```

```bash
lsblk -o NAME,KNAME,FSTYPE,MOUNTPOINTS
```

On some kernels (v5.14, v6.8) an ext4 error also makes the mount read-only, and [HostFilesystemReadOnly](#hostfilesystemreadonly) fires for the same fault. The alert ends 5 minutes after the line and the filesystem stays stopped: find the failing disk or the corruption, stop what uses the filesystem, unmount it, check it (`e2fsck`, `xfs_repair`) and mount it again.

When the collection fails: without the kernel journal receiver nothing fires, and no alert names that. A stopped filesystem that holds the journal itself or the Collector (often `/`) probably never delivers the line (assumption, not tried): what remains then is [CollectorAbsent](collector.md#collectorabsent).

Seen in the lab:

- pgha: `filesystem-shutdown` (suite `pgha-20261230T221901Z-8f95641`, delivered after 123 s)

## HostMemoryAvailableLow

`MemAvailable` is under 10 % of the host's memory for 2 minutes. Reference: [HostMemoryAvailableLow](../reference/host-pack-alerts.md#hostmemoryavailablelow).

Look first: On the host.

```bash
grep -E '^(MemAvailable|MemTotal):' /proc/meminfo
```

`memkb` and `avail_share` in `lab/pgha/scenarios/memory-pressure.sh` read the same two fields.

Seen in the lab:

- pgha: `memory-pressure` (suite `pgha-20261118T225346Z-e47dc14`)

## HostCPUSaturated

For 15 minutes more than 95 % of the host's CPU time was neither idle nor waiting for I/O, and neither this time yesterday nor a week ago explains it (see below). Reference: [HostCPUSaturated](../reference/host-pack-alerts.md#hostcpusaturated). The alert names the host, not a process.

Look first: If the description says steal is high, the hypervisor gave the CPU time to others: look at the machine that hosts this one. Otherwise the processes on the host, then what the database runs.

```bash
ps -eo pid,user,%cpu,time,cmd --sort=-%cpu | head -15
```

```sql
SELECT pid, usename, datname, state, wait_event_type, now() - query_start AS running, left(query, 80) FROM pg_stat_activity WHERE state = 'active' ORDER BY query_start;
```

`%cpu` of `ps` is the average over the life of a process; `top` shows the present one. The load average is no measure of this: it also counts processes that wait for the disk. The top statements of the PostgreSQL dashboard say which statements used the time.

A nightly or weekly job that fills the machine fires the first time only. The alert counts the full minutes (above the limit) of the last 2 hours and compares them with the 4 hours around them yesterday, and a week ago. It is silent while either of those had 10 or more and today has no more than it. So a job that moves by up to an hour stays silent; one that starts more than an hour earlier fires, and so does one in another rhythm, such as every second day, each time. A fault that returns at the same hour is silenced like a job. A container or a unit with a CPU quota can be starved while the host is idle; this alert does not see it.

What follows from comparing counts, with figures from synthetic series. A loaded minute is not yet a full one: full means that the 5 minute share is above the limit, so a load of 12 minutes makes 8 full ones.

- An ordinary job that takes about 20 to 30 minutes longer than then fires for 5 to 15 minutes near its end. One that runs much longer fires to its end: 30 minutes taking 75 from minute 45, 60 taking 180 from minute 75. A job that already took 150 minutes or more can run 20 to 60 minutes longer without an alert.
- A fault that begins after a load of yesterday, by the clock, or after a usual job is reported later while that load is inside the 4 hours. After a load of 60 minutes it takes 75 minutes for a fault that begins up to 2 hours after the load began and 47 at 3 hours; a fault shorter than that is not reported. With a job of 180 minutes from 01:00, a fault from 04:00 is reported after 75 minutes, from 05:00 after 77, from 06:00 after 47, and from 07:00 after the usual 19.
- A fault that begins up to an hour before the clock time of a load of yesterday is reported once it has lasted about as long as that load: 75 minutes for a load of 60. The same holds for a load of a week ago. With a usual job of two hours or more there it can take longer: 135 minutes for a job of 120, about five hours for one of 180, six for one of 240, and one of 300 can hide it.
- About 120 full minutes or more within the 4 hours of yesterday, or of a week ago, can also end an alert that was sent, in the middle of a fault. One load of 124 minutes does it for 136 minutes, 180 for three hours, 240 for four; two loads of 65 minutes an hour apart for 74 minutes. Less is enough when the fault is not full all the time: with 3 minutes of each hour below the limit, or a Collector gap, a load of 90 to 110 minutes. So an alert that ended by itself does not say the CPU is free: look at the panel CPU busy share.
- Load in every hour delays the report of a fault: 12 loaded minutes an hour to 43 minutes at the most, 20 to about an hour, 30 to about two hours. From 34 loaded minutes in every hour on, a fault is not reported.
- A usual job that starts soon after a fault can fire, when the two together put more full minutes into 2 hours than the job alone did.
- A host that is always full is reported for about 25 hours, then no more.

When the collection fails: without `system.cpu.time` nothing fires and a firing alert ends; a stopped Collector is [CollectorAbsent](collector.md#collectorabsent). After a gap or with less than 8 days of retention there is no history to compare with, and a usual job fires.

Seen in the lab:

- pgha: `cpu-saturated` (suite `pgha-20261230T180214Z-ca57310`, delivered after 1287 s)

## HostSwapActivity

More than 1 MiB a second has been read back from swap over 5 minutes, for 10 minutes. Reference: [HostSwapActivity](../reference/host-pack-alerts.md#hostswapactivity). The alert names the host, not a process.

Look first: On the host, the rate (`si` of `vmstat`), then who holds swap.

```bash
vmstat 5 5
grep VmSwap /proc/[0-9]*/status | sort -k2 -rn | head
```

A PostgreSQL backend's `VmSwap` does not include the shared buffers it maps (they are shared memory: `VmSwap` counts private pages only, proc(5)). Look at what grew: `shared_buffers` and `work_mem` times the sessions, a process with a large heap, another service on the host. Swap space in use without pages coming back is no fault and does not fire.

When the collection fails: without `system.paging.operations` nothing fires and a firing alert ends; a stopped Collector is [CollectorAbsent](collector.md#collectorabsent). A host without swap reports 0.

Seen in the lab:

- oracle: `swap-activity` (suite `oracle-20261230T201142Z-adf5da8`, delivered after 685 s)

## HostDiskIOSaturation

A whole disk had more than 10 requests in flight on average for 30 minutes. Reference: [HostDiskIOSaturation](../reference/host-pack-alerts.md#hostdiskiosaturation). The metric is iostat's `aqu-sz`: requests arrive faster than the disk completes them, so each waits longer in the queue. The rule, threshold and duration follow node_exporter's `NodeDiskIOSaturation` (source in `packs/host/rules.yml`).

Look first: On the host, for the device in the alert, the average number of requests in flight over 10 seconds (field 11 of the device's `stat`, milliseconds weighted by the requests in flight), then which process does the I/O.

```bash
a=$(awk '{print $11}' /sys/block/<device>/stat); sleep 10; b=$(awk '{print $11}' /sys/block/<device>/stat); echo $(( (b - a) / 10000 )) requests in flight
```

Form from `queue_depth` in `lab/pgha/scenarios/disk-saturated.sh`, which reads the same counter the metric comes from (Linux `Documentation/admin-guide/iostats.rst`, field 11). `iotop -oPa` or `pidstat -d 5` (not installed on the lab VMs) name the process.

Seen in the lab:

- pgha: `disk-saturated` (suite `pgha-20261230T221901Z-8f95641`, delivered after 1896 s)

## HostDiskLatencyHigh

For 15 minutes the mean time of a read or a write on a whole disk was above 50 ms and more than three times what it was around this time yesterday and a week ago, or above 1 s whatever it was then, with at least one such operation a second. Reference: [HostDiskLatencyHigh](../reference/host-pack-alerts.md#hostdisklatencyhigh). The alert names the host, the device and the direction, not a process. A disk that completes almost nothing is [HostDiskStalled](#hostdiskstalled), a long queue [HostDiskIOSaturation](#hostdiskiosaturation).

Look first: On the host, the requests and the mean time of each kind over 10 seconds, then the kernel's lines.

```bash
d=<device>
a=($(cat /sys/block/$d/stat)); sleep 10; b=($(cat /sys/block/$d/stat))
mean() { n=$(( b[$1] - a[$1] )); echo "$n requests, $(( n > 0 ? (b[$2] - a[$2]) / n : 0 )) ms each"; }
echo "read: $(mean 0 3); write: $(mean 4 7); flush: $(mean 15 16)"
journalctl -k | grep -iE "$d|I/O error|timeout|hung|reset" | tail -20
```

Reads and writes are what the metric is made of (fields 1 and 4, 5 and 8 of the device's `stat`, Linux `Documentation/admin-guide/iostats.rst`). Flushes (fields 16 and 17) are not collected on their own, but the request of an fsync that asks for a flush is counted as a write too, with its wait in the write time. On a Debian 13 VM (virtio disk, kernel 6.12.122, 2026-12-29) 1446 fsyncs with nothing to write counted 1446 writes of 245 ms together beside 1446 flushes of 239 ms. Among many fast writes a slow flush hardly moves the mean, so read the flush line above when commits are slow and this alert is silent.

Then compare with what PostgreSQL measured for the same instance (`postgresql.io.operation_time`, `pg_stat_io`; needs `track_io_timing`, and for the object `wal` `track_wal_io_timing`, which the labs leave off):

```promql
sum by (device, direction) (rate(system.disk.operation_time{service.instance.id="<instance>", device="<device>"}[5m]))
  / sum by (device, direction) (rate(system.disk.operations{service.instance.id="<instance>", device="<device>"}[5m]))

sum by (postgresql.io.backend_group, postgresql.io.operation) (rate(postgresql.io.operation_time{service.instance.id="<instance>", postgresql.io.object="relation"}[5m]))
  / sum by (postgresql.io.backend_group, postgresql.io.operation) (rate(postgresql.io.operation{service.instance.id="<instance>", postgresql.io.object="relation"}[5m]))
```

- The disk's time includes the wait in the block layer's queue. High latency with few requests in flight (panel Disk queue depth) points at the device or the path to it: a failing drive, a cloud volume at its limit, a storage network. High latency with many requests in flight means requests wait behind others: find who does the I/O, as for [HostDiskIOSaturation](#hostdiskiosaturation).
- PostgreSQL reads and writes through the OS page cache unless direct I/O is turned on (PostgreSQL 18 docs, developer options, `debug_io_direct`), so its read and write times do not have to follow the disk's: a cached read takes microseconds whatever the disk does, and a write can return before the disk has it. A slow disk shows there in reads that miss the cache and in `fsync`.
- PostgreSQL slow and the disk fast: the time is spent above the device (a filesystem, a cgroup's I/O limit, writeback of the page cache) or on another disk than the one you read (assumption, not tried in a lab).

When it ends, and an alert that ended does not say the disk is fast again (look at the panel Disk latency):

- after about a day, because the slow disk is then what was there yesterday (not above the limit of 1 s, which looks at no history);
- when HostDiskIOSaturation takes over: the queue above its limit for that alert's whole 30 minutes;
- when the disk gets so slow that less than one operation a second completes: then HostDiskStalled speaks, if the disk is also busy all the time.

What counts as usual is a mean that the disk reached in 10 minutes of the two hours around this time yesterday, or a week ago, not in a row. A nightly or weekly job with slow reads at the same hour and of similar length fires the first time only, unless its mean is above 1 s: then it fires every time. A job that moves by more than an hour a day fires each day (40 minutes of slow reads, 3 hours later each day, do). A slow spell at this hour yesterday delays today's alert until it has left the two hours. A lab that sets `obenhub.host.disk_latency.limit` above 1 s has to raise `obenhub.host.disk_latency_ceiling.limit` too. A disk that appears under a new name has no history and is news again.

Not seen: a disk that gets slower day by day (10 ms, doubled daily) is never three times what it was yesterday. Only the limit of 1 s reports it (`obenhub.host.disk_latency_ceiling.limit`); until then only the dashboard panel shows it.

When the collection fails: without `system.disk.operation_time` or `system.disk.operations` nothing fires and a firing alert ends; a stopped Collector is [CollectorAbsent](collector.md#collectorabsent).

Seen in the lab:

- pgha: `disk-latency` (suite `pgha-20261230T221901Z-8f95641`, delivered after 1052 s)

## HostDiskStalled

For 2 minutes requests waited on a whole disk and it completed fewer than two reads and writes a second, both directions together and measured over 2 minutes: what waits on it does not come back. Requests waited means a request in flight more than 90 % of the time (`system.disk.io_time`), or at least one pending at every sample (`system.disk.pending_operations`), which is what sees a hang on Linux 5.0 to 5.17, where the busy time does not advance while requests hang (read in the kernel source, not run on such a kernel). Reference: [HostDiskStalled](../reference/host-pack-alerts.md#hostdiskstalled). The alert names the host and the device.

Look first: On the host, the kernel's lines, the path to the device and the processes that wait.

```bash
d=<device>
dmesg -T | grep -iE "$d|I/O error|timeout|reset|hung|blocked for more" | tail -30
readlink -f /sys/block/$d; cat /sys/block/$d/device/state /sys/block/$d/inflight
ps -eo pid,stat,wchan:32,cmd | awk '$2 ~ /^D/'
```

`inflight` is the number of reads and of writes that wait in the device. The path that `readlink` prints names the controller and the bus; behind it are the cable, the volume or the storage network.

- A database that hangs on this disk may not fail over by itself (assumption, not tried: the process that decides can go on while PostgreSQL waits for the disk). Look at the primary (`patronictl list`, whether a write commits) and be ready to fail over by hand.
- The pending count is seen at the samples only: a slow disk that completes fewer than two operations a second and has a request at every sample fires although it is not busy all the time (synthetic series: 1.5 operations a second, 70 % busy, about half a second an operation). That is reported on purpose.
- A discard (`fstrim`, `blkdiscard`) that runs for about 4 minutes or more on an otherwise idle disk looks the same, because discards are counted in fields the scraper does not read: look for that process first.
- Not seen: a disk that refuses every request at once is not busy (then the filesystem's alerts and PostgreSQL's errors speak); a stall that is over within about 4 minutes; a disk that stalls while two operations a second or more still complete (then HostDiskLatencyHigh, after 15 minutes); a multipath device with every path down that queues its requests (`queue_if_no_path`), because they wait in `dm-N`, which neither alert reads, while its `sd` paths are idle (reasoning, not tried). If the stalled disk is the one the host runs from, the Collector may stop too, and [CollectorAbsent](collector.md#collectorabsent) is what you see (assumption, not tried).
- With more than 10 requests in flight for 30 minutes, HostDiskIOSaturation fires beside it.

When the collection fails: without `system.disk.operations`, or without both `system.disk.io_time` and `system.disk.pending_operations`, nothing fires and a firing alert ends.

Seen in the lab:

- pgha: `disk-stalled` (suite `pgha-20261230T221901Z-8f95641`, delivered after 269 s; 187 s on a disk that was new to the store, suite `pgha-20261230T171135Z-a175137`)

## HostOOMKill

The kernel's OOM killer killed a process on the host in the last 5 minutes, either because the host ran out of memory or inside a memory cgroup (a unit with `MemoryMax`, a container). Reference: [HostOOMKill](../reference/host-pack-alerts.md#hostoomkill). A LogsQL rule (`packs/host/log-rules.yml`) on the kernel log in VictoriaLogs, so it needs the host Collector's `journald/obenhub-host-kernel` receiver.

Look first: The kernel lines of the kill, which name the victim and the memory state (`<host>` is the `host.name` of the alert).

```logsql
host.name:=<host> journald._TRANSPORT:=kernel syslog.identifier:=kernel _time:1h ("Killed process" or "invoked oom-killer")
```

Form from the rule's own filter; `oom_kill` in `/proc/vmstat` counts the kills since boot. Which unit lost a process is in `systemctl show -p Result <unit>` (`oom-kill`).

Seen in the lab:

- pgha: `oom-kill` (suite `pgha-20261130T053909Z-a08712a`)

## HostOutOfFileDescriptors

Reference: [HostOutOfFileDescriptors](../reference/host-pack-alerts.md#hostoutoffiledescriptors). The kernel said the system-wide limit of open files is reached, or PostgreSQL said it is out of file descriptors, in the last 5 minutes. The alert names the machine, not the process that holds the files. Where the host's data has no cluster name (the pack's own Collector fragment sets none), the kernel's line and PostgreSQL's give one alert each.

Look first: The line itself, then on the host.

```logsql
service.instance.id:=<instance> _time:1h ("file-max limit" or "out of file descriptors") | fields _time, _msg
```

```bash
cat /proc/sys/fs/file-nr /proc/sys/fs/file-max      # open, unused, limit
for p in /proc/[0-9]*; do echo "$(sudo ls "$p/fd" 2>/dev/null | wc -l) ${p#/proc/}"; done | sort -rn | head
cat /proc/<pid>/limits
```

PostgreSQL's line says which limit: "Too many open files in system" is the host's (`fs.file-max`), "Too many open files" the process's own (`ulimit -n` of the service, `LimitNOFILE`); lower `max_files_per_process` or raise the limit. PostgreSQL closes files of its own and retries, so statements may still succeed.

When the collection fails: the rule reads logs, so it needs the kernel journal of the host Collector and PostgreSQL's server log in VictoriaLogs. The alert ends 5 minutes after the last line, whether or not the shortage is over, and a shortage can pass with no line (the kernel repeats its line only at a new high of open files). Silence is no proof of room: no metric says how many files are open.

Both lines were fired into the rule on a scratch Debian 13 VM (2026-12-29). The lab scenario writes the two lines by hand: it shows the path from the logs to the alert, not a real shortage.

Seen in the lab:

- pgha: `file-descriptors` (suite `pgha-20261230T221901Z-8f95641`, delivered after 88 s; the scenario writes the two lines by hand, no real shortage)

## HostNetworkErrors

For 1 hour more than 1 % of an interface's packets in one direction were errors, at least 30 in each 5 minutes. Reference: [HostNetworkErrors](../reference/host-pack-alerts.md#hostnetworkerrors). The alert names the host, the interface and the direction, not the peer or the connections that suffer.

Look first: On the host, the interface's counters by kind, then the driver's own.

```bash
ip -s -s link show dev <device>
ethtool -S <device> | grep -iE 'err|crc|drop|miss'
```

Received errors point to what arrives (cable, port, the far end, a hypervisor's bridge), transmit errors to what cannot be sent (carrier, the NIC, its driver). Dropped packets are on the dashboard and fire nothing: a received packet that no protocol listens to is counted there too (`include/uapi/linux/if_link.h` at v6.12, `rx_dropped`). TCP retransmissions are not collected.

When the collection fails: without `system.network.errors` or `system.network.packets` nothing fires and a firing alert ends; a stopped Collector is [CollectorAbsent](collector.md#collectorabsent). The alert also ends when less is sent, so an ended one does not show that the link is repaired.

Seen in the lab:

- pgha: `network-errors` (suite `pgha-20261230T221901Z-8f95641`, delivered after 3651 s, an hour of it the rule's `for`; it is not in the full suite and runs on request)

## HostNetworkErrorsPersistent

Errors of an interface in one direction that stay or come back: for 15 minutes the last hour's errors were more than 0.1 % of its good packets and at least 100, with errors in at least 4 five minute steps of the last 2 hours. Reference: [HostNetworkErrorsPersistent](../reference/host-pack-alerts.md#hostnetworkerrorspersistent). The share, the counts and the times are choices without a source.

Look first and read the counters as for [HostNetworkErrors](#hostnetworkerrors). Then find when the errors come (the dashboard panel Network errors): a link that loses frames all the time points to hardware, errors at one hour of the day to load (a backup).

A link that stays above 1 % fires both alerts only with at least 30 errors in each 5 minutes; with fewer, but at least 100 an hour, this alert alone speaks, also far above 1 %. Both exist because the first reads the share now and this one over an hour: silencing this one by the first would lose a link whose errors pause. On synthetic series one episode of up to about 11 minutes does not fire, one of about 15 minutes or more does, two of 6 minutes within an hour and a half do, and one minute of errors an hour does not. It can stay up to an hour after the errors stopped.

When the collection fails: as for [HostNetworkErrors](#hostnetworkerrors).

Seen in the lab:

- pgha: `network-errors` (suite `pgha-20261230T221901Z-8f95641`; firing in the store about 30 minutes after the errors began, and until about an hour after they stopped; it runs on request)

## HostClockOffset

For 10 minutes chronyd's remaining correction of the system clock was above 100 ms. Reference: [HostClockOffset](../reference/host-pack-alerts.md#hostclockoffset). The alert names the host, not what moved the clock.

Look first: On the host.

```bash
chronyc tracking
chronyc sources -v
journalctl -u chrony --since -1h    # chronyd on RHEL
```

The correction is measured against the sources chronyd has selected. A clock that follows one wrong source reads as right: only `chronyc sources` with several independent sources, or another host, shows that.

Not seen: an offset that chronyd slews away. Its default `maxslewrate` is 83333.333 ppm, a twelfth of a second each second (chrony 4.6.1, `doc/chrony.conf.adoc`), so at the fastest X seconds are gone in 12 X seconds, and an offset below about 50 s can be gone before the 10 minutes are over (calculated, not measured; [known gaps](../roadmap.md#known-gaps-accepted-for-now)). An offset that chronyd steps (`makestep` in its configuration) does not last either. A silent alert does not say the clock was never wrong: `chronyc tracking` shows the last offset.

`chronyc makestep` is the answer when the alert stays, the sources are right and the wrong time does more harm than a jump: chronyd drops the rest of the slew and sets the clock at once (chrony 4.6.1, `doc/chronyc.adoc`). The same page warns that certain software is seriously affected by such jumps. On a running database, assumptions, none tried here: after a jump backwards, later commits and log lines carry earlier times than earlier ones, which misleads a `recovery_target_time` and a reading of the log; jobs scheduled by the wall clock can run twice or, after a jump forwards, not at all. Prefer to step a primary in a maintenance window, or after a switchover.

What a wrong clock breaks here:

- Time stamps. A log record's time is what the origin clock said (OpenTelemetry [logs data model](https://opentelemetry.io/docs/specs/otel/logs/data-model/#field-timestamp)), and the host Collector stamps its metric points with the same clock, so events of this host line up wrongly with those of the others.
- Certificate checks. A certificate is valid at a time, the verifier's (RFC 5280, section 6.1.3 (a)(2)): a clock far off can refuse a good certificate or accept an expired one.
- Point-in-time recovery. A commit record carries the primary's wall-clock time (`xact_time`, `src/backend/access/transam/xact.c`), and `recovery_target_time` is compared with it (`xlogrecovery.c`; PostgreSQL `REL_18_STABLE`, read 2026-12-29). A target time taken from another clock stops at another commit.
- Patroni: not its leader lock. Patroni 5.0.0 times its TTL with `time.monotonic()` (`patroni/ha.py`), and etcd 3.7.5 builds a lease's expiry from `time.Now()` and reads it with `time.Until()` (`server/lease/lease.go`), which Go measures on the monotonic clock. A scheduled switchover or restart does follow the wall clock (`should_run_scheduled_action` in `ha.py`).

When the collection fails: if chronyd stops or says it is not synchronised, the last offset is held for 40 minutes and [HostClockUnsynchronised](#a-clock-that-is-not-synchronised) follows. A host without the chrony receiver, or with another time client such as `systemd-timesyncd`, has no clock signal at all.

Seen in the lab:

- pgha: `clock-offset` (suite `pgha-20261230T032403Z-d4086b4`, delivered after 702 s)

### A clock that is not synchronised

The alert [HostClockUnsynchronised](../reference/host-pack-alerts.md#hostclockunsynchronised); no lab scenario fires it, its rule has unit tests. It says in its summary which of three things it saw for 30 minutes:

| Summary | What is known | Look at |
| --- | --- | --- |
| chronyd says so | chronyd reports `Not synchronised`: no source since its start, sources that disagree, or something else stepped the clock | `chronyc sources -v`, the log of chronyd |
| no update for 2 hours | chronyd still reports itself synchronised, and `ntp.time.last_offset` has not changed: what sources that stop answering look like | `chronyc sources`: the column `Reach` is 0; firewall, DNS, the time servers |
| chronyd gives no offset | the Collector had an offset within the last 7 days and has none now, while `system.uptime` arrives | `systemctl status chrony`; `ss -ulpn` for 127.0.0.1:323; the Collector's log |

The clock then runs on its last frequency and drifts, and no series says by how much. A host that never had a chronyd the Collector reached is not reported, and neither is one whose chronyd serves its own clock without a source (`local stratum`, an offset of exactly 0). Where `maxpoll` is 14 or more the second case fires without a fault, with 13 after one missed update. After 7 days without an offset the third case ends by itself, whether chrony was removed on purpose or not.

## HostUnitFailed

A listed systemd unit was failed or activating for most of the last 10 minutes, or systemd restarted it 3 times or more within 10 minutes. Reference: [HostUnitFailed](../reference/host-pack-alerts.md#hostunitfailed). The alert names the host and the unit, not why it fails.

Look first: On the host.

```bash
systemctl status <unit>
systemctl show <unit> -p ActiveState -p SubState -p Result -p NRestarts
journalctl -u <unit> --since -30min
```

`failed` for good: read the journal, repair, then `systemctl reset-failed <unit>` and start it. `activating` with `auto-restart`: a crash loop, the journal has the reason each time. A start that only takes long (a recovery) is also `activating`. What the unit runs has its own alerts where it matters: [PostgreSQL](postgresql.md), [Patroni](patroni.md), [etcd](etcd.md), [CollectorAbsent](collector.md#collectorabsent), [HostClockUnsynchronised](#a-clock-that-is-not-synchronised).

When the collection fails: a unit that systemd has not loaded has no series, and nothing fires for it (a name with a typing mistake or an alias stays silent: check the panel after adding one). Without `systemd.unit.state` and `systemd.service.restarts` nothing fires and a firing alert ends; a stopped Collector is [CollectorAbsent](collector.md#collectorabsent), and a Collector that runs while its connection to the bus is gone shows only in its log. A `oneshot` unit with `RemainAfterExit=yes` reads active after its start whatever becomes of its processes. The alert also ends when the unit is stopped on purpose or reset, so an ended one does not show that the unit runs.

Seen in the lab:

- pgha: `unit-failed` (suite `pgha-20261230T032403Z-d4086b4`, delivered after 128 s)

## HostRebooted

The host booted less than 5 minutes ago, whatever the reason. Reference: [HostRebooted](../reference/host-pack-alerts.md#hostrebooted).

Look first: First kernel line after the boot.

```logsql
host.name:=<host> _time:>$T_START "Linux version" | sort by (_time) | limit 1 | fields _time
```

`first_line_time` and its `"Linux version"` filter in `lab/pgha/scenarios/leader-killed.sh`, which find the boot of the old leader; run through the VictoriaLogs query endpoint `/select/logsql/query`, as `vl` in `lab/scenarios/lib-core.sh`. Lines before it are the last ones of the previous boot.

Seen in the lab:

- pgha: `leader-killed`, `network-partition` (suite `pgha-20261118T225346Z-e47dc14`)
