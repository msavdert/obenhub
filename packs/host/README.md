# Host pack

`rules.yml` and `tests/` are the operating-system alerts; `log-rules.yml` holds the LogsQL rules on the logs (`HostOOMKill` and `HostFilesystemShutdown` on the kernel log, `HostOutOfFileDescriptors` on it and on PostgreSQL's server log), evaluated by the labs' second vmalert, with no unit test (`vmalert-tool` takes no logs); `dashboards/` holds the dashboard.

## Thresholds

Every policy threshold is a production default in the rule that a lab can override with a recorded series; the series, defaults and units are in the generated table [host-pack-alerts.md#thresholds](../../docs/reference/host-pack-alerts.md#thresholds).

## What a filesystem that fails looks like

The metrics show a filesystem that is read-only (`HostFilesystemReadOnly`, attribute `mode`). It is critical, so a mount made read-only on purpose after it was writable within 7 days pages: silence it. It stays critical because on kernels such as 6.8 (v5.14 too) an ext4 error can turn the mount read-only, and with the journal on that filesystem the kernel's line may never arrive (assumption, not tried). XFS does not turn read-only: it shuts down, the mount stays `rw`, `statfs` still answers and every access gives an input/output error. ext4 with `errors=remount-ro` on Linux 6.12.122 also keeps the mount `rw` (both tried on a Debian 13 VM, 2026-12-29; read in `fs/ext4/super.c`: 5.15.180, 6.1.140 and 6.6.100 keep it too, v5.14 and v6.8 set the mount read-only, and there both alerts fire for one error; the kernels of RHEL were not read). These two reach `HostFilesystemShutdown` only through the kernel's line, so only where the host Collector reads the kernel journal, and probably not when the stopped filesystem holds that journal (assumption, not tried). Network filesystems are not covered.

## CPU and swap

`HostCPUSaturated` sees the host's CPUs, not a limit on them: a container or a unit with a CPU quota can be starved while the host is idle, and nothing here says so. It compares the full minutes of the last 2 hours with those of the 4 hours around them yesterday and a week ago, so it needs 8 days of samples to know a weekly job; with less history it fires for one. What that can hide, and when a sent alert ends early, is in the [runbook](../../docs/runbooks/host.md#hostcpusaturated).

`HostSwapActivity` reads `system.paging.operations` of type `major`, which counts bytes although its unit says operations (contrib v0.167.0 with gopsutil v4.26.11; the rule's comment has the path). Pages served from zswap and zero pages are not counted by the kernel as swapped in.

## Disk latency

`HostDiskLatencyHigh` reads the mean time of a read or write per whole disk, `system.disk.operation_time` over `system.disk.operations`, needs at least one operation a second in that direction, and compares with the same time yesterday and a week ago; above 1 s it fires whatever the past was. Flushes are not reported on their own: since Linux 5.5 (`Documentation/ABI/testing/procfs-diskstats`) the kernel counts them in fields of their own (16 and 17 in the numbering of `Documentation/admin-guide/iostats.rst`), and the disk scraper reads neither (contrib v0.167.0 with gopsutil v4.26.11, `disk/disk_linux.go`: up to field 11). The request of an fsync that asks for a flush is counted as a write too, though, with its wait in the write time. On a Debian 13 VM (virtio disk, kernel 6.12.122, 2026-12-29) 1446 fsyncs with nothing to write counted 1446 writes of 245 ms together beside 1446 flushes of 239 ms. So a slow WAL fsync raises the write mean, but many fast writes beside it can hide it.

`HostDiskStalled` covers the other end, a disk that stops: busy more than 90 % of the time (`system.disk.io_time`) or with a request pending at every sample (`system.disk.pending_operations`, for kernels whose busy time stands still in a hang), and fewer than two reads and writes a second, over 2 minutes and for 2 more. It compares with no history. Discards (fields 12 to 15) are not read either, so a discard of about 4 minutes or more on an otherwise idle disk looks the same as a stall.

## Network errors

`HostNetworkErrors` reads `system.network.errors` against `system.network.packets` per interface and direction, on Ethernet and InfiniBand interfaces (`eth*`, `em*`, `p<slot>p<port>`, `en*`, `ib*`); the rule's comment says what is left out and why. `HostNetworkErrorsPersistent` is its second tier: the hour's errors above 0.1 % of the packets (`obenhub.host.network_error_persistent_ratio.limit`), at least 100, coming back in 4 five minute steps of 2 hours; these numbers are choices without a source. A link above 1 % fires both only with at least 30 errors in each 5 minutes; with fewer, but at least 100 an hour, the second alone speaks, also far above 1 %. One episode of up to about 11 minutes does not fire it, one of about 15 minutes or more does, and two of 6 minutes within an hour and a half do (synthetic series). Both exist because the first reads the share now and the second over an hour: silencing the second by the first would lose a link whose errors pause. Dropped packets fire nothing. TCP retransmissions and listen overflows are not collected: the hostmetrics network scraper reads interface counters, TCP connection states and conntrack (contrib v0.167.0, `networkscraper/network_scraper.go`).

## The clock

`HostClockOffset` and `HostClockUnsynchronised` need the add-on [`otelcol-clock.yaml`](otelcol-clock.yaml): add it as one more `--config` after `otelcol.yaml` on a host that runs chronyd. A host with `systemd-timesyncd` has no clock signal.

| Receiver | Decision | Reason |
| --- | --- | --- |
| `chrony` (beta; its metrics development) | used, over `udp://127.0.0.1:323` | asks the running chronyd and needs no rights; the unix socket is closed to the Collector's service user |
| `ntp` | not used | asks a time server, at most every 30 minutes, and says nothing about what keeps this host's clock |

## systemd units

`HostUnitFailed` needs the add-on [`otelcol-systemd.yaml`](otelcol-systemd.yaml): add it as one more `--config` after `otelcol.yaml` on a host with systemd, and name the units in `OBENHUB_HOST_UNITS`. Without the system bus the Collector does not start. The connection is opened once, at start (contrib v0.167.0, `systemdreceiver/scraper.go`): when the connection breaks (a restart of the bus daemon) the unit series stop until the Collector restarts, which only its log says (tried, 2026-12-29). A service of `Type=oneshot` with `RemainAfterExit=yes` stays active whatever happens to the processes it started: only a failed start is seen.

Do not list a unit that a timer starts (a job), by name or through a pattern. A `oneshot` service without `RemainAfterExit` reads "activating" for as long as it runs, which `HostUnitFailed` counts like the wait before a restart, so a run of more than about 5 minutes fires every time (a nightly job of 30 minutes did with synthetic series, tried on 2026-12-30, no test in this repository).

| Receiver | Decision | Reason |
| --- | --- | --- |
| `systemd` (alpha) | used, opt-in, listed units only | the state of a unit and systemd's own count of automatic restarts, over D-Bus without rights; its CPU and memory metrics are off, nothing reads them |

## File descriptors

Not collected as a metric: the hostmetrics scrapers read neither `/proc/sys/fs/file-nr` nor a process's limit, `process.open_file_descriptors` of other users' processes needs root (assumption, from how `/proc/<pid>/fd` is protected; not tried with the scraper), and a count without its limit is no alert. `HostOutOfFileDescriptors` reads what the kernel and PostgreSQL log when an open fails for it. The kernel's line needs a finite `fs.file-max` (systemd sets the maximum at boot) and comes once, not for each failed open; a program that hits its own limit and is not PostgreSQL is not seen. The scenario `file-descriptors` (lab/pgha) writes both lines by hand.

## How much history the forecasts need

`HostFilesystemFillingUp` reads 30 minutes and looks 4 hours ahead. `HostFilesystemFullWithinDays` compares a day with the same day a week
earlier: it needs 7 days of samples, never fires on a store that keeps less, and has unit tests only, because no lab scenario
runs for a week. For growth over months (a disk to order next quarter) keep a daily value for longer than the raw samples: a recording rule
of the day's median free space, or a store with downsampling. The labs keep 15 days and do neither.

## Collector fragment

`otelcol.yaml` is the Collector fragment of this pack: receivers, processors and the pipelines named `*/obenhub-host*`, exporting to `otlp_http/obenhub`. It needs the base in [`../otelcol-base.yaml`](../otelcol-base.yaml) (exporter and extensions) and the files of this pack at `/etc/otelcol-contrib/packs/host/`. The lab Collector configurations stay hand-written. `mise run lint:otelcol` validates the fragment with its base, starts the Collector once with it (a receiver that cannot reach its target is fine, one that cannot start is not) without the logs pipeline, because the contrib image has no `journalctl`, and fails when a lab block differs from it, except in hosts, ports, endpoints, targets, usernames and TLS settings, identity values, and the entries of `ALLOW` in `scripts/check-otelcol-fragments.py`, each with a reason; a lab credential must stay an `${env:...}` reference ([ADR 0005](../../docs/adr/0005-lab-collection-topology-and-packs.md) decision 3).

Variables:

| Variable | Meaning | Example |
| --- | --- | --- |
| `OBENHUB_HOST_INSTANCE_ID` | service.instance.id, the machine name | `pgha-1` |
| `OBENHUB_HOST_JOURNAL_UNITS` | systemd units whose journal is collected, a YAML list | `[patroni, etcd, otelcol-contrib]` |
| `OBENHUB_HOST_UNITS` | with `otelcol-systemd.yaml`: systemd units whose state is watched, a YAML list of names or patterns; the Collector does not start without it, and set but empty it means every service | `[patroni.service, etcd.service, chrony.service]` |
| `OBENHUB_SERVICE_NAMESPACE` | service.namespace of every series | `obenhub-lab` |
