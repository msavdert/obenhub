# Box target

The machine that hosts the labs, observed as a long-running target of its own
(roadmap section 8, [ADR 0011](../../docs/adr/0011-long-running-target.md),
addendum of 2026-12-31). Nothing here is injected or reset.

## What runs

One Collector, Compose project `obenhub-box` (`compose.yaml`): the fragments of
the [collector](../../packs/collector/README.md) and
[host](../../packs/host/README.md) packs as they are, this directory's
`otelcol.yaml` for what differs, and the mutual-TLS overlay of
`deploy/collector/`. It sends to the gateway of the homelab target's stack
([`targets/homelab/`](../homelab/README.md)) with a client certificate of its
own (`targets/homelab/pki/box/`, gitignored). That stack stores the series,
evaluates the packs' rules with their default thresholds and has the host
dashboard.

Identity: `service.namespace=obenhub-target`, host `agent-vm`
(`service.name=host`), Collector `otelcol-box`. No `obenhub.cluster.name`.

The container runs as the image's unprivileged user with no capabilities, a
read-only root, 256 MiB and no Docker socket, and listens on nothing. Of the
host it mounts, read-only:

- `/proc` and `/boot`;
- as `/hostfs`, not the host root but `hostfs/` of this directory, which holds
  only the two mount points and which `scripts/up.sh` creates. It is on the
  root filesystem, so `statfs` there gives that filesystem's numbers while none
  of its files are in the container (`up.sh` refuses a checkout elsewhere). No
  `/run`, no other disk, no container mounts.

In `/proc` it can read what any local user can, every process's command line
among it; no scraper here reads one.

It uses the box's network namespace, because `/proc/net` is the reader's own:
in a namespace of its own the network scraper would count the container's
interface. The price is that it also reaches what a bridged container would
not, the services on the box's loopback and its abstract Unix sockets. Nothing
is configured to connect to either.

## Installation

From the main checkout (the one that runs `obenhub-homelab`), updated to
`main`, with no suite running. Both commands belong to the installation:

```sh
mise run target:box:up          # the Collector; says whether its first export arrived
mise run target:homelab:mon:up  # within minutes: the stack loads the host rules, inventory and dashboard
curl -s http://127.0.0.1:64880/api/v1/rules | grep -o '"name":"host"'   # must print a line
```

`target:box:up` issues the box's client certificate from the CA of that
checkout and refuses where there is none. The second command touches the
homelab target's current week: it recreates `vmalert` and Grafana, `vmalert`
then loads the collector and PostgreSQL rules of the checkout as it is now,
which may be newer than the ones it ran (say so in that week's record), and
alerts that were pending lose their hold; one that stands may be delivered
again.

## What of the host pack is not here

| Alerts | Why |
|---|---|
| `HostClockOffset`, `HostClockUnsynchronised` | the box keeps time with `systemd-timesyncd` (read 2026-12-31); the pack's clock add-on needs chronyd |
| `HostUnitFailed` | the add-on needs the system bus socket in the container, a control interface of the whole machine; not mounted |
| `HostOOMKill`, `HostFilesystemShutdown`, `HostOutOfFileDescriptors` | no journal: the image has no `journalctl`, and the kernel's lines name processes and control groups that are not obenhub's. `packs/host/log-rules.yml` is not loaded |

Filesystems are `/`, `/boot` and `/boot/efi`, disks the whole disks,
interfaces `eth<n>` and `en[opsx]...`. A disk or mount added to the box is not
watched until it is listed. `system.paging.usage` is switched off: its `device`
is a swap file's path, and no rule or panel reads it. No rule fires for a host
whose series stop while the Collector runs; the window record shows it as
missing coverage. The box also holds the store: while it is down nothing
observes it, and that time is missing from the record.

## Thresholds on this box

All are the pack's defaults ([table](../../docs/reference/host-pack-alerts.md#thresholds)).
The root filesystem had 110 to 115 GB free of 414.9 GB (used plus free) in two
trials on 2026-12-31: `HostFilesystemSpaceLow` fires below 41.5 GB free (`df` shows about
90 % used) and `HostFilesystemNearlyFull` below 20.7 GB (about 95 %).
`HostRebooted` fires after every boot, planned or not.

## What leaves the box

Attribute values, read from the output of a trial Collector with this
configuration (file exporter, 2026-12-31). The metrics are numbers about the
whole machine; no process, command line, container, unit or other mount is
named, and no log is sent.

| Attribute | Values |
|---|---|
| `host.name`, `service.instance.id` (host) | `agent-vm` |
| `os.type` | `linux` |
| `service.namespace` | `obenhub-target` |
| `service.name` | `host`, `otelcol` |
| `service.instance.id`, `service.version` (Collector) | `otelcol-box`, `0.167.0` |
| `device` | `/dev/sda1`, `/dev/sda15`, `/dev/sda16`, `sda`, `eth0` |
| `mountpoint` | `/`, `/boot`, `/boot/efi` |
| `type` | `ext4`, `vfat`, `major`, `minor` |
| `mode` | `rw` (`ro` when one turns read-only) |
| `direction` | `read`, `write`, `receive`, `transmit`, `page_in`, `page_out` |
| `protocol` | `tcp` |
| `state` | CPU, memory, filesystem and TCP connection states |
| `status` | process states, as counts |
| Collector's own metrics | names of its components and scrapers (`receiver`, `processor`, `exporter`, `scraper`, `detector`), `transport`, `data_type`, `otel.signal`, `outcome` |

77 host series and 42 of the Collector in the trial (its exporter was the file
one; with the OTLP exporter the self-telemetry differs a little).

## Commands

```sh
mise run target:box:window -- --append   # record of the last complete week
mise run target:box:windows:check    # four good weeks; -- --status for the streak
mise run target:box:ps               # and target:box:down
```

After a rollback of the box, run `target:homelab:mon:up` first (it makes a new
CA), then `target:box:up`.

## Observation window

As for the homelab (ADR 0011, decision 5), in `results/windows.jsonl`: one
record per ISO week, coverage at least 0.99 and nothing unexplained. The record
holds the alerts of `agent-vm` and `otelcol-box` only, and the homelab's records
leave those out. On the box, `fault` also covers work run on it that really
caused the condition (ADR 0011, addendum of 2026-12-31).

A week must not look good with no host rule loaded:

- a minute is covered when the host's `system.uptime` arrived and `vmalert`
  recorded the box's inventory entry (`rules_minutes` in the record), which it
  does once it has read this inventory (`target:homelab:mon:up`, or a restart
  after the checkout was updated);
- the record is refused when `vmalert` has no rule group `host` at record time.

Neither shows that the host rules were evaluated in each minute of the week: no
series records it. A `vmalert` that ran with the inventory but without the host
rules for part of a week, and has them again when the record is made, is not
seen. Record the week soon after it ends.

## Not verified (state at the time this was written, nothing deployed)

- Nothing was sent to the stack: the new client certificate against the running
  gateway, `up.sh` against the real stack and the host rules on the box's series
  were not exercised.
- `system.processes.count` by status: in a trial 844 of 877 processes came out
  as `unknown`, although `ps` on the box shows most of them sleeping; the cause
  was not looked for. No rule or dashboard panel of the pack reads it.
- Cost over time: in two trials of one and two minutes the container used 64 and
  111 MiB of its limit (process RSS about 220 MiB, which counts the pages of
  the binary).
