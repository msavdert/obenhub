# Monitor what you already run

How to watch a PostgreSQL you already run with the `deploy/` files of obenhub,
without the lab. One backend (`deploy/compose`: VictoriaMetrics, VictoriaLogs,
vmalert, Alertmanager, Grafana and a mutual-TLS gateway Collector, in Docker
Compose) receives from a Collector next to each database. This page holds what
every target kind shares: the backend, the monitoring role, the changes the
database needs and how to see that it works. Then one page per kind of target:

- [A database on a VM or bare metal](vm.md): the Collector as a host binary
  under systemd, and what `mise run deploy:vm-test` proves.
- [A PostgreSQL container](container.md): the Collector as a container, and
  what `mise run deploy:install-test` proves.
- [PostgreSQL on Kubernetes](kubernetes.md): a StatefulSet with the stock image
  or a CloudNativePG Cluster, the Collector as two Helm releases, and what
  `mise run deploy:k8s-test` proves.
- [A managed service](managed.md): PostgreSQL run by a cloud provider
  (Supabase and Aiven free tiers), the Collector as a container on a machine
  with network reach, and what `mise run deploy:managed-test` proves.
- [An Oracle database](oracle.md): the monitoring users, the Collector with the
  Oracle packs as a container, and what `mise run deploy:oracle-test` proves.
  Step 2 below is PostgreSQL's; that page has its own.

The guide follows what its tests do: the container page what
[`deploy/test/install-test.sh`](https://github.com/msavdert/obenhub/blob/main/deploy/test/install-test.sh)
runs, the VM page what
[`deploy/test/vm-test.sh`](https://github.com/msavdert/obenhub/blob/main/deploy/test/vm-test.sh)
runs, the Kubernetes page what
[`deploy/test/k8s-test.sh`](https://github.com/msavdert/obenhub/blob/main/deploy/test/k8s-test.sh)
runs, the managed-service page what
[`deploy/test/managed-test.sh`](https://github.com/msavdert/obenhub/blob/main/deploy/test/managed-test.sh)
runs, the Oracle page what
[`deploy/test/oracle-test.sh`](https://github.com/msavdert/obenhub/blob/main/deploy/test/oracle-test.sh)
runs. Each step names the evidence for it; where it goes beyond the tests, the
step says so. The reference for every file is
[`deploy/README.md`](https://github.com/msavdert/obenhub/blob/main/deploy/README.md).
To see an alert fire first, do the [quick start](../quick-start.md).

Terms used below. A pack is a directory `packs/<component>/` with the
Collector configuration, queries, alert rules and dashboard for one component
(PostgreSQL, the host, PgBouncer, ...). The slow tier is the PostgreSQL pack's
second query list, read every 5 minutes from one database, for queries whose
cost grows with the number of tables. `Watchdog` is an alert that always fires,
and the dead-man receiver (`deadman`) is where Alertmanager sends it: if it
stops arriving, the alerting chain is broken. The inventory
(`deploy/compose/inventory.yml`) lists the Collectors and databases the alerts
expect to see, so that one which stops reporting raises an alert.

## What you need

- A backend machine with Docker and the Compose plugin ([quick start, step
  1](../quick-start.md#1-docker-engine-with-the-compose-plugin)), bash 4 or later,
  OpenSSL 1.1.1 or later (not LibreSSL: `tls.sh` uses `-addext`), `curl`, `jq`
  and a checkout of the repository, because Compose mounts `packs/` and
  `lab/mon/grafana/provisioning` from it:
  `git clone https://github.com/msavdert/obenhub`. On Debian or Ubuntu,
  `sudo apt-get install -y git curl jq openssl` installs the tools.
- A PostgreSQL server and a superuser connection to it (`psql`), and a host that
  can reach the server, running the Collector. In the container test the host and
  the backend are one machine and the server is a container. In the VM test the
  database and the Collector are on a second machine, which reaches the backend
  over the network; a server on a third machine than the Collector is not tested.
- Free ports 3000, 8428, 8880, 9093 and 9428 on `127.0.0.1` of the backend
  machine, and 4318 (the gateway, on all interfaces by default). They are
  variables in `deploy/compose/.env` (`OBENHUB_*_PORT`, `OBENHUB_BIND`,
  `OBENHUB_GATEWAY_BIND`); the tests move them to `INSTALL_TEST_PORT_BASE`
  (61000), `VM_TEST_PORT_BASE` (61100), `K8S_TEST_PORT_BASE` (61200),
  `ORACLE_TEST_PORT_BASE` (61300) and `MANAGED_TEST_PORT_BASE` (61400) and up.

## 1. The backend

On the backend machine, in the directory you cloned into:

```sh
cd obenhub/deploy/compose
bash tls.sh gateway.example.net gateway
cp .env.example .env
chmod 0600 .env
sed -i \
  -e "s/^GRAFANA_ADMIN_PASSWORD=.*/GRAFANA_ADMIN_PASSWORD=$(openssl rand -hex 12)/" \
  -e "s/^OBENHUB_UID=.*/OBENHUB_UID=$(id -u)/" \
  -e "s/^OBENHUB_GID=.*/OBENHUB_GID=$(id -g)/" .env
docker compose up -d --wait
```

- `tls.sh` takes every DNS name and IP address a Collector will dial to reach
  the gateway (replace `gateway.example.net` with the backend's name or address
  as the database hosts see it; give several, separated by spaces). It writes a CA, the gateway certificate and one client certificate to
  `deploy/compose/tls/` (git ignores it). The container test passes `gateway`, the
  container's network alias; the VM test passes the backend's IP address, the one
  the database host connects to. A Collector that runs as a container on the
  backend's Docker network reaches the gateway by that alias, so `gateway` must
  be one of the names too (`bash tls.sh gateway.example.net gateway`); the
  [container page](container.md) says what happens otherwise. A host Collector
  on the backend machine itself (the [VM page](vm.md) with backend and database
  on one host) reaches the published port on `127.0.0.1`: pass `127.0.0.1` to
  `tls.sh` and use `https://127.0.0.1:4318` as its gateway endpoint. No test
  covers that layout; an agent install trial on one Debian 13 VM ran it on
  2026-12-18 and passed the checks of step 4.
- `.env` needs three values and the tests set exactly these (plus the ports and
  the gateway bind address, which the container test moves to `127.0.0.1` and the
  VM test to the backend's address):
  the Grafana admin password, and the user and group id of the user who ran
  `tls.sh`, because the gateway container must read the keys. The
  `sed` above is the test's, with the random password generated the way the test
  does. Read the password later from `.env`.
- `docker compose up -d --wait` returns when every service is healthy. In the
  test this step is the `backend: docker compose up` line.

The inventory ships with `otelcol-host-1` and `pg-1` of cluster `main`; the page for
your platform says what to change when yours differ (a second host needs its own
instance ids: [VM page, step 4](vm.md#4-the-environment-file)).

What the packs' alerts use: production defaults. No `*-parameters` group (the
lab's shortened thresholds) is loaded, so thresholds are the pack's.

A second vmalert, `vmalert-logs`, evaluates the packs' `log-rules.yml` files
(LogsQL) against VictoriaLogs and notifies the same Alertmanager, as the labs'
`vmalert-logs` in `lab/mon/compose.base.yaml` does: `HostOOMKill`,
`PostgresAuthenticationFailures` and the Oracle log alerts such as
`OracleInternalError`. It reads every pack's file, like the first vmalert reads
every `rules.yml`, so a rule fires only when the logs it reads arrive (the
PostgreSQL rules need jsonlog, see "What changes on the database"). Like
the lab's, it writes no `ALERTS` series to VictoriaMetrics; look for its
alerts in Alertmanager (`http://127.0.0.1:9093`).

## 2. The monitoring role on your PostgreSQL

The Collector logs in as `otel_monitor`. The role is created by
`packs/postgresql/monitoring-role.sql`; the password is passed as a psql
variable read from the environment, so it is in neither the command line nor a
file. On a machine that holds the repository and can reach the server (on a
VM the [VM page](vm.md) runs it on the database host instead; for a server in
a container that publishes no port, use `docker exec` as the
[container page](container.md) does):

```sh
export OTEL_MONITOR_PASSWORD="$(openssl rand -hex 12)"
psql -h <server> -U postgres -v ON_ERROR_STOP=1 -q \
  -c '\getenv mon_pw OTEL_MONITOR_PASSWORD' \
  -f packs/postgresql/monitoring-role.sql
```

Run it from the repository root. The container test runs the same file the same
way (`psql` inside the server container, file on standard input) and fails on an
error; the VM test runs it as the `postgres` user through the local socket
(see the [VM page](vm.md)). The script is safe to run again: an existing role keeps its grants and
gets the new password. Keep `OTEL_MONITOR_PASSWORD` in your shell for the
Collector step. The statements carry the password; the labs silence statement
logging and `pg_stat_statements` for that session, the test does not (the
file's header says so).

Sequence values need one more grant, and you choose which. The slow tier's
sequence query reads `pg_sequences.last_value`, which is NULL unless the role
has SELECT or USAGE on the sequence (PostgreSQL 15 to 19 docs,
[view-pg-sequences](https://www.postgresql.org/docs/18/view-pg-sequences.html));
`pg_monitor` gives neither. Without a grant the query returns no rows, without
an error, and `PostgresSequenceNearExhaustion` cannot fire;
`postgresql.sequence.unreadable.count` counts the sequences it does not see.

- (a) Add `-v read_all_data=on` to the command above. It grants
  `pg_read_all_data`: read access to every table, view and sequence of every
  database, the data included
  ([predefined-roles](https://www.postgresql.org/docs/18/predefined-roles.html)).
  One grant, nothing to maintain, and a monitoring password that can read all
  your data. The labs use it. Off unless asked for.
- (b) Run `packs/postgresql/monitoring-role-sequences.sql` with psql in each
  database the slow tier reads: SELECT on the existing sequences the calling
  role owns or may grant on (it skips the others instead of failing on them),
  plus default privileges for the sequences it creates later. Default
  privileges are per creating role and per database
  ([sql-alterdefaultprivileges](https://www.postgresql.org/docs/18/sql-alterdefaultprivileges.html)),
  so run it again as every other role that owns or creates sequences, and in
  every database you add to the slow tier; a sequence it misses shows up in
  the unreadable count. Where (a) cannot be granted, as on Aiven, this is the
  option that works ([managed services](managed.md)). For sequences an
  application role owns, when that role cannot log in locally, run it as
  `postgres` with the owner set (run in a `postgres:18` container, 2026-12-19: the owner's
  existing and later sequences became readable to `otel_monitor`):

  ```sh
  { echo 'SET ROLE app_owner;'; cat packs/postgresql/monitoring-role-sequences.sql; } |
    sudo -u postgres psql -d <database> -v ON_ERROR_STOP=1 -f -
  ```

## What changes on the database

Everything the monitoring needs from the database you run, and what is lost
without it.

| Change | Required or optional | Without it | Source |
| --- | --- | --- | --- |
| Role `otel_monitor` with `pg_monitor`, `pg_use_reserved_connections` when that role exists (PostgreSQL 16 and later) and the caller may grant it, and `statement_timeout` 5 s, from the script of step 2 | Required | No monitoring login, and no read access to the statistics views the queries use. Without `pg_use_reserved_connections` monitoring stops when the application has used up `max_connections`; without the setting a monitoring query is not bounded to 5 s | `packs/postgresql/monitoring-role.sql`: the `CREATE ROLE` and `ALTER ROLE ... PASSWORD` statements, the `pg_monitor` grant (read-only access to the statistics views and functions), the comment block above the `pg_use_reserved_connections` grant (the role does not exist on 15, and the administrator of a managed service may lack the right to grant it) and the `statement_timeout` line (5 s) |
| A `pg_hba.conf` entry that lets `otel_monitor` connect from the Collector's address (above any `reject` line; `hostssl` when TLS is used, see the [VM page](vm.md#pg_hbaconf-and-tls-to-the-server)), and a `listen_addresses` that includes the interface the Collector reaches | Required, unless an existing rule and listen address already admit it | The server refuses the connection. The test changes neither: the stock `postgres` image appends `host all all all <password_encryption>` to `pg_hba.conf` on first start and sets `listen_addresses = '*'` | PostgreSQL 18 docs: [auth-pg-hba-conf](https://www.postgresql.org/docs/18/auth-pg-hba-conf.html) (`host` records match TCP/IP connections; remote connections need `listen_addresses`) and [runtime-config-connection](https://www.postgresql.org/docs/18/runtime-config-connection.html) (default `localhost`). Image: `postgres:18.7`, function `pg_setup_hba_conf` in `/usr/local/bin/docker-entrypoint.sh` and line 60 of `/usr/share/postgresql/18/postgresql.conf.sample` (read 2026-11-26) |
| Read access to the sequences: `pg_read_all_data` (option a, `-v read_all_data=on`) or SELECT on each sequence (option b, `monitoring-role-sequences.sql`), see step 2 | Optional | `postgresql.sequence.highest_utilization` is not emitted for a database whose sequences the role cannot read, so `PostgresSequenceNearExhaustion` cannot fire there; `postgresql.sequence.unreadable.count` counts them | `packs/postgresql/monitoring-role.sql`, the comment block "Sequence values" and the `read_all_data` switch (the two options; the opt-in grant); `packs/postgresql/monitoring-role-sequences.sql`; `packs/postgresql/queries-slow.yaml`, the two sequence queries (comment: privilege and what is skipped) |
| `pg_stat_statements` in `shared_preload_libraries` (a server restart; keep the entries already there, see the [VM page](vm.md#settings-on-a-server-you-already-run)) and `CREATE EXTENSION pg_stat_statements` in database `postgres` | Optional | The `postgresql.statement.*` metrics (`execution_time`, `call`, `temp_block_written`, `deallocation`) are not emitted: the statement query returns no rows, without an error | `packs/postgresql/queries.yaml`, the query under the comment `# pg_stat_statements: the statement totals ...` (comment: guard and why, the guard `CASE`, the four metrics); `packs/postgresql/otelcol.yaml`, `sql_query/obenhub-postgresql` (`database: postgres`, the database the query list connects to) |
| `track_io_timing = on` (a reload; check its cost with `pg_test_timing`), and `track_wal_io_timing` for WAL on PostgreSQL 18 and later | Optional | No `postgresql.io.operation_time`: the two I/O latency panels are empty; operations and the cache hit ratio are still collected (on PostgreSQL 15, which has no `pg_stat_io`, only the cache hit ratio, whatever the setting) | `packs/postgresql/queries.yaml`, the query on `pg_stat_io` and its comment; [PostgreSQL 18 docs](https://www.postgresql.org/docs/18/runtime-config-statistics.html) (both off by default) |
| `log_destination` with `jsonlog` (keep `stderr` in the list if the site reads it) and `logging_collector` on, `log_file_mode = 0640` with the Collector's service in the files' group, and `OBENHUB_PG_LOG_GLOB` set to the `log_directory` ([VM page](vm.md#logs-of-a-server-that-already-logs)); not for Kubernetes, where the [Kubernetes page](kubernetes.md) collects the containers' output | Optional | No PostgreSQL log signals: the glob matches nothing, and the PostgreSQL log rules cannot fire. Metrics are not affected | `packs/postgresql/otelcol.yaml`, `file_log/obenhub-postgresql` (file reader of jsonlog, parser, `start_at: beginning`); `deploy/collector/obenhub.env.example`, `OBENHUB_PG_LOG_GLOB` (default glob `/var/log/postgresql/postgresql-*.json`); PostgreSQL 18 docs, [runtime-config-logging](https://www.postgresql.org/docs/18/runtime-config-logging.html) (`jsonlog` needs `logging_collector`; the file name ends in `.json`) |
| Network: Collector to the PostgreSQL port (5432 by default), Collector to the gateway on 4318 with the client certificate `tls.sh` wrote | Required | No metrics reach the database or the backend. The gateway rejects a client without a certificate that the CA signed | `deploy/compose/otelcol-gateway.yaml`, the `http` protocol (port 4318, `client_ca_file` makes the server require and verify a client certificate); `deploy/compose/tls.sh`, header comment (what it writes; client certificate for every host Collector); `deploy/compose/compose.yaml`, `ports` of the gateway service (published port, default bind `0.0.0.0`) |

## 3. The Collector

Next to the database, as a [host binary](vm.md) or as a
[container](container.md).

## 4. What you should see

Wait before you judge. The tests wait from the Collector's start for the
longest `for:` among the collector, host and postgresql rules plus a 120 s margin
that is an assumption of the tests (`settle_wait` in `deploy/test/lib.sh` reads
the rule files; the value is `settle_seconds` in each line of
`deploy/results/runs.jsonl`). Today that is 1800 s, the `for: 30m` of
`HostDiskIOSaturation` (`packs/host/rules.yml`), so 1920 s. The recorded runs
(1020 s) predate that rule (commit 8b8aa66, which the vm test's run at 8d7fa95
does not contain; `git merge-base --is-ancestor`), when the longest was the `for: 15m` of
`PostgresAutovacuumBacklog` and `PostgresAutovacuumTableDisabled`
(`packs/postgresql/rules.yml`); the install test's recorded line of
2026-11-20 shows 720 s because it ran before those rules existed. Right after the start the
`CollectorAbsent` alert for `otelcol-host-1` may fire, because the inventory
expects a Collector that has not exported yet; the test tolerates it for the
first 120 s only (it was firing for 18 s in the recorded run).

On the backend machine (ports as in `.env`; the defaults are shown):

1. The heartbeat of the database is in VictoriaMetrics, 1 series:

   ```sh
   curl -fsS http://127.0.0.1:8428/api/v1/query \
     --data-urlencode 'query=count(last_over_time({__name__="postgresql.collection.heartbeat","service.instance.id"="pg-1","obenhub.cluster.name"="main"}[2m]))' \
     | jq -r '.data.result[0].value[1]'
   ```

   Expected output: `1`.

2. Only `Watchdog` fires and nothing is pending:

   ```sh
   curl -fsS http://127.0.0.1:8880/api/v1/alerts \
     | jq -r '.data.alerts[] | [.name, .state] | @tsv'
   ```

   Expected output: one line, `Watchdog` and `firing`.

3. `Watchdog` reaches the `deadman` receiver every 60 s. Alertmanager delivers
   every notification to VictoriaLogs and nowhere else until you configure a
   webhook in `deploy/compose/alertmanager.yml`:

   ```sh
   curl -fsS http://127.0.0.1:9428/select/logsql/query \
     --data-urlencode 'query={receiver="deadman"} _time:6m status:firing commonLabels.alertname:Watchdog | sort by (_time)' \
     | jq -r '._time'
   ```

   Expected output: about six timestamps, 60 s apart (the test accepts gaps of
   40 to 80 s, and the newest at most 90 s old).

4. The dashboards have data. Grafana is at `http://127.0.0.1:3000`, user
   `admin`, password `GRAFANA_ADMIN_PASSWORD` of `deploy/compose/.env`; the
   dashboards are "PostgreSQL slice 1" and the host dashboard, provisioned from
   `packs/postgresql/dashboards/postgresql.json` and
   `packs/host/dashboards/host.json`. The test runs every panel query through
   Grafana with the repository's own script; from the repository root:

   ```sh
   scripts/check-panels.sh packs/postgresql/dashboards/postgresql.json \
     http://127.0.0.1:3000 deploy/compose/.env pg-1 main
   scripts/check-panels.sh packs/host/dashboards/host.json \
     http://127.0.0.1:3000 deploy/compose/.env
   ```

   Each panel prints `ok`, `empty` or `FAIL`. Panels are empty by design in rows
   of components only some labs run (subscription, PgBouncer, pgBackRest), in log
   panels and in the panels that only have data during a fault scenario. The four
   "Statements" panels sit in such a row and print `empty` until
   `pg_stat_statements` is enabled (see "What changes on the database"). While
   `track_io_timing` is off, "I/O: read latency" and "I/O: write, extend and
   fsync latency" print `FAIL` too; the tests accept them when every query
   returned 0 rows, as the three below. On a
   server without replication slots the three panels "Replication slots: WAL
   retained", "Replication slots: active and inactive time" and "Replication
   slots: projected time to loss" print `FAIL` and the script exits 1, because
   they are in no such row (read from `scripts/check-panels.sh` and the dashboard
   JSON, not run on a server without slots here). The tests list those three
   titles as accepted when every query returned 0 rows (`assert_panels` in
   `deploy/test/lib.sh`); a real `FAIL` there is a query error. "Projected time to
   loss" is also empty, so `FAIL`, on a server whose slots all have
   `max_slot_wal_keep_size = -1`, the setting's default: it has no line for such
   a slot (the panel's description in `postgresql.json`; default from the
   PostgreSQL 18 [replication settings](https://www.postgresql.org/docs/18/runtime-config-replication.html)). (The script
   needs `jq` and `curl`; the statement panels are newer than the tests'
   recorded runs.)

   Grafana, Alertmanager (9093) and the other ports listen on `127.0.0.1` of the
   backend. From a workstation, `ssh -L 3000:127.0.0.1:3000 -L 9093:127.0.0.1:9093
   <backend>` makes them reachable at the same ports on `127.0.0.1` there.

One caveat from the test's own header: `HostFilesystemSpaceLow` (under
5 % also `HostFilesystemNearlyFull`) fires on a nearly full host. That is a correct report, and it makes the test fail on such a
machine.

## 5. Take it down

From the repository root:

```sh
cd deploy/compose
docker compose down -v
```

This stops the backend and deletes its volumes. Stop the Collector on the
database host yourself, and drop the `otel_monitor` role if you want it gone
(the test never removes it from a real server: its server is a throwaway
container).
