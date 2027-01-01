# CloudNativePG pack

`rules.yml` and `tests/` are the alerts; `dashboards/cnpg.json` is the dashboard, mounted by k8s.

## Collection interval

`CNPGPrimaryChanged` reads `postgresql.recovery.active`, which the labs
collect every 15 s: its `[1m]` window holds four collections and the `[3m]`
window twelve, at least two as the rule requires. At 60 s the `[1m]` window
holds one; the interval check is `PostgresCollectionIntervalTooLong`
(`packs/postgresql`), which reads its heartbeat from the same queries file.

## What CloudNativePG 1.31 adds

Read at tag v1.31.0 (2026-12-10) of cloudnative-pg/cloudnative-pg, with the [1.31 release notes](https://cloudnative-pg.io/docs/1.31/release_notes/v1.31/). The lab runs 1.31.0 (`lab/k8s/versions.sh`).

- Diverged replicas. `cnpg_collector_replicas_diverged` is the number of entries in `status.divergedInstances` of the Cluster (`pkg/management/postgres/webserver/metricserver/pg_collector.go`, `collectReplicasDiverged`): replicas whose WAL went past the point where the current primary's timeline forked away. The operator records one when an instance reports it, fences the instance, drops its replication slot, and once the entry is parked at containment removes it only when the instance's data volume was replaced (`kubectl cnpg destroy CLUSTER INSTANCE`) or removed; an entry not yet parked also goes when the instance reports no divergence or becomes primary (`internal/controller/diverged_replicas.go`); replica clusters report none. The dashboard has a panel for it and `CNPGReplicasDiverged` alerts when the cluster-wide count stays above 0 for a minute, reading the instances that are not fenced because a fenced instance keeps its last value. No lab scenario produces a diverged replica, so the alert is covered by the unit tests in `tests/cnpg.yml` only, not by a scenario run; the metric exists from 1.31.
- Synchronous replicas. The `min` and `max` values of `cnpg_collector_sync_replicas` are deprecated (removal in 1.33.0, release notes). The Collector fragment drops them and the dashboard panel shows `observed` against `expected`. From 1.31 `observed` counts the standbys attached to the primary in the `sync` or `quorum` state (`synchronousStandbysQuery` in `pg_collector.go`), so with quorum replication it can exceed `expected`: compare with `observed < expected`, never `!=`. The lab does not configure synchronous replication, so both are 0 there.
- Events. Three new reasons on the Cluster, as Kubernetes events: `ReplicaDiverged` (Warning, operator: when a divergence is first reported and when the instance is fenced; `diverged_replicas.go`), `FailoverCancelled` (Normal, operator: a pending failover is canceled because no instance is ready and the current primary's Pod exists; `internal/controller/cluster_status.go`, `resetUnavailableTargetPrimary`) and `PromotionHeldBack` (Warning, instance manager: a switchover's candidate is held back until it has the data the previous primary published in the `cnpg.io/position` annotation of the Lease; the message names the options; `internal/management/controller/promotion_gate_reconcile.go`). In the k8s lab events reach VictoriaLogs through the `kubernetesEvents` preset of the cluster Collector (`k8sobjects` receiver) with the fields `object.reason`, `object.type`, `object.regarding.kind`, `object.regarding.name`, `object.regarding.namespace`, and the text in `object.note` (`event_reasons` in `lab/k8s/scenarios/lib.sh`). No log rule reads Kubernetes events (the log rules of `packs/*/log-rules.yml` read PostgreSQL, kernel and Oracle logs), so there is no log alert for these reasons: a rule over events would be a new mechanism. `ReplicaDiverged` is covered by the metric alert. None of the three reasons appeared in the `switchover` and `primary-deleted` runs on 1.31.0 (2026-12-11; the Cluster's events in those windows were `FailingOver` and `FailoverTarget` for `primary-deleted` and none for `switchover`), so their arrival in VictoriaLogs is by the path above, not seen for these three. To look at all three:

```logsql
object.reason:in(ReplicaDiverged, FailoverCancelled, PromotionHeldBack) object.regarding.namespace:=<namespace> | fields _time, object.reason, object.type, object.regarding.name, object.note
```

- Logs over OTLP. From 1.31 the operator, the instance manager and the PgBouncer instance manager can send their logs to a Collector over OTLP (gRPC or HTTP), enabled by the standard `OTEL_EXPORTER_OTLP_*` variables read from the operator Deployment, the `env` and `envFrom` of a Cluster, or the Pod template of a Pooler; metrics stay Prometheus only (release notes; `docs/src/logging.md` at v1.31.0, "Exporting Logs via OpenTelemetry"). The records are the ones written to standard output, exported in the background in batches: records that do not fit in the queue are dropped when the Collector is unreachable or slow, and the standard output still has them; a process waits up to five seconds for the queue at exit, except an instance manager that fences itself because the primary Lease is about to expire, which exits at once and does not export its queue. The lab keeps collecting the container logs under `/var/log/pods` with `file_log` (the `logsCollection` preset with `storeCheckpoints` on the agent, `lab/k8s/otel/agent-lab-values.yaml`; the fragment's `file_log/obenhub-cnpg` here): it reads the whole stream with offsets that survive a Collector restart, and it does not depend on the lab Collector being reachable from the instance at the moment of a failover, which is when the logs matter. The OTLP path would need the variables in the Cluster spec (a rolling update, per the same page) and, per that page, an `https` endpoint with the Collector's CA; the lab's gateway is plain HTTP on the kind bridge. Not measured: the volume or delay of either path, and how the structured `record` attribute of the OTLP export would pass through the fragment's `transform/obenhub-cnpg`.
- `CONNECT` on new databases. A new initdb cluster revokes `CONNECT` from `PUBLIC` on `postgres`, `template1` and the application database; `cnpg_metrics_exporter`, the owner and superusers keep it, and existing databases are never changed (release notes, "Important changes"; `pkg/management/postgres/initdb.go`, `restrictInitialDatabases`). The monitoring role of this pack (`packs/postgresql/monitoring-role.sql`) connects to `postgres` and the application database, so a new cluster needs a grant to it. Declaratively, in the Cluster: `bootstrap.initdb.postInitSQL` and `postInitApplicationSQL`, which run after the revoke, with `GRANT CONNECT ON DATABASE ... TO pg_monitor` (the roles of the lab are created later, `pg_monitor` exists); see `lab/k8s/cnpg/cluster.yaml`.

## Log records

CloudNativePG reads the server's csvlog and names the fields after its columns; `transform/obenhub-cnpg` renames them to
PostgreSQL's jsonlog names, so one name serves rules, dashboards and the diagnosis event. Breaking for a reader of the
old names (records stored before the change keep them):

| Old | New | Old | New |
| --- | --- | --- | --- |
| `log_time` | `timestamp` | `virtual_transaction_id` | `vxid` |
| `user_name` | `user` | `transaction_id` | `txid` |
| `database_name` | `dbname` | `sql_state_code` | `state_code` |
| `process_id` | `pid` | `query` | `statement` |
| `session_line_num` | `line_num` | `query_pos` | `cursor_position` |
| `command_tag` | `ps` | `internal_query_pos` | `internal_position` |
| `session_start_time` | `session_start` | `message` (attribute) | dropped: the body holds it |

`transform/obenhub-cnpg-cut-secrets` then cuts secrets as the
[postgresql pack](../postgresql/README.md#ddl-log-optional) does; its comment says what is added for CloudNativePG's
records. A record longer than `max_log_size` (102400 bytes of the JSON line, `otelcol.yaml`) is split, does not parse
and arrives as `unparsed log line ***[cut]` without severity or SQLSTATE, so log rules do not see it. A Job pod of the operator (`initdb`, `join`) is cut the same way where it is collected, but an unparsed line of
it is not replaced whole. CloudNativePG 1.31.0 writes no cleartext password into DDL: `ALTER ROLE ... PASSWORD` for
the superuser and the application owner, and `CREATE`/`ALTER ROLE` of a managed role with a password, run with
statement logging off and a SCRAM hash in place of the password (`ExecWithSuppressedLogging` and
`EnsureEncryptedPassword`, `pkg/management/postgres/utils/roles.go` and `password.go`;
`executeRoleStatement`, `internal/management/controller/roles/postgres.go`; a Secret annotated for passthrough is
sent verbatim, with logging off all the same).

## Collector fragment

`otelcol.yaml` is the Collector fragment of this pack: receivers, processors and the pipelines named `*/obenhub-cnpg*`, exporting to `otlp_http/obenhub`. It needs the base in [`../otelcol-base-k8s.yaml`](../otelcol-base-k8s.yaml) (exporter and extensions) and the files of this pack at `/etc/otelcol-contrib/packs/cnpg/`. The lab Collector configurations stay hand-written. `mise run lint:otelcol` validates the fragment with its base (it does not start the Collector: the pod observer and the kubelet need a cluster), and fails when a lab block differs from it, except in hosts, ports, endpoints, targets, usernames and TLS settings, identity values, and the entries of `ALLOW` in `scripts/check-otelcol-fragments.py`, each with a reason; a lab credential must stay an `${env:...}` reference ([ADR 0005](../../docs/adr/0005-lab-collection-topology-and-packs.md) decision 3).

Run it in a DaemonSet; the pod observer of the k8s base needs get, list and watch on pods. The pods of one CloudNativePG Cluster are selected by name (`<cluster>-<n>`) in one namespace.

Variables:

| Variable | Meaning | Example |
| --- | --- | --- |
| `K8S_NODE_NAME` | name of the node the pod runs on (downward API spec.nodeName); filters k8s_attributes and, in the k8s base, the pod observer |  |
| `OBENHUB_CLUSTER_NAME` | obenhub.cluster.name, unique within the backend (ADR 0006 decision 7) | `pgha` |
| `OBENHUB_CNPG_CLUSTER` | name of the CloudNativePG Cluster (label cnpg.io/cluster) | `pg` |
| `OBENHUB_CNPG_NAMESPACE` | namespace of the CloudNativePG Cluster | `obenhub` |
| `OBENHUB_PG_CA_FILE` | CA file that verifies the server certificate | `/etc/otelcol-contrib/tls/ca.crt` |
| `OBENHUB_PG_DATABASES` | databases the receiver connects to, a YAML list | `[postgres, app]` |
| `OBENHUB_PG_PASSWORD` | its password; from a secret store, never a file in a repository |  |
| `OBENHUB_PG_QUERY_FILE` | the fast tier's file of the PostgreSQL pack, unset means `queries.yaml`, empty stops the Collector at start; `queries-pg15.yaml` or `queries-pg16.yaml` on those majors | `queries-pg16.yaml` |
| `OBENHUB_PG_SLOW_DATABASE` | the one database the slow tier of the PostgreSQL pack reads | `app` |
| `OBENHUB_PG_USER` | monitoring role (packs/postgresql/monitoring-role.sql) | `otel_monitor` |
| `OBENHUB_SERVICE_NAMESPACE` | service.namespace of every series | `obenhub-lab` |
