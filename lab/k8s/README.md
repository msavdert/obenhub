# lab/k8s

A kind cluster (one control plane, three workers, cluster name `obenhub`)
running the CloudNativePG operator and one `Cluster` named `pg` in namespace
`obenhub`: three PostgreSQL 19 instances, one per worker (required pod
anti-affinity on `kubernetes.io/hostname`), 1Gi each on kind's default
StorageClass, database `app`. Collectors in the cluster push to a backend
Compose project on the box (`obenhub-k8s`).

## Prerequisites

- Docker, with access to the internet (images, the CloudNativePG manifest, the
  Helm chart repository).
- `curl`, `jq`, `sha256sum`, `openssl`.
- Linux x86_64 only (the `kubectl-cnpg` asset pattern in `mise.k8s.toml`).
- The tools pinned in [`mise.k8s.toml`](../../mise.k8s.toml), read only with
  `MISE_ENV=k8s` so that CI and `mise run check` do not download them (about
  235 MB): `kind` (the release whose node image `versions.sh` pins),
  `kubectl` (within one minor of the node image's Kubernetes version),
  `helm` and the `kubectl-cnpg` plugin (the scenarios call
  `kubectl cnpg promote`). `MISE_ENV=k8s mise install` fetches them.
  `scripts/check-tools.sh` compares each exactly with its pin, checks the
  kubectl skew and that the plugin pin equals `CNPG_VERSION`; `up.sh` runs it
  first and, when the tools are not on PATH, re-runs itself once under
  `MISE_ENV=k8s mise exec --`, as do the scenarios. `mise run
  lab:k8s:scenarios` sets the environment itself.
- `fs.inotify.max_user_watches` >= 524288 and `max_user_instances` >= 512
  ([kind known issues][kind-ki]); `up.sh` stops without changing sysctls if
  they are lower.
- Free ports on 127.0.0.1 (VictoriaMetrics 48428, VictoriaLogs 49428, vmalert
  48880, vmalert-logs 48881, Alertmanager 49093, Grafana 43000) and 44317 on the `kind` network's
  gateway address (see Monitoring).
- The backend services extend `lab/mon/compose.base.yaml`; the Alertmanager
  config and Grafana provisioning are the shared ones in `lab/mon/`.

```sh
lab/k8s/scripts/up.sh     # idempotent; about 7 minutes from nothing
lab/k8s/scripts/down.sh   # deletes the kind cluster, the backend and all data
```

`up.sh` waits for the CloudNativePG webhook endpoint (`CNPG_WEBHOOK_TIMEOUT`,
seconds, default 120, minimum 10) and for a healthy `pg` Cluster with every Pod
on the pinned images, which covers the operator's rolling restart after an
operator upgrade (`CLUSTER_READY_TIMEOUT`, default 900, minimum 30). The same
restart follows a changed `pg_stat_statements.*` parameter in
`cnpg/cluster.yaml`, which the top statements and the statement metrics need:
replicas first, then the primary in place (CloudNativePG 1.31,
`docs/src/rolling_update.md`). `up.sh` applies the file to a running lab too,
but does not wait for that restart: it checks the Pods' images. Check
`SHOW shared_preload_libraries` on every instance before a suite; without the
library `control` fails for want of `db.server.top_query` records.

`cnpg/cluster.yaml` sets `log_statement: ddl` for the diagnosis event ([agent](../../agent/README.md#ddl-log)); `up.sh`
applies it to a running lab (a reload), and gives the agent Collectors the cut of secrets and the WAL records later in
the same run, after the Cluster: on a running lab, DDL logged between the two steps is stored uncut, so set no password
by hand in that time. `control` fails while DDL logging or the cut is missing; it does not check the WAL records.

## Monitoring

```text
kind cluster                                   box (Compose project obenhub-k8s)
  agent DaemonSet (3, one per worker)  --+
    kubelet_stats, container logs,       |  OTLP/HTTP, plain
    PostgreSQL pack per CNPG pod,        |
    CNPG exporter (cnpg_collector_*)     +-> gateway Collector -> VictoriaMetrics, VictoriaLogs
  cluster Deployment (1)               --+   (172.16.9.1:44317)    vmalert -> Alertmanager, Grafana
    k8s_cluster, Kubernetes events
```

- Backend (`mon/`): the images and flags of `lab/pgha/mon`. Ports on
  127.0.0.1: VictoriaMetrics 48428, VictoriaLogs 49428, vmalert 48880,
  vmalert-logs 48881 (`packs/postgresql/log-rules.yml`), Alertmanager 49093, Grafana 43000. The gateway listens on the IPv4 gateway
  of the `kind` Docker network (`172.16.9.1` on the last run), port 44317,
  which `up.sh` reads with `docker network inspect` into `mon/.env`
  (gitignored). The traffic stays on this box's bridge, so it is plain OTLP/HTTP
  where pgha uses mutual TLS across VMs. Grafana provisions
  [cnpg.json](../../packs/cnpg/dashboards/cnpg.json) (CloudNativePG and Kubernetes: one panel per
  scenario alert, plus pod and node resources) and the shared PostgreSQL
  dashboard ([postgresql.json](../../packs/postgresql/dashboards/postgresql.json); its PgBouncer and logical-replication rows are empty
  here). `mise run lab:k8s:panels` runs both dashboards' queries against the
  live Grafana; panels marked "Data only during a scenario" are empty while the
  cluster is healthy, and "I/O: read latency" after an hour without a read
  of relation data (WAL reads are not timed here).
- Collectors (`otel/`): the official `opentelemetry-collector` Helm chart,
  two releases in namespace `obenhub-otel`, image
  `otel/opentelemetry-collector-contrib` pinned by tag and digest in
  `versions.sh`. Presets: `kubernetesAttributes` (all pipelines),
  `kubeletMetrics`, `logsCollection` (agent), `clusterMetrics`,
  `kubernetesEvents` (cluster).
- PostgreSQL pack: `receiver_creator` with `k8s_observer` creates the
  `postgresql` receiver and the `sql_query` receiver with
  `packs/postgresql/queries.yaml` (mounted from a ConfigMap) for every
  pod labelled `cnpg.io/cluster=pg` on the agent's own node. Series are named
  by pod (`service.instance.id`, `server.address` = `pg-1`...), never by role,
  and carry the `k8s.*` attributes.
- Top statements: `receiver_creator/postgresql-topquery` does the same for the
  `db.server.top_query` log events, configured as in [slice1](../slice1/README.md).
- Lock and sequence records: `receiver_creator/postgresql-records`
  ([pack](../../packs/postgresql/README.md#lock-records)).
- CloudNativePG's exporter (container port `metrics`, 9187, plain HTTP):
  the same `k8s_observer` starts a `prometheus` receiver per instance pod,
  which keeps `cnpg_collector_*` and `cnpg_last_error`: operator state
  (fencing, switchover required, replica mode, nodes used, diverged replicas) and figures the
  pack does not collect (`pg_wal` directory, archive status, WAL generation,
  large-object pages) and drops the three backup timestamps the exporter marks
  Deprecated and the `min` and `max` values of `cnpg_collector_sync_replicas`
  (deprecated in 1.31.0). The Cluster sets `monitoring.disableDefaultQueries`, so the
  exporter does not run its default queries, which repeat the pack.
  `service.name` is `cnpg-instance-manager`; `k8s_attributes` already names
  the operator pod `cloudnative-pg` after its `app.kubernetes.io/name` label.
- Container logs of CloudNativePG are JSON; the agent parses the line and, for
  `logger=postgres`, turns every field of `record` (`error_severity`,
  `state_code`, `statement`, ...) into a flat attribute, renamed from
  CloudNativePG's column names to the jsonlog ones that pgha has, and the
  record message into the body. The secret cut of the packs follows. Every line of an instance's `postgres`
  container, the instance manager's included (`logger` tells them apart),
  carries the metrics' identity (`service.instance.id` = pod). The
  Collectors' own logs are excluded.
- Role: a CloudNativePG managed role `otel_monitor` (`pg_monitor`,
  `pg_use_reserved_connections`, and `pg_read_all_data` for the sequence
  query, option (a) of `packs/postgresql/monitoring-role.sql`) with a random password in the Secret
  `pg-otel-monitor`, which `up.sh` creates once and copies to `obenhub-otel`.
  The pod address is probably not in the server certificate (unverified; the
  [CloudNativePG 1.30 certificates page](https://cloudnative-pg.io/docs/1.30/certificates)
  does not list the generated names), so `sql_query` uses `sslmode=verify-ca` against the
  cluster CA (ConfigMap `obenhub-pg-ca`, public certificate), the `postgresql`
  receiver has no such mode and uses TLS without verification.
  The CA is copied when `up.sh` runs; after CloudNativePG renews it (90-day validity of generated certificates, renewed
  7 days before expiry, per the same page; the CA's own period and any
  rotation here are unverified), `sql_query` fails until
  `up.sh` runs again.
- Alerts: vmalert loads `packs/collector/rules.yml` and `packs/postgresql/rules.yml` unchanged,
  `packs/cnpg/rules.yml` (`CNPGPrimaryChanged`, unit tests in
  `packs/cnpg/tests/`, `mise run lab:cnpg:rules-test`),
  `packs/k8s/rules.yml` (`KubernetesNodeNotReady`, from the
  `k8s_cluster` receiver's `k8s.node.condition_ready`, and
  `KubernetesContainerRestarting`, from `k8s.container.restarts`; `mise run
  lab:k8s-pack:rules-test`) and
  `mon/vmalert/inventory.yml`, which lists the five Collectors (gateway,
  cluster, one agent per worker named by the node) for `CollectorAbsent`;
  unit tests in `mon/vmalert/tests/collectors.yml` (`mise run
  lab:k8s:rules-test`). There is no PostgreSQL target inventory (which agent
  collects a pod depends on scheduling). `otelcol-cluster` is pinned to the
  control-plane node (`otel/cluster-lab-values.yaml`), so stopping a worker does not
  take the node-condition signal with it.
  Notifications go to VictoriaLogs through the shared Alertmanager config
  (`lab/mon/alertmanager.yml`), as in pgha.

## Fault scenarios

```sh
lab/k8s/scenarios/control.sh             # no fault, CONTROL_SECONDS (default 600); a secret in DDL stays out of the log store
lab/k8s/scenarios/switchover.sh          # planned switchover to a replica
lab/k8s/scenarios/primary-deleted.sh     # kubectl delete pod of the primary
lab/k8s/scenarios/fenced.sh              # fence a replica (cnpg.io/fencedInstances)
lab/k8s/scenarios/replica-cut.sh         # NetworkPolicy cuts a replica from the primary
lab/k8s/scenarios/slot-retaining-wal.sh  # the cut replica's slot retains bounded WAL
lab/k8s/scenarios/worker-stopped.sh      # power cut of the primary's worker node
lab/k8s/scenarios/container-crashloop.sh # a scratch pod whose container exits at once
lab/k8s/scenarios/lock-blocked.sh        # one session blocks another on a scratch table
lab/k8s/scenarios/sequence-near-exhaustion.sh # an identity column at 80 % of int
```

The machinery is `lab/scenarios/lib-core.sh`, shared with slice 1, stage 3 and pgha;
`scenarios/lib.sh` is the adapter (Cluster status instead of Patroni). Each run
appends one line to `results/runs.jsonl`. `mise run lab:k8s:scenarios` runs them
all as a suite, `control` last (see [lab/README.md](../README.md)). A scenario
refuses to start unless the Cluster is healthy (3 ready instances, one primary,
two streaming replicas) and the load
client acknowledges rows.

- Load client: Deployment `obenhub-load` (`load/load.yaml`, applied by
  `up.sh`), the operand image, about five inserts a second through `pg-rw`
  into `app.load_rows` as the `app` role, credentials from CloudNativePG's
  Secret `pg-app`. It logs each acknowledged id to `/work/acked` in its pod;
  the role-changing scenarios fail when one of those rows is not on the new
  primary.
- `switchover`: `kubectl cnpg promote` (the plugin pinned in `mise.k8s.toml`; it
  sets `status.targetPrimary` on the Cluster, per its source at v1.31.0, see
  `promote_to` in `scenarios/lib.sh`).
- Shutdown time: `smartShutdownTimeout` defaults to 0 from CloudNativePG
  1.31.0 (the operator source at v1.31.0). The Cluster created under 1.30
  keeps its stored 180 across the in-place upgrade, so a primary restart there waits
  up to 180 s for the load client's connection (194.6 s without writes in
  the in-place upgrade of 2026-12-11, cause inferred, not isolated). No
  scenario reads the value; `switchover` and `primary-deleted` run on
  whichever the Cluster holds, so their timings on a rebuilt Cluster (0,
  fast shutdown at once) and on an upgraded one (180) are not comparable.
- `fenced`: the annotation `cnpg.io/fencedInstances` set directly on the
  Cluster. The fenced pod's exporter keeps serving
  `cnpg_collector_fencing_on`, which `CNPGInstanceFenced` reads; its pack
  series stop.
- `replica-cut`, `slot-retaining-wal`: a NetworkPolicy on the primary admits
  every source except the replica's pod IP (kindnet enforces it, probed
  2026-11-11), then the replica's walsender is terminated, because a policy
  does not end an established connection. `slot-retaining-wal` then writes a
  scratch table until the replica's slot retains 640 MiB. The Cluster sets
  `max_slot_wal_keep_size: 1GB` as the guard (it was unlimited; local-path does not
  enforce the volume size, per the comment in `cnpg/cluster.yaml`); the alert threshold is 512 MiB.
- `worker-stopped`: `docker kill` of the kind node that runs the
  primary (a worker free of the operator and the load client; a preparatory
  switchover if needed), held until `CollectorAbsent` for that node's agent
  fires (about 4 minutes down, below the pods' 300 s not-ready toleration), then
  `docker start`. Expects `CNPGPrimaryChanged`, `KubernetesNodeNotReady` and
  `CollectorAbsent`; the power cut is asynchronous-replication territory, so
  lost acknowledged rows are recorded (`writer_missing`) and fail the run only
  when one was acknowledged more than 10 s before the kill.
- `container-crashloop`: a pod of its own in the namespace `obenhub-scenario`
  whose container exits with code 1 at once (pinned to the first worker, image `kindest/local-path-helper` read from
  that node's image store, never pulled);
  expects `KubernetesContainerRestarting` for it, then deletes the
  namespace. The PostgreSQL pods are not touched.
- Both role changes expect `CNPGPrimaryChanged` and record old and new
  primary, timelines, the longest gap between acknowledged writes, the
  acknowledged rows (from 60 s before the fault) kept and lost, and the
  Kubernetes events of the window under `extra`.
- Client write accounting (F9): the load client also logs every attempt,
  failed ones included, to `/work/attempts` ("start end id ok|err"). The role
  changes record under `extra.client_writes`: attempts, acknowledged and
  failed writes from 60 s before the fault; `committed_unacknowledged`, the
  failed attempts since the fault whose id is in `load_rows` on the new
  primary (read once the Cluster is healthy; recorded, never a failure); the
  outage measured two ways, `outage_seconds_gap` (longest gap between
  acknowledged writes) and `outage_seconds_errors` (start of the first failed
  attempt to the end of the first later success), with `outage_episodes` and
  `outage_seconds_errors_longest_episode` (the same measure for each run of
  failed attempts, the longest one; equal to `outage_seconds_errors` with one
  episode); and
  `promoted_at`, `accepting_connections_at` (the new primary's PostgreSQL log
  in VictoriaLogs) and `first_client_commit_at`, null when no instance was
  promoted (the last one also when no outage was seen: longest gap within one
  sampling interval). The run fails when the longest gap and the longest episode differ by
  more than `sampling_interval_seconds` (the writer's constant, `OBENHUB_SAMPLING_INTERVAL`
  in `load/load.yaml`, recorded next to the measured spacing of acknowledged
  writes before the fault: median 0.29 s, p95 0.31 to 0.33 s, longest 0.74 s in
  the three trials of 2026-12-17), and fails closed on an unreadable or empty
  log and on a load client that went silent.
  No client error after the fault is recorded as `outage_seconds_errors`
  null. The kind nodes and the load client share the box's clock
  (`clock_note`). The analysis is `lab/scenarios/write-accounting.py`, shared
  with pgha and unit-tested; the method (outage as the client sees it, two
  ways) is from github.com/Sajish85/client-observed-write-unavailability (MIT,
  paper and CSVs only; nothing is copied). `slot-retaining-wal` is not a role
  change and records none of this.

All versions are pinned in `versions.sh`, with the source of each. The kind
and Cluster manifests hold a `${...}` placeholder that `up.sh` fills from it.
The cluster name is `KIND_CLUSTER` in `versions.sh`; every kubectl call uses
the context `kind-<name>`.

## Behaviour worth knowing

Observed on 2026-11-10 while building the lab (versions in `versions.sh`; the
scenario runs are in `results/runs.jsonl`):

- `up.sh` is idempotent: a second run changes nothing.
- Kubernetes events arrive as log records, but the `k8sobjects` receiver in
  `watch` mode emitted none for events that happened before it started. The
  event body is a map without a message field, so VictoriaLogs shows its
  `_msg` placeholder; the text is in `object.note`.
- On a fresh backend `CollectorAbsent` fires for the Collectors that are not
  installed yet and clears once they push.
- The Cluster keeps `monitoring.disableDefaultQueries: true` from creation; the
  exporter then serves no `cnpg_pg_*`, `cnpg_cache_*` or `go_*` series, only
  `cnpg_collector_*`, `cnpg_last_error` and the receiver's own `up` and
  `scrape_*`.

Not checked: a run on a cluster other than this one, and recovery after a
restart of the gateway container while the Collectors are running.

[kind-ki]: https://kind.sigs.k8s.io/docs/user/known-issues/#pod-errors-due-to-too-many-open-files
