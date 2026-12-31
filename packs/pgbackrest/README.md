# pgBackRest pack

`rules.yml` and `tests/` are the alerts on backup state; the metrics come from woblerr/pgbackrest_exporter (ADR 0007).

## Log records

`otelcol-log.yaml` is an add-on: the WARN and ERROR entries of pgBackRest's log files, on the hosts that write them.
Only the log says why a backup failed (`pgbackrest info` does not list a failed backup) and which file and page failed
a page checksum (`info` says only that the backup has an error); seen with pgBackRest 2.60.2 in a container of slice1's
image on 2026-12-31. Load it on every host that writes the files, with [`../otelcol-base.yaml`](../otelcol-base.yaml);
`otelcol.yaml` is not needed there. Give each host the `OBENHUB_PGBACKREST_INSTANCE_ID` and `OBENHUB_CLUSTER_NAME` of
the exporter's series, and put the Collector into the group that may read the files (mode 0640). Each record names
its host (`host.name`). The diagnosis event of a pgBackRest alert lists these records ([agent](../../agent/README.md)).

The errors of `archive-push` are not in these files but in the standard error file of each PostgreSQL server, and
neither this pack nor the PostgreSQL pack collects that file: slice1 does, with `file_log/primary-stderr` in
[its configuration](../../lab/slice1/otelcol/config.yaml).

## Collector fragment

`otelcol.yaml` is the Collector fragment of this pack: receivers, processors and the pipelines named `*/obenhub-pgbackrest*`, exporting to `otlp_http/obenhub`. It needs the base in [`../otelcol-base.yaml`](../otelcol-base.yaml) (exporter and extensions) and the files of this pack at `/etc/otelcol-contrib/packs/pgbackrest/`. The lab Collector configurations stay hand-written. `mise run lint:otelcol` validates the fragment with its base, starts the Collector once with it (a receiver that cannot reach its target is fine, one that cannot start is not), and fails when a lab block differs from it, except in hosts, ports, endpoints, targets, usernames and TLS settings, identity values, and the entries of `ALLOW` in `scripts/check-otelcol-fragments.py`, each with a reason; a lab credential must stay an `${env:...}` reference ([ADR 0005](../../docs/adr/0005-lab-collection-topology-and-packs.md) decision 3).

Variables:

| Variable | Meaning | Example |
| --- | --- | --- |
| `OBENHUB_CLUSTER_NAME` | obenhub.cluster.name, unique within the backend (ADR 0006 decision 7) | `pgha` |
| `OBENHUB_PGBACKREST_HOST` | host of pgbackrest_exporter; also server.address | `pgbackrest-exporter` |
| `OBENHUB_PGBACKREST_INSTANCE_ID` | service.instance.id; the add-on's records carry the same | `pgbackrest` |
| `OBENHUB_PGBACKREST_LOG_GLOB` | add-on `otelcol-log.yaml`: pgBackRest's log files (its `log-path`) | `/var/log/pgbackrest/*.log` |
| `OBENHUB_PGBACKREST_LOG_TIMEZONE` | add-on: the zone of the times in those files (default `UTC`) | `Europe/Istanbul` |
| `OBENHUB_PGBACKREST_PORT` | its port; also server.port | `9854` |
| `OBENHUB_SERVICE_NAMESPACE` | service.namespace of every series | `obenhub-lab` |
