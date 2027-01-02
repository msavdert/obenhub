# Homelab target

A long-running target: obenhub observes the owner's homelab CloudNativePG
clusters `database/postgres` (3 instances) and `keycloak/keycloak-db` (2) and
keeps one record per week of what it saw. Nothing here is injected or reset.
Decisions: [ADR 0011](../../docs/adr/0011-long-running-target.md). The homelab
repository owns the namespace `obenhub`, the role `obenhub_monitor` and the
Secret `obenhub-monitor` in it (keys `username`, `password`), and monitors
itself; obenhub only reads.

## What runs

On the box, Compose project `obenhub-homelab` (`mon/compose.yaml`, built from
`lab/mon/compose.base.yaml` and the packs by `extends` and mounts; retention 8
weeks for metrics and logs; named volumes; `restart: unless-stopped`):

| Service | Address |
|---|---|
| gateway Collector, OTLP/HTTP with mutual TLS | `10.0.0.11:64318` (LAN) |
| VictoriaMetrics | `127.0.0.1:64428` |
| VictoriaLogs (also the Alertmanager sink) | `127.0.0.1:64429` |
| vmalert, vmalert-logs | `127.0.0.1:64880`, `127.0.0.1:64881` |
| Alertmanager | `127.0.0.1:64093` |
| Grafana (CloudNativePG and PostgreSQL dashboards) | `127.0.0.1:64300` |

Ports and addresses are in `config.sh`; no lab uses 64xxx. Rules are the
packs' own with their default thresholds (collector, postgresql, cnpg, k8s,
host); `mon/vmalert/inventory.yml` only lists the expected Collectors and
instances.

The same stack takes a second target, the box that hosts the labs
([`targets/box/`](../box/README.md)): the host rules and the host dashboard are
its own, as are two entries of the inventory.

In the homelab, namespace `obenhub`, two Helm releases of the chart pinned in
`lab/k8s/versions.sh`: `agent` (DaemonSet, one pod per node) and `cluster` (one
replica). The values are the shared base `lab/k8s/otel/{agent,cluster}-values.yaml`
(without the lab-only `*-lab-values.yaml`) plus `otel/{agent,cluster}-overlay.yaml` (what differs and why is at the top of
each). Identity: `service.namespace=obenhub-target`, `obenhub.cluster.name`
`homelab-postgres` or `homelab-keycloak-db`. Scope: the `postgresql` pack
(receiver, `sql_query`, slow tier), the CloudNativePG exporter's `cnpg_collector_*`,
the database pods' container and volume series and their Kubernetes events, and
the Collectors' self-telemetry; no node, control-plane or other workload series.

## Commands

```sh
mise run target:homelab:mon:up            # .env, PKI if missing, the stack
mise run target:homelab:collector:render  # helm template, needs network for the chart
mise run target:homelab:collector:dry-run # preflight + server-side dry run, changes nothing
mise run target:homelab:collector         # install or upgrade
mise run target:homelab:window -- --append   # record of the last complete week
mise run target:homelab:windows:check     # the 1.0 criterion; -- --status for the streak
```

`collector.sh` refuses to run when the namespace or the monitoring Secret is
missing, or when the live CloudNativePG pods differ from the inventory. It
writes only inside the namespace (two ConfigMaps, the Secret
`obenhub-gateway-client`, the releases); the chart's ClusterRoles and ClusterRoleBindings
are the only cluster-scoped objects. From the clusters' CA Secrets it reads `ca.crt` only.
The kubeconfig stays in the homelab checkout (`config.sh`).

The PKI (`pki/`, gitignored) is created by `scripts/pki.sh`. After a rollback of
the box, rerun `mise run target:homelab:pki` and `target:homelab:collector`: a new CA
means a new client certificate for the cluster side.

## Events of the delivered alerts

The service `event-watch` (`mon/compose.yaml`) runs
[`agent/event/watch.py`](../../agent/event/watch.py) with `--lab homelab`: one
diagnosis event per notification with new alerts, of both targets, in its volume
`events` (`/events/events/*.json`, one line per event in
`/events/deliveries.jsonl`). Its inventory is `targets.json`, kept by hand and
compared with `mon/vmalert/inventory.yml` by `target:homelab:windows-test`.
`target:homelab:mon:up` starts it with the stack; to start only it, from the
checkout that runs the stack:

```sh
docker compose -f targets/homelab/mon/compose.yaml up -d --no-deps event-watch
```

## Observation window

`scripts/target-window.py` builds the record of one ISO week from the stack
(fields in its docstring); the explanations of delivered alerts start as
`unexplained` and are replaced by hand (`fault`, `rule-change`) in the pull
request that commits `results/windows.jsonl`. `scripts/check-target-windows.py`
passes when the last four records are consecutive weeks with coverage 0.99 or
more and nothing unexplained. Both are tested against fixtures by
`mise run target:homelab:windows-test` (part of `mise run check`). Coverage counts
instances per cluster: a minute is covered when each cluster had at least
`spec.instances` distinct instances reporting the heartbeat, with the counts read
from the CloudNativePG Cluster objects at record time and written into the
record (`expected`); so record a week soon after it ends. The alert rules' inventory is a list of pod names
in `mon/vmalert/inventory.yml` that `collector.sh` checks against the live pods.
Alerts of the box target are not in these records.

## Not verified (state at the time this was written, nothing installed in the homelab)

- Whether the homelab pods reach `10.0.0.11:64318` (the box reaches the nodes
  through the Proxmox host; the way back was not tested). The gateway itself
  was exercised from the box: a client certificate gets 200, none is refused.
- That the `postgresql` pack finds what its queries need in the
  `18.6-minimal-trixie` image, and that `obenhub_monitor` (pg_monitor) can
  read everything the pack reads.
- Collector cost on the 8 GiB nodes: requests 50m CPU and 64Mi, memory limit 256Mi
  are a start, not a measurement.
- Container logs are not collected: namespace `obenhub` enforces Pod Security
  `restricted`, which forbids the `hostPath` the log receiver needs, so
  `packs/postgresql/log-rules.yml` is loaded and has nothing to read. The
  rendered manifests passed a server-side dry run against that policy.
- The kubelet certificate is not verified (`insecure_skip_verify` on the
  kubelet receiver, as in the kind lab); whether Talos serves a certificate the
  service account CA verifies was not checked.
- `KubernetesNodeNotReady` stays silent by design (no node conditions are
  collected); the events filter assumes the `events.k8s.io/v1` shape in the log
  body (not read in the receiver source).
- Until the Collectors report, the stack raises `CollectorAbsent`; those
  notifications belong to no window and the first record starts after the install.
