# A PostgreSQL container

The Collector runs as a container next to your PostgreSQL container, keeps
running across reboots, and sends to the backend of [the guide's index](index.md).
Read "What changes on the database" there first, and bring the backend up
(step 1 there) with the certificate names of step 1 here.
The test that backs this page,
[`deploy/test/install-test.sh`](https://github.com/msavdert/obenhub/blob/main/deploy/test/install-test.sh),
starts its own throwaway PostgreSQL container; what it covers is at the end of
the page ("What the install test covers"), apart from the steps you run.

You need the name of your PostgreSQL container and the Docker network it is on:

```sh
PG=<your PostgreSQL container>
PG_NET=<its Docker network>        # docker inspect "$PG" -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{"\n"}}{{end}}'
```

## 1. The names of the gateway certificate

The Collector container reaches the gateway as `gateway`, the network alias of
the gateway service, so `gateway` must be one of the names the gateway
certificate carries. `tls.sh` takes several names and writes all of them into
the certificate (`deploy/compose/tls.sh` header: `tls.sh <gateway DNS name or
IP> [<more names or IPs>...]`, SAN = the names and IPs given). From the
repository root, with a name for other machines as well (a subshell, so
the later steps stay in the repository root):

```sh
(cd deploy/compose && bash tls.sh gateway.example.net gateway)
```

Without `gateway` among the names the client rejects the gateway's certificate
(`x509`) and no metric arrives. `tls.sh` keeps files that exist (its header: to
re-issue, delete the file), so if you ran it before without that name, delete
`tls/gateway.crt` and `tls/gateway.key`, run it again and restart the gateway
container (the restart is an assumption: the gateway reads the files at start).
Then bring the backend up as step 1 of the index says.

## 2. The monitoring role and `pg_hba.conf`

The role is step 2 of the index, run with `psql` inside your server container
(the port need not be published). `postgres` is the superuser of the official
image; use yours if it differs:

```sh
export OTEL_MONITOR_PASSWORD="$(openssl rand -hex 12)"
docker exec -i -e OTEL_MONITOR_PASSWORD "$PG" psql -U postgres -v ON_ERROR_STOP=1 -q \
  -c '\getenv mon_pw OTEL_MONITOR_PASSWORD' -f - < packs/postgresql/monitoring-role.sql
```

The Collector connects over TCP from its own address on the Docker network. The
official image's `pg_hba.conf` admits that; a custom one often does not (for
example it ends with a `reject` rule). `pg_hba.conf` is read top down and the
first matching line decides, so add a line for `otel_monitor` above any
`reject` or catch-all line. The databases are `postgres` (the Collector's own
connection and the default slow database) plus every application database you
will list in `OBENHUB_PG_DATABASES` in step 4. The address is the network's
subnet:

```sh
docker network inspect "$PG_NET" -f '{{(index .IPAM.Config 0).Subnet}}'     # e.g. 172.16.14.0/24
# in pg_hba.conf, above the reject line (shop: your application database):
# host    postgres,shop  otel_monitor  172.16.14.0/24  scram-sha-256
docker exec "$PG" psql -U postgres -c 'SELECT pg_reload_conf()'
docker exec "$PG" psql -U postgres -c "SELECT line_number, database, user_name, address, auth_method, error FROM pg_hba_file_rules"
```

The method is `scram-sha-256` when the role's password was stored that way
(`password_encryption`, the default since PostgreSQL 14); `error` must be empty
on every row. If `pg_hba.conf` is a single file bind-mounted into the
container, edit it in place (for example open it in an editor that rewrites
the same file, or `cat new > pg_hba.conf`): `sed -i` and editors that save a
new file replace the inode and the container keeps seeing the old content
(checked: after `sed -i` the container's copy was unchanged). If you replaced
it, recreate the container.

The Statements panels need `pg_stat_statements` in `shared_preload_libraries`
(the index, "What changes on the database"). If the container's compose
`command:` or `docker run` arguments already contain
`-c shared_preload_libraries=...`, that flag overrides `postgresql.conf` and
`ALTER SYSTEM`: append `,pg_stat_statements` to the flag, keeping its entries,
and recreate the container. Checked on `postgres:18.7-trixie` (install trial
T3r, 2026-12-19): with the flag set, `ALTER SYSTEM SET shared_preload_libraries`
and a restart left `SHOW shared_preload_libraries` unchanged
(`pg_settings.source` was `command line`); the flag with both entries, on a
recreated container, showed both.

## 3. PostgreSQL logs: three options

The server-log panels and the log rules (`packs/postgresql/log-rules.yml`) need the server
log as jsonlog files (`packs/postgresql/otelcol.yaml`, `file_log/obenhub-postgresql`).
Everything else works without them.

- **Metrics only.** Set `OBENHUB_PG_LOG_GLOB=/nonexistent/postgresql-*.json` in
  step 4; the glob matches nothing. No PostgreSQL log signal, no restart, the
  server's stderr stays in `docker logs`. This is what to start with.
- **jsonlog files.** `logging_collector` can only be set at server start, so
  this costs a restart of the database container, and the container needs a
  volume for the files, writable by the PostgreSQL user (a fresh named volume
  is root-owned; the test runs `chmod 1777` on it, see its block in
  `deploy/test/install-test.sh`). Settings: `logging_collector=on`,
  `log_destination=jsonlog`, `log_directory=/pglog`,
  `log_filename='postgresql-%Y-%m-%d.json'`, `log_file_mode=0644` (the default
  0600 would hide the files from the Collector's user); mount the same volume
  read-only into the Collector at `/pglog` (add `-v <volume>:/pglog:ro` to the
  `docker create` of step 5) and set
  `OBENHUB_PG_LOG_GLOB=/pglog/postgresql-*.json`. With the logging collector
  on, `docker logs` stops showing server messages, whatever `log_destination`
  lists (checked with `log_destination=stderr,jsonlog` on `postgres:18.7`:
  after the line "redirecting log output to logging collector process" the
  container's log is empty and the messages are in files under the data
  directory).
- **Docker's own log of the container is not covered.** An existing container
  writes stderr to Docker's `json-file` driver. The shipped `file_log` reader
  parses PostgreSQL jsonlog lines and nothing in the repository reads Docker's
  files, so there is no tested path for them; do not point the glob at them.

## 4. The Collector's files

The files live in a directory that survives a reboot, not in `/tmp` (a tmpfs
on some systems, for example Debian 13). The container runs as your user, so
that user owns the directory and the secrets in it stay mode 0600; the
checkpoints of the log reader go to `state/`, a host directory that user owns
(a named volume starts root-owned and a `--user` container cannot write to it;
checked). The layout is that of
[the VM page](vm.md#3-the-files-of-the-packs). From the repository root:

```sh
OBC=/etc/obenhub-collector
sudo install -d -m 0700 -o "$(id -u)" -g "$(id -g)" "$OBC"
install -d "$OBC/packs" "$OBC/tls" "$OBC/state"
cp packs/otelcol-base.yaml "$OBC/packs/"
for p in collector host postgresql; do cp -r "packs/$p" "$OBC/packs/"; done
cp deploy/collector/otelcol-tls.yaml "$OBC/"
cp deploy/collector/obenhub.env.example "$OBC/obenhub.env"
cp deploy/compose/tls/ca.crt deploy/compose/tls/client.crt deploy/compose/tls/client.key "$OBC/tls/"
chmod 0600 "$OBC/obenhub.env" "$OBC/tls/client.key"
sed -i -e "s#^OBENHUB_GATEWAY_ENDPOINT=.*#OBENHUB_GATEWAY_ENDPOINT=https://gateway:4318#" \
  -e "s#^OBENHUB_PG_HOST=.*#OBENHUB_PG_HOST=$PG#" \
  -e "s#^OBENHUB_PG_PASSWORD=.*#OBENHUB_PG_PASSWORD=$OTEL_MONITOR_PASSWORD#" \
  -e "s#^OBENHUB_PG_LOG_GLOB=.*#OBENHUB_PG_LOG_GLOB=/nonexistent/postgresql-*.json#" "$OBC/obenhub.env"
```

Then edit `$OBC/obenhub.env` for the rest of
[the VM page's table](vm.md#4-the-environment-file). Two values matter on
almost every real database: `OBENHUB_PG_DATABASES` (for example
`'[postgres, shop]'`) and `OBENHUB_PG_SLOW_DATABASE` (`shop`) stay `postgres`
otherwise, and then the per-database metrics and the slow-tier alerts see no
application tables; the table says why. On PostgreSQL 15 or 16 also uncomment
`OBENHUB_PG_QUERY_FILE` and set `queries-pg15.yaml` or `queries-pg16.yaml`
(why: `packs/postgresql/README.md`, "PostgreSQL version"). For the jsonlog
option change `OBENHUB_PG_LOG_GLOB` as step 3 says.

The container reads a Docker env file, and `docker --env-file` keeps the single
quotes that a shell would strip (the example has
`OBENHUB_PG_DATABASES='[postgres]'`), so the quotes are removed when the file is
made. Make it again after every edit of `obenhub.env`:

```sh
(umask 077; sed -n "s/^\([A-Z_0-9]*\)='\(.*\)'$/\1=\2/p;t;/^[A-Z_0-9]*=/p" "$OBC/obenhub.env" > "$OBC/docker.env")
```

Two things differ from a host, and one overlay file next to the configuration
handles both (it is not a file of the repository; it is the text of the heredoc
`install-test-overlay.yaml` in `deploy/test/install-test.sh`):

- The Collector image has no `journalctl`, so the journald receivers of the
  host pack cannot read anything. The overlay replaces the receivers of the host
  logs pipeline by the base's `nop` (a list is replaced on merge; the pack files
  stay untouched). The journal is therefore not collected, and the log rules
  `HostOOMKill` and `HostFilesystemShutdown` (`packs/host/log-rules.yml`: journald
  kernel lines) read only the journal, so they cannot fire in this layout. No panel of the host
  dashboard reads it: the one panel on logs, "Delivered alert notifications",
  reads the dead-man receiver's notification log
  (`packs/host/dashboards/host.json`, its query is
  `status:in(firing,resolved) | fields ...`).
- In a container the filesystem scraper reports nothing without a `root_path`
  (measured with 0.165.0, the last version measured: 0 data points and a warning). The overlay
  sets `root_path` of the host pack's receiver to `/hostfs`, and the host's `/`
  is mounted there read-only, as the upstream hostmetrics receiver README
  describes for containers. The host pack does not set `root_path` itself, and the whole `/` is mounted
  (why: the comments in `deploy/test/install-test.sh`).

```sh
cat > "$OBC/container-overlay.yaml" <<'YAML'
receivers:
  host_metrics/obenhub-host:
    root_path: /hostfs
service:
  pipelines:
    logs/obenhub-host:
      receivers: [nop]
YAML
```

## 5. Run the Collector

The image is the one of the `gateway` service in `deploy/compose/compose.yaml`,
read with the test's own `sed`. `--restart unless-stopped` brings the container
back after a Docker restart (and a reboot, when the Docker service starts at boot;
[Docker's restart policies](https://docs.docker.com/engine/containers/start-containers-automatically/)).
The container is created, joined to the backend's network and started, so the
network membership is part of it (checked: both networks are still attached after
`docker restart`):

```sh
OTELCOL_IMAGE="$(sed -n '/^  gateway:/,/^  victoriametrics:/s/^    image: *\(\S*\).*/\1/p' deploy/compose/compose.yaml)"
docker create --name otelcol --restart unless-stopped --network "$PG_NET" \
  --user "$(id -u):$(id -g)" --env-file "$OBC/docker.env" \
  -v "$OBC:/etc/otelcol-contrib:ro" -v "$OBC/state:/var/lib/otelcol-contrib" -v /:/hostfs:ro "$OTELCOL_IMAGE" \
  --config=/etc/otelcol-contrib/packs/otelcol-base.yaml \
  --config=/etc/otelcol-contrib/packs/collector/otelcol.yaml \
  --config=/etc/otelcol-contrib/packs/host/otelcol.yaml \
  --config=/etc/otelcol-contrib/packs/postgresql/otelcol.yaml \
  --config=/etc/otelcol-contrib/otelcol-tls.yaml \
  --config=/etc/otelcol-contrib/container-overlay.yaml
docker network connect obenhub_mon otelcol
docker start otelcol
```

`obenhub_mon` is the network of the backend's Compose project (`<project>_mon`;
the project is named `obenhub` by `name:` in `deploy/compose/compose.yaml`, line 16);
it makes the name `gateway` resolve for the Collector. With the backend on
another machine, `OBENHUB_GATEWAY_ENDPOINT` is a name or address given to
`tls.sh` and nothing is connected. `--user` makes the container run as the owner
of `$OBC`, so `obenhub.env`, `docker.env` and `client.key` stay readable by that
user only, and `state/` is writable. `/var/lib/otelcol-contrib` is the parent
of the default `OBENHUB_STORAGE_DIR` of the example.

Check it ran without a configuration error: `docker logs otelcol` contains
"Everything is ready". Then see
[what you should see](index.md#4-what-you-should-see). To change a value: edit
`obenhub.env`, make `docker.env` again, `docker rm -f otelcol` and run the
block above again (the env file is read when the container is created;
`state/` stays). When you are done, [take the backend down](index.md#5-take-it-down)
and remove this part:

```sh
docker rm -f otelcol
sudo rm -rf "${OBC:?}"
```

## What the install test covers

The latest run (2026-12-18, the line in
`deploy/results/runs.jsonl`) passed in 2179 s against a plain `postgres:18.7`
container with default settings except five flags that write jsonlog to a file
the Collector reads: the heartbeat of the database was in
VictoriaMetrics, nothing but `Watchdog` fired after a 1920 s settle, the
dead-man receiver got `Watchdog` every 60 s, the Collector's secrets were mode
600, and 41 dashboard panels had data (18 are empty by design, 3 replication slot panels are accepted empty because a plain server has none). After 15 wrong-password logins
the log rule `PostgresAuthenticationFailures` (evaluated by `vmalert-logs`)
reached Alertmanager 90 s later with `service_instance_id=pg-1`, and no
active alert but it and `Watchdog` was in Alertmanager at that moment (one
look, right after the alert; a log alert that fires later is not seen). The exact-set check
(only `Watchdog` fires) reads vmalert and its `ALERTS` series, so it covers the
metric rules; log rules write no `ALERTS`, so the Alertmanager check covers
them. The test does not exercise journald (the [VM page](vm.md) has it for the
Collector's own unit), a
Collector running as a host binary (this test runs the Collector image in a
container, as `mise run lint:otelcol` does; `mise run deploy:vm-test` runs the
binary), a database on another machine, or any pack but collector, host and
postgresql.

The test follows the steps above with these differences, all of them naming or
test scaffolding:

- It starts its own database instead of using yours, with the jsonlog option of
  step 3, and its role step is the one of step 2. The init scripts
  of the image restart the server once, so it waits, pauses and waits again
  (`pg_isready`); do the same before step 2 against a freshly started image.
- Its configuration directory, `state/` (a `tmpfs`, so checkpoints do not
  survive), env file and overlay (`install-test-overlay.yaml`) are in a temporary
  directory it removes on exit; the container has no restart policy.
- It names its network, containers and Compose project
  `obenhub-install-test-*`, moves the backend's ports to 61000 and up, gives
  `tls.sh` only `gateway`, and has no application database or custom
  `pg_hba.conf` (the image's own admits the Collector).

The test's database container is the block under `# b. plain PostgreSQL` in
[`deploy/test/install-test.sh`](https://github.com/msavdert/obenhub/blob/main/deploy/test/install-test.sh)
(volume `chmod 1777`, the jsonlog flags, waits for the image's restart). It
also mounts that volume read-only into the Collector and removes what it
created. The test does not exercise the metrics-only default glob, the
`/etc` directory or the restart policy.

## Run the test yourself

```sh
mise run --skip-tools deploy:install-test
```

Needs Docker, `jq`, `curl` and `openssl`, takes about 15 minutes and is not part
of `mise run check`. It appends a line to `deploy/results/runs.jsonl` and prints
a final `install-test: PASS in <n>s, ...` line; set `INSTALL_TEST_EVIDENCE=0` to
skip the line.
