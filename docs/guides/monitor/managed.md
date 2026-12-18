# A managed service

PostgreSQL run by a cloud provider: you get a connection string and an
administrator role, but no shell on the database host. The Collector therefore
runs on a machine of yours that can reach the database over the network (in
the test: a container on the backend machine) and sends to the backend of
[the guide's index](index.md). Do step 1 there first and read "What changes on
the database"; step 2 (the role) is replaced by the provider sections below.
This page is written from
[`deploy/test/managed-test.sh`](https://github.com/msavdert/obenhub/blob/main/deploy/test/managed-test.sh),
which runs it against two free services; where the test differs from what you
would run, the text says so.

Two signals of the other pages are absent here by construction:

- No host metrics: the host pack would measure the Collector's machine, not
  the database host, so the test does not load it.
- No PostgreSQL logs: the provider keeps the server log; exporting it
  (provider log streams or integrations) is out of scope, so
  `OBENHUB_PG_LOG_GLOB` matches nothing.

## What the test proves, and what it does not

The test runs the backend and the Collector 0.165.0 on one machine and the
database at the provider, with `sslmode=verify-full` against the provider's
CA: a Supabase project on the free plan in `us-east-2` (PostgreSQL 17.12)
through the Supavisor session pooler, and an Aiven service on plan
`free-1-1gb` in `do-sfo` (PostgreSQL 18.7) over its direct connection. It
waits the settle of the [index](index.md#4-what-you-should-see) and then
asserts the heartbeat, that nothing but `Watchdog` fires or is pending, the
dead-man cadence and the panels of the PostgreSQL dashboard, with the panels
that cannot have data on that provider accepted empty for the cause the table
below names.

Evidence: both providers passed on commit `76dd85f` on 2026-11-28
(`deploy/results/runs.jsonl`): Supabase in 1154 s with 25 panels with data,
3 accepted empty, no Collector error and 52 `postgresql.` metric names;
Aiven in 1155 s with 20 panels with data, 4 accepted empty, 69 Collector
errors (all `pg_ls_archive_statusdir`, 42501) and 37 names. Each run appends a line with
`"test": "managed-test"` and `"provider"` to `deploy/results/runs.jsonl`; the
fields to read are `pass`, `duration_seconds`, `settle_seconds`,
`pg_version`, `panels_ok`, `panels_empty_accepted` with
`panels_empty_titles`, and under `target` the `role.predefined_roles_held`,
`pg_stat_statements`, `replication_slots`, `collector_log_error_lines`,
`collector_errors`, `metric_names_received` and
`query_metrics_not_received`.

It does not exercise: a paid plan, another provider, a Collector on another
machine than the backend, the Supabase direct connection (this machine has no
IPv6; the test uses the pooler), Supabase's transaction pooler (port 6543),
read replicas, or any pack but collector and postgresql.

## The free tiers

Read on 2026-11-28 in the providers' docs and not measured unless the text
says so; whether the Collector's queries count as activity is not known:

- Supabase: a Free plan project "is considered inactive if it does not receive
  sufficient user database activity over the past week" and is then paused
  ([free-project-pausing](https://supabase.com/docs/guides/platform/free-project-pausing)).
  The test refuses a project that is not `ACTIVE_HEALTHY`; restoring it is up
  to you.
- Aiven: the provider may "power off free services with no continuative
  activity on the service"; a free service has `max_connections` 20 and no
  connection pooling
  ([pg-free-tier](https://aiven.io/docs/products/postgresql/concepts/pg-free-tier)).
  The test measured `max_connections` 20 with 3 reserved for superusers. From
  its configuration the Collector of this page opens at most 3 connections
  for the query list and 1 for the slow tier (`max_open_conn` in
  `packs/postgresql/otelcol.yaml`), plus the receiver's; the total was not
  measured.

## 1. TLS to the database

The Collector verifies the server's certificate and host name
(`sslmode=verify-full`), so it needs the provider's CA as a file:

- Supabase: the root CA the dashboard offers as `prod-ca-2021.crt`. The test
  downloads it from
  `https://supabase-downloads.s3-ap-southeast-1.amazonaws.com/prod/ssl/prod-ca-2021.crt`
  and refuses it unless its SHA-256 fingerprint is
  `80:70:25:AD:...:72:E6:CA:FA` (the full value is in the script); on
  2026-11-28 the same certificate was the root of the chain the pooler served,
  and its certificate names `*.pooler.supabase.com`. That download URL is not
  in the provider's docs page
  ([ssl-enforcement](https://supabase.com/docs/guides/platform/ssl-enforcement),
  which points at the dashboard); treat it as an assumption.
- Aiven: the project CA, from the console or the API
  (`GET https://api.aiven.io/v1/project/<project>/kms/ca`, field
  `certificate`). The service's certificate names its host.

`verify-full` passed on both with these files (`openssl s_client -starttls
postgres -verify_hostname`, and the Collector in the test). The postgresql
receiver turns `insecure: false` and `insecure_skip_verify: false` into
`sslmode=verify-full` with the CA as `sslrootcert` (contrib v0.165.0,
`receiver/postgresqlreceiver/client.go` lines 475-489); the query lists take
`OBENHUB_PG_SSLMODE` and `OBENHUB_PG_CA_FILE` directly.

## 2. The monitoring role

The statements that set the password are visible to the provider: Supabase
has `log_statement = ddl` (measured) and `pg_stat_statements` tracks utility
statements, and a role on a managed service cannot turn either off for its
session. So the test never sends the password: it computes a SCRAM-SHA-256
verifier from it and passes the verifier as `mon_pw`; PostgreSQL stores a
verifier given to `ALTER ROLE ... PASSWORD` as it is (PostgreSQL 18 docs,
[sql-createrole](https://www.postgresql.org/docs/18/sql-createrole.html),
"If the presented password string is already in MD5-encrypted or
SCRAM-encrypted format, then it is stored as-is"). The verifier is computed by
the Python snippet `scram_py` in the test (RFC 5802 and RFC 7677: PBKDF2 with
4096 iterations and a random 16-byte salt); `psql`'s `\password` does the same
interactively.

### Supabase

The role `postgres` holds the ADMIN option on `pg_monitor` (measured), so
`packs/postgresql/monitoring-role.sql` runs as in step 2 of the index. It
does not hold ADMIN on `pg_use_reserved_connections`, so the script skips that
grant there (lines 18-28; `reserved_connections` is 0 on the project anyway,
measured). `postgres` may grant `pg_read_all_data` (measured 2026-11-28), so
option (a) for the sequence query (step 2 of the index) works there. Two Supabase specifics:

- Connect through the Supavisor session pooler: host from the project's
  connection settings (`GET /v1/projects/<ref>/config/database/pooler`,
  field `db_host`), port 5432 (the API reports the transaction-mode port,
  6543). The user is `<role>.<project ref>`: `postgres.<ref>` for the
  administrator and `otel_monitor.<ref>` for the Collector (measured; a bare
  `otel_monitor` is refused with `ENOIDENTIFIER`).
- `pg_stat_statements` lives in schema `extensions`. `postgres` has USAGE on
  that schema and has it on its `search_path` by a role setting; a new role
  has neither (measured). Without the two statements below the statement
  query fails with `relation "pg_stat_statements" does not exist` (42P01);
  with the `search_path` alone it still failed the same way (both measured in
  runs of the test).

```sh
export OTEL_MONITOR_PASSWORD="<the SCRAM verifier of the password>"
export PGPASSWORD="<password of postgres>"
conn="host=<pooler host> port=5432 dbname=postgres user=postgres.<ref> sslmode=verify-full sslrootcert=prod-ca-2021.crt"
psql "$conn" -X -v ON_ERROR_STOP=1 -q -c '\getenv mon_pw OTEL_MONITOR_PASSWORD' \
  -f packs/postgresql/monitoring-role.sql
psql "$conn" -X -v ON_ERROR_STOP=1 -q -c 'GRANT USAGE ON SCHEMA extensions TO otel_monitor' \
  -c 'ALTER ROLE otel_monitor SET search_path = "$user", public, extensions'
```

### Aiven

The administrator `avnadmin` has `CREATEROLE` but no ADMIN option on
`pg_monitor`, `pg_read_all_settings` or `pg_stat_scan_tables`; it may grant
`pg_read_all_stats` only (measured). `monitoring-role.sql` stops at `GRANT
pg_monitor` there, so the test runs
`packs/postgresql/monitoring-role-limited.sql`, which grants each member of
`pg_monitor` that the caller may grant and prints what the role holds.
`avnadmin` cannot grant `pg_read_all_data` either (measured 2026-11-28), so
option (a) for the sequence query (step 2 of the index) is not available.
Option (b), `packs/postgresql/monitoring-role-sequences.sql`, is expected to
work for the sequences `avnadmin` owns, which includes those it creates; it
was not run on Aiven. Two
Aiven specifics:

- The service has no database `postgres` (measured: `defaultdb`, `_aiven`,
  the templates). The receiver's cluster-wide queries and the pack's query
  list both connect to `postgres`, so the test adds an overlay,
  `managed-overlay.yaml`, that points them at `defaultdb` (`connect_database`
  of the receiver, contrib v0.165.0, `receiver/postgresqlreceiver/config.go`
  line 66; section 4 loads it):

  ```yaml
  receivers:
    postgresql/obenhub-postgresql:
      connect_database: defaultdb
    sql_query/obenhub-postgresql:
      database: defaultdb
  ```

- The password the API returns for `avnadmin` was not the one the server
  accepted (measured before the test was written), so the test sets a new one
  with the API's `reset-credentials` operation on every run. That breaks
  every other client of `avnadmin`; the test accepts only a service on a free
  plan for that reason.

```sh
export OTEL_MONITOR_PASSWORD="<the SCRAM verifier of the password>"
export PGPASSWORD="<password of avnadmin>"
psql "host=<service host> port=<port> dbname=defaultdb user=avnadmin sslmode=verify-full sslrootcert=ca.pem" \
  -X -v ON_ERROR_STOP=1 -q -c '\getenv mon_pw OTEL_MONITOR_PASSWORD' \
  -f packs/postgresql/monitoring-role-limited.sql
```

## 3. `pg_stat_statements`

Optional, as on the other pages. Both providers preload the library
(Supabase: `shared_preload_libraries` lists it, measured; Aiven: the setting
cannot be read without `pg_read_all_settings`, but the view answered after
`CREATE EXTENSION`, so it is loaded; measured with `psql` as `otel_monitor`). Supabase has the extension installed;
on Aiven the test runs `CREATE EXTENSION pg_stat_statements` in `defaultdb`
and drops it on exit. The pack's statement query reads
`shared_preload_libraries` first, which needs `pg_read_all_settings`
(`packs/postgresql/queries.yaml`, the guard of the statement query), so on
Aiven the statement metrics stay absent even with the extension: the guard
returns no rows, without an error.

## 4. The Collector

The Collector runs the configuration of the [container page](container.md)
without the host pack and its overlay: `packs/otelcol-base.yaml`, the
collector and postgresql fragments and `deploy/collector/otelcol-tls.yaml`,
plus the Aiven overlay above. The test passes the variables of
[the VM page's table](vm.md#4-the-environment-file) as `docker run -e NAME`
with the values exported in its own process, not as an env file, so the
password is in no file (`docker inspect` still shows it to anyone who can use
Docker on that machine):

```sh
export OBENHUB_GATEWAY_ENDPOINT=https://gateway:4318 OBENHUB_TLS_DIR=/etc/otelcol-contrib/tls \
  OBENHUB_STORAGE_DIR=/var/lib/otelcol-contrib/obenhub OBENHUB_SERVICE_NAMESPACE=obenhub \
  OBENHUB_COLLECTOR_INSTANCE_ID=otelcol-host-1 OBENHUB_CLUSTER_NAME=main OBENHUB_PG_INSTANCE_ID=pg-1 \
  OBENHUB_PG_HOST=<host> OBENHUB_PG_PORT=<port> OBENHUB_PG_USER=<otel_monitor or otel_monitor.ref> \
  OBENHUB_PG_DATABASES='[postgres]' OBENHUB_PG_SLOW_DATABASE=postgres \
  OBENHUB_PG_QUERY_FILE=queries.yaml \
  OBENHUB_PG_SSLMODE=verify-full OBENHUB_PG_TLS_INSECURE=false \
  OBENHUB_PG_CA_FILE=/etc/otelcol-contrib/tls/pg-ca.crt OBENHUB_PG_LOG_GLOB='/nonexistent/postgresql-*.json'
export OBENHUB_PG_PASSWORD="<the password, not the verifier>"
```

`OBENHUB_PG_QUERY_FILE` is `queries.yaml` for PostgreSQL 17 and later. A managed
service on 15 or 16 (common) needs `queries-pg15.yaml` or `queries-pg16.yaml`,
or two queries fail with an SQL error on every scrape
(why: `packs/postgresql/README.md`, "PostgreSQL version").

On Aiven the two database variables are `[defaultdb]` and `defaultdb`.
`$oc` holds the files as on the container page, with the provider's CA as
`tls/pg-ca.crt`. On Aiven it also holds the overlay of the section "Aiven"
above as `$oc/managed-overlay.yaml` (the test writes it with `printf` under
"the Collector on this machine"), loaded last. The container joins the
backend's network so that `gateway` resolves:

```sh
envs=()
for v in OBENHUB_GATEWAY_ENDPOINT OBENHUB_STORAGE_DIR OBENHUB_TLS_DIR OBENHUB_SERVICE_NAMESPACE \
  OBENHUB_COLLECTOR_INSTANCE_ID OBENHUB_CLUSTER_NAME OBENHUB_PG_HOST OBENHUB_PG_PORT OBENHUB_PG_INSTANCE_ID \
  OBENHUB_PG_USER OBENHUB_PG_PASSWORD OBENHUB_PG_DATABASES OBENHUB_PG_SLOW_DATABASE OBENHUB_PG_QUERY_FILE OBENHUB_PG_SSLMODE \
  OBENHUB_PG_TLS_INSECURE OBENHUB_PG_CA_FILE OBENHUB_PG_LOG_GLOB; do
  envs+=(-e "$v")
done
overlay=()   # on Aiven: overlay=(--config=/etc/otelcol-contrib/managed-overlay.yaml)
docker run -d --name otelcol --network obenhub_mon --user "$(id -u):$(id -g)" "${envs[@]}" \
  --tmpfs /var/lib/otelcol-contrib:mode=1777 -v "$oc:/etc/otelcol-contrib:ro" "$OTELCOL_IMAGE" \
  --config=/etc/otelcol-contrib/packs/otelcol-base.yaml \
  --config=/etc/otelcol-contrib/packs/collector/otelcol.yaml \
  --config=/etc/otelcol-contrib/packs/postgresql/otelcol.yaml \
  --config=/etc/otelcol-contrib/otelcol-tls.yaml "${overlay[@]}"
unset OBENHUB_PG_PASSWORD
```

The inventory of `deploy/compose/inventory.yml` is used as it is
(`otelcol-host-1` collecting `pg-1` of `main`); name your instance there and
in the variables. Then see [what you should see](index.md#4-what-you-should-see),
with only the PostgreSQL dashboard.

## What works and what does not

Built from runs of the test on 2026-11-28: which panels of
`scripts/check-panels.sh` had data, the Collector's error lines and the
metric names of `queries.yaml` and `queries-slow.yaml` that reached
VictoriaMetrics. The causes come from direct `psql` checks as the provider's
administrator and as `otel_monitor` (privileges, settings, the
`pg_stat_statements` read) and from the error lines in the Collector's log
of those runs (the SQLSTATEs quoted).

Supabase (`otel_monitor` holds `pg_monitor`):

| Signal | Works | Cause, measured |
| --- | --- | --- |
| Heartbeat, connections vs capacity, snapshot and xmin age, idle in transaction, locks, wait events, transaction-id age, autovacuum (slow tier) | Yes | Panels had data |
| Receiver metrics: commits and rollbacks, deadlocks, checkpoints | Yes | Panels had data |
| WAL archiving | Yes | `pg_monitor` may run `pg_ls_archive_statusdir()`; `archive_mode` is on |
| Statements (`pg_stat_statements`) | Yes, after USAGE on schema `extensions` and the `search_path` of step 2 | Without them 42P01 (section "Supabase") |
| Replication slots, logical replication | No data | The project has no slot and no subscription |
| Reserved connection slots for monitoring | No | `postgres` has no ADMIN option on `pg_use_reserved_connections`; `reserved_connections` is 0 |
| Server log, host metrics | No | Not reachable on a managed service (top of the page) |

Aiven (`otel_monitor` holds `pg_read_all_stats` only):

| Signal | Works | Cause, measured |
| --- | --- | --- |
| Heartbeat, connections vs capacity, snapshot and xmin age, idle in transaction, locks, wait events, transaction-id age, autovacuum (slow tier) | Yes | Panels had data |
| Receiver metrics: commits and rollbacks, deadlocks, checkpoints | Yes, with the overlay's `connect_database` | Without it every cluster-wide query failed with `database "postgres" does not exist` (3D000) and the three panels were empty (debug run) |
| WAL archiving | No | The archiver query calls `pg_ls_archive_statusdir()`: `permission denied for function pg_ls_archive_statusdir` (42501), every scrape. The whole query fails, so the archived and failed counters are lost with it |
| Statements (`pg_stat_statements`) | No | The extension is loaded and readable by `otel_monitor`, but the pack's guard needs `pg_read_all_settings` to read `shared_preload_libraries`, so the query returns no rows |
| Replication slots, logical replication | No data | The service has no slot and no subscription |
| Reserved connection slots for monitoring | No | Not grantable by `avnadmin`; `reserved_connections` is 0 |
| Server log, host metrics | No | Not reachable on a managed service (top of the page) |

How many metric names arrived for `pg-1` (every name starting with
`postgresql.`, from the upstream receiver and from the pack's query lists
together) is `target.metric_names_received` of each evidence line; the names
of `queries.yaml` and `queries-slow.yaml` that did not arrive are
`target.query_metrics_not_received`.

## Run the test yourself

```sh
mise run --skip-tools deploy:managed-test -- supabase
mise run --skip-tools deploy:managed-test -- aiven
```

The header of `deploy/test/managed-test.sh` lists what it needs (Docker,
`jq`, `curl`, `openssl`, `psql`, `python3` and the 1Password CLI with the
`op://` references of the credentials), what it refuses before changing
anything, and what it removes on exit: its containers, the role
`otel_monitor`, the extension when it created it, and the backend. Each run
takes about 20 minutes and appends a line with `"test": "managed-test"`, the
provider and the server version to `deploy/results/runs.jsonl`.
