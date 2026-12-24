# A database on a VM or bare metal

The Collector runs on the database host, next to the server, as the upstream
`otelcol-contrib` package under systemd, and sends to the backend of
[the guide's index](index.md). Do step 1 there first (the backend), and read
step 2 (the monitoring role) and "What changes on the database": on this page
the role is made later, on the database host, as "What the host needs" says,
because the script is in the copy that step 1 below makes. This page is
written from
[`deploy/test/vm-test.sh`](https://github.com/msavdert/obenhub/blob/main/deploy/test/vm-test.sh),
which runs these steps on a second machine; where the test differs from what you
would run, the text says so.

## What the VM test proves, and what it does not

The latest run (2026-11-27, commit 8d7fa95, clean tree, line with
`"test": "vm-test"` in `deploy/results/runs.jsonl`) passed in 1310 s. Backend: this machine (Docker). Target: a second machine, Debian 13
amd64, PostgreSQL 18.7 from PGDG with a fresh cluster made by `pg_createcluster`,
the Collector 0.165.0 from the upstream `.deb` under the package's unit. After a
1020 s settle the heartbeat of the database was in VictoriaMetrics, nothing but
`Watchdog` fired and nothing was pending, `CollectorAbsent` of the host Collector
had fired once and stopped 20 s after the start (the 120 s grace the container
test also allows), the dead-man receiver got `Watchdog` six times 60 s apart,
systemd had not restarted the unit (`NRestarts` 0), `journalctl` held no line
with "error" since that start (the test prints this count and records it in the
line as `collector_log_error_lines`; it does not assert it), VictoriaLogs held 3 journal records of
`otelcol-contrib.service`, and 37 dashboard panels had data (15 are empty by
design, 3 replication slot panels are accepted empty because a default server has
none; `scripts/check-panels.sh` itself prints `FAIL` for them, see
[the index](index.md#4-what-you-should-see)). The four "Statements" panels have data because the test enables
`pg_stat_statements`. The host dashboard has data from the real machine: the
Collector runs on the host itself, so there is no `root_path` overlay and no
journald stub, which the container test needs.

What the test does not exercise:

- PostgreSQL log collection: a default Debian cluster writes plain stderr lines,
  not jsonlog, so `OBENHUB_PG_LOG_GLOB` matches nothing.
- The journal of anything but the Collector's own unit, and the kernel records
  (the receivers are loaded; the test asserts the first only). What happens
  without `SupplementaryGroups=systemd-journal`, or without `StateDirectory=`,
  was not run.
- RPM-based hosts (only an agent install trial ran one, see "What the host
  needs"), other Debian or Ubuntu releases, arm64, a proxy or firewall
  between the host and the gateway (the two machines share one network), a
  server on a third machine (the Collector connects to `127.0.0.1`), and
  `sslmode` other than `disable`.
- Upgrading the package: the test edits the conffile `otelcol-contrib.conf`, so
  `dpkg` asks about it on an upgrade (assumption, from how dpkg treats modified
  conffiles; not run).
- The packs `pgbouncer`, `patroni`, `etcd` and `pgbackrest`.
- The release's sigstore signatures; only the `.sha256` is checked.

## What the host needs

- Debian or Ubuntu with systemd, `apt`, `curl` and root (the test ran Debian 13),
  and from the backend machine ssh access to an account on the host that may
  use `sudo` (the test's target has passwordless `sudo`). Steps 2 to 7 need root:
  open a root shell with `sudo -i` or put `sudo` in front of each command.
  The release also has an `.rpm` and a `.tar.gz`. The repository's test did not
  run the `.rpm`; an agent install trial on Oracle Linux 9.9 with PGDG PostgreSQL 16
  (SELinux enforcing), 2026-12-19, did; the `.tar.gz` is untested.
- A PostgreSQL the Collector can log in to over TCP. The test builds one the way
  Debian's `postgresql-common` does, with its defaults and nothing else changed:

  ```sh
  pg_createcluster 18 vmtest --port 5433 --start
  ```

  The cluster name has no dash: `postgresql@.service` of Debian builds the path of
  its configuration from `%I`, and its own comment says "%I breaks for cluster
  names containing dashes" (a cluster called `obenhub-test` did not start in the
  first attempt on the target, `AssertPathExists=/etc/postgresql/18/obenhub/test/postgresql.conf`
  was not met). Two defaults of that cluster are what the guide's table asks for
  ("A `pg_hba.conf` entry ... and a `listen_addresses`"), and the test reads
  both and fails when they are not there: the rule
  `host all all 127.0.0.1/32 scram-sha-256` in
  `/etc/postgresql/18/vmtest/pg_hba.conf` (the stock file; `pg_createcluster` runs `initdb --auth-local peer
  --auth-host scram-sha-256`, a line the test prints from its output), and
  `listen_addresses` still at its default `localhost` (`pg_settings.source` is
  `default`). The Collector therefore connects to `127.0.0.1`, not to the
  socket. A server that listens elsewhere or has no such rule needs the entry of
  the table.
- The role of step 2 of the index, made on Debian as the `postgres` user through
  the local socket. Do it after step 1 below has copied the files: the script
  is `packs/postgresql/monitoring-role.sql` in that copy. `<port>` is your
  server's port (5432 unless you changed it; the test's own cluster uses 5433).
  The test passes the password on standard input, so it is in no command line;
  `--preserve-env` hands it to `psql`. On the database host:

  ```sh
  chmod a+rx /tmp/obenhub-vm-test && chmod -R a+rX /tmp/obenhub-vm-test/packs
  export OTEL_MONITOR_PASSWORD="$(openssl rand -hex 12)"
  sudo --preserve-env=OTEL_MONITOR_PASSWORD -u postgres psql -p <port> -v ON_ERROR_STOP=1 -q \
    -c '\getenv mon_pw OTEL_MONITOR_PASSWORD' -f /tmp/obenhub-vm-test/packs/postgresql/monitoring-role.sql
  ```

  The `postgres` user must be able to read the file: the test runs `chmod -R a+rX`
  on its work directory before this command (`deploy/test/vm-test.sh`, `chmod -R a+rX`
  right after the `tar` that unpacks the files). The `chmod` above is narrower, so
  `client.key` in `tls/` stays unreadable to others (assumption: not run as
  written). The test then logs in as `otel_monitor` over `127.0.0.1:<port>`
  with that password (`psql -h 127.0.0.1`) and fails if that does not work.

- `pg_stat_statements`, so the four "Statements" panels have data. On a server
  that already preloads libraries, run `SHOW shared_preload_libraries` first and
  keep the existing entries in the new value (`'a,pg_stat_statements'`): a later
  setting replaces an earlier one, it does not add to it (PostgreSQL 18 docs,
  [config-setting](https://www.postgresql.org/docs/18/config-setting.html)); the
  restart this needs and which file wins are in "Settings on a server you
  already run" below. The test does what the table says: a file `/etc/postgresql/18/vmtest/conf.d/obenhub.conf`
  with `shared_preload_libraries = 'pg_stat_statements'` (Debian's
  `postgresql.conf` includes `conf.d`), a restart of the cluster
  (`pg_ctlcluster 18 vmtest restart`; on a PGDG RPM `systemctl restart postgresql-<v>`) and `CREATE EXTENSION pg_stat_statements`
  in database `postgres`. The files of the extension come with Debian's
  `postgresql-18` package (`dpkg -S` on the target). Skip it and those panels stay empty (the index says
  so).
- The gateway of step 1 reachable from the host on its port, with a certificate
  that names the address the host uses: the test gives `tls.sh` the backend's IP
  address (`bash tls.sh 10.0.0.11`, the address the test machine has) and binds
  the gateway to that address.

## Settings on a server you already run

Where a setting goes depends on the packaging; the last entry for a parameter
wins, `include_dir` files are read in file-name order and `ALTER SYSTEM`
overrides `postgresql.conf`
([config-setting](https://www.postgresql.org/docs/18/config-setting.html)).

- Debian and Ubuntu: a file in `/etc/postgresql/<v>/<cluster>/conf.d/`. A site
  file that sorts later (`20-site.conf` after `10-obenhub.conf`) overrides
  `shared_preload_libraries`: put the complete list, the site's entries and
  `pg_stat_statements`, in the file that sorts last.
- PGDG RPM (RHEL, Oracle Linux): `PGDATA` is `/var/lib/pgsql/<v>/data`, the unit
  is `postgresql-<v>`, and `include_dir` is commented out in `postgresql.conf`
  (seen on Oracle Linux 9 with PostgreSQL 16, 2026-12-18; check yours). Edit
  `postgresql.conf`, or use `ALTER SYSTEM` on any platform.

### pg_hba.conf, and TLS to the server

A rule for `otel_monitor` from the address the Collector connects from, above
every `reject` line: the first matching record decides
([auth-pg-hba-conf](https://www.postgresql.org/docs/18/auth-pg-hba-conf.html)).
A `hostssl` rule needs `ssl = on` on the server. For a Collector on the host
with `OBENHUB_PG_HOST=127.0.0.1`, list `postgres`,
every database of `OBENHUB_PG_DATABASES` and the slow-tier databases:

```text
hostssl  postgres,shop  otel_monitor  127.0.0.1/32  scram-sha-256
```

`hostssl` matches only TLS connections; write `host` when the Collector
connects without TLS, the example's default (`OBENHUB_PG_SSLMODE=disable`).
Reload with `sudo -u postgres psql -c 'SELECT pg_reload_conf()'`.

To use TLS, set in `/etc/otelcol-contrib/obenhub.env`:

```sh
OBENHUB_PG_SSLMODE=verify-full
OBENHUB_PG_TLS_INSECURE=false
OBENHUB_PG_CA_FILE=/etc/otelcol-contrib/tls/pg-ca.crt
```

`pg-ca.crt` is the certificate of the CA that signed the server's certificate
(for a self-signed one, the certificate itself), readable by the service user
like `ca.crt` in step 3. The receiver then verifies the full chain and name
(the fragment sets `insecure_skip_verify: false`; `sslConnectionString` in
`client.go` of the receiver at v0.166.0) and cannot override the name
(`config.go` rejects `ServerName`): the server's certificate must carry
`OBENHUB_PG_HOST` as a subject alternative name. A self-signed certificate made
for the host name (Debian's `ssl-cert-snakeoil`) fails that check and the
receiver cannot connect. Choose one:

- Give the server a certificate that names what the Collector dials, or set
  `OBENHUB_PG_HOST` to the name the certificate has and make it resolve on the
  host (`/etc/hosts`). Debian's snakeoil certificate names the host's FQDN, which
  the cloud-init `/etc/hosts` maps to `127.0.1.1`: the Collector then dials
  `127.0.1.1`, and the server must listen there (`listen_addresses`), or the
  name must resolve to an address it listens on (seen in an agent install trial
  on Debian 13, 2026-12-19).
- Keep TLS off over loopback on the same host (`OBENHUB_PG_SSLMODE=disable`,
  `OBENHUB_PG_TLS_INSECURE=true`, a `host` rule).

The TLS path has not been run end to end.

### Logs of a server that already logs

A server with its own logging adds the second destination and keeps the first:

- `log_destination = 'stderr, jsonlog'` and `logging_collector = on` (turning
  `logging_collector` on takes a restart, the rest of this list a reload): dropping
  `stderr` silences what the site reads today (in a container `docker logs` is
  silent anyway once `logging_collector` is on, see the
  [container page](container.md#3-postgresql-logs-three-options)). The `.json` file name is the `log_filename` with a `.log`
  ending replaced by `.json`, or `.json` appended
  ([runtime-config-logging](https://www.postgresql.org/docs/18/runtime-config-logging.html)).
- `log_file_mode = 0640`: the default `0600` is unreadable by the Collector. It
  applies to files created afterwards; rotate with
  `SELECT pg_rotate_logfile()` or wait. With the data directory at mode 0700
  (the initdb default without `--allow-group-access`, as on the PGDG RPM), the
  default `log` inside it stays unreachable for the group: create a directory
  outside it first (`install -d -o postgres -g postgres -m 0750
  /var/log/pgsql`; the server cannot create it under `/var/log` and does not
  start, or keeps the old file, without it), then set `log_directory` to it.
- The Collector's service needs the files' group: in the drop-in of step 5,
  `SupplementaryGroups=systemd-journal postgres` (the group `ls -l` shows;
  `postgres` on Debian and PGDG). The directory must be traversable by it.
- `OBENHUB_PG_LOG_GLOB`: the site's `log_directory` and the `.json` name, for
  example `/var/log/pgsql/postgresql-*.json`.

## 1. Copy the files to the host

On the backend machine, from the checkout of the repository (the
test streams the files with `tar` over `ssh`; `dbhost` is your database host):

```sh
ssh dbhost 'mkdir -p /tmp/obenhub-vm-test/tls'
tar -cf - packs/otelcol-base.yaml packs/collector packs/host packs/postgresql deploy/collector \
  | ssh dbhost 'tar -C /tmp/obenhub-vm-test -xf -'
tar -C deploy/compose/tls -cf - ca.crt client.crt client.key | ssh dbhost 'tar -C /tmp/obenhub-vm-test/tls -xf -'
```

The three files are named one by one: `ca.key` never leaves the backend machine.
The rest of this page runs on the database host, as root (see above), in `/tmp/obenhub-vm-test`,
until step 6, which says where each command runs. Step 7 removes the copy
again, because `client.key` is in it.

## 2. The package

The Collector is the version of the gateway image (the `gateway` service in
`deploy/compose/compose.yaml`: `otel/opentelemetry-collector-contrib` 0.167.0 at
the time of writing; the file is the authority). Download the package of that
release, check it against the checksum the release publishes, and install it
with `apt` (or `dnf`, below). On the database host:

```sh
cd /tmp/obenhub-vm-test
v=0.167.0
deb="otelcol-contrib_${v}_linux_$(dpkg --print-architecture).deb"
url="https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v$v"
curl -fsSLO "$url/$deb" && curl -fsSLO "$url/$deb.sha256"
echo "$(awk '{print $1}' "$deb.sha256")  $deb" | sha256sum -c -
apt-get install -y "./$deb"
```

The release has no combined checksums file: each asset has a `<name>.sha256`
next to it that holds the hash alone (the listing of v0.165.0 was read on
2026-11-27, and the hash of the amd64 package it gave matched `sha256sum` of the
download). The `.sigstore.json` files of the release are not checked.

On an RPM host (amd64; the asset name says `amd64`, not `x86_64`):

```sh
cd /tmp/obenhub-vm-test
v=0.167.0
rpm="otelcol-contrib_${v}_linux_amd64.rpm"
url="https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v$v"
curl -fsSLO "$url/$rpm" && curl -fsSLO "$url/$rpm.sha256"
echo "$(awk '{print $1}' "$rpm.sha256")  $rpm" | sha256sum -c -
dnf install -y "./$rpm"
systemctl enable otelcol-contrib
```

In an agent install trial on Oracle Linux 9.9 with PGDG PostgreSQL 16, 2026-12-19 (SELinux enforcing), this
checksum check printed `OK`, the package's scriptlet left the unit disabled
(hence the `enable`; it starts in step 6) and, unlike the `.deb`, created
`/var/lib/otelcol-contrib`.

What the package does (read from the `.deb` of 0.165.0 with `dpkg-deb`, and
from the target with `systemctl cat`):

- `/usr/bin/otelcol-contrib`, the unit `/lib/systemd/system/otelcol-contrib.service`
  (Debian shows it under `/usr/lib/systemd/system/`) and two configuration files
  that `DEBIAN/conffiles` lists: `/etc/otelcol-contrib/config.yaml` (a sample)
  and `/etc/otelcol-contrib/otelcol-contrib.conf`.
- The unit runs as `User=otelcol-contrib`, `Group=otelcol-contrib`, takes its
  environment from `EnvironmentFile=/etc/otelcol-contrib/otelcol-contrib.conf`
  and starts `/usr/bin/otelcol-contrib $OTELCOL_OPTIONS`. The conffile sets
  `OTELCOL_OPTIONS="--config=/etc/otelcol-contrib/config.yaml"`. The hardening
  it carries is `NoNewPrivileges`, `LockPersonality`, `RestrictRealtime`,
  `RestrictSUIDSGID` and the `Protect*` options for control groups, kernel
  modules, kernel tunables and hostname; there is no `ProtectSystem`, so the
  service user reads what the files' modes allow.
- `DEBIAN/preinst` creates the system user and group `otelcol-contrib` when
  they are missing (`useradd --system --user-group --no-create-home --shell
  /sbin/nologin`) and the package never removes them. `DEBIAN/postinst` enables
  the unit and restarts it because `config.yaml` exists, so the Collector runs
  with the **sample configuration** until step 6: it listens on all addresses
  (OTLP on 4317 and 4318, Jaeger, Zipkin, pprof on 1777, zpages on 55679) and
  only logs what it receives (the `debug` exporter). Nothing of obenhub is in it.

## 3. The files of the packs

On the database host:

```sh
cd /tmp/obenhub-vm-test
install -d /etc/otelcol-contrib/packs /etc/otelcol-contrib/tls
cp packs/otelcol-base.yaml /etc/otelcol-contrib/packs/
for p in collector host postgresql; do cp -r "packs/$p" /etc/otelcol-contrib/packs/; done   # plus pgbouncer, patroni, etcd, pgbackrest if used
cp deploy/collector/otelcol-tls.yaml /etc/otelcol-contrib/
cp deploy/collector/obenhub.env.example /etc/otelcol-contrib/obenhub.env
chmod 0600 /etc/otelcol-contrib/obenhub.env
cp tls/ca.crt tls/client.crt tls/client.key /etc/otelcol-contrib/tls/
```

The Collector fragments read their query files from
`/etc/otelcol-contrib/packs/<pack>/`, so the files go there. The service user
is not root and must read the client key, and nobody else should:

```sh
chgrp -R otelcol-contrib /etc/otelcol-contrib/tls
chmod 0750 /etc/otelcol-contrib/tls
chmod 0644 /etc/otelcol-contrib/tls/ca.crt /etc/otelcol-contrib/tls/client.crt
chmod 0640 /etc/otelcol-contrib/tls/client.key
```

`obenhub.env` stays `0600 root`: systemd reads `EnvironmentFile=` as root, so
the service user never needs to read it (it holds the monitoring password).

## 4. The environment file

Edit `/etc/otelcol-contrib/obenhub.env`. On the database host. The test changes the first five values below
(with a `sed` script on standard input, so the password is in no command line)
and keeps every other one of the example:

| Variable | Set it to | In the test |
| --- | --- | --- |
| `OBENHUB_GATEWAY_ENDPOINT` | `https://` plus an address given to `tls.sh`, and the gateway port | `https://10.0.0.11:61105` |
| `OBENHUB_PG_HOST` | the PostgreSQL host the Collector connects to | `127.0.0.1` |
| `OBENHUB_PG_PORT` | its port | `5433` |
| `OBENHUB_PG_PASSWORD` | `OTEL_MONITOR_PASSWORD` of step 2 | the generated password |
| `OBENHUB_PG_LOG_GLOB` | where your server writes jsonlog files (`log_directory` and the file name ending in `.json`; see "Settings on a server you already run"), or a path that matches nothing | `/nonexistent/postgresql-*.json` |
| `OBENHUB_PG_DATABASES` | a YAML list of the databases the receiver connects to: `postgres` and your application databases | `[postgres]` (the example's default, unchanged) |
| `OBENHUB_PG_SLOW_DATABASE` | the one database the slow tier reads (every 5 minutes), the one with your tables | `postgres` (unchanged) |
| `OBENHUB_PG_QUERY_FILE` | commented out in the example; on PostgreSQL 15 or 16 uncomment it and set `queries-pg15.yaml` or `queries-pg16.yaml`, else two queries fail with an SQL error on every scrape (why: `packs/postgresql/README.md`, "PostgreSQL version") | unset (the test runs 18) |

Leave `OBENHUB_PG_DATABASES` and `OBENHUB_PG_SLOW_DATABASE` at `postgres` and the Collector watches only that database:
the per-database metrics of the receiver, such as the ones behind
`PostgresDeadlocks`, come from the databases listed, and the slow-tier alerts
(`PostgresAutovacuumOff`, `PostgresAutovacuumBacklog`,
`PostgresAutovacuumTableDisabled`, `PostgresSequenceNearExhaustion`,
`PostgresInvalidIndex`) read the one slow database, where `postgres` usually
holds no tables and reports zeros (`packs/postgresql/otelcol.yaml`, comments of
`databases:` and of `sql_query/obenhub-postgresql-slow`;
`packs/postgresql/README.md`, "Slow tier"). The slow tier reads one database per
receiver block; a second database needs a copied block (same README), see "A
second slow-tier database" below. The test has no application database, so it
leaves both unchanged.

A default Debian cluster writes plain stderr lines to
`/var/log/postgresql/postgresql-18-vmtest.log` (`log_destination` is `stderr`,
`pg_lsclusters` shows the file), not jsonlog, so the test collects no
PostgreSQL log; see "What changes on the database" for what jsonlog needs.

The unchanged defaults the test relies on: namespace `obenhub`, collector
instance `otelcol-host-1`, host instance `host-1`, PostgreSQL instance `pg-1` in
cluster `main`, user `otel_monitor`, databases `[postgres]` (change them, see above),
`OBENHUB_PG_SSLMODE=disable`, the journal units `[postgresql, otelcol-contrib]`
and the storage directory `/var/lib/otelcol-contrib/obenhub`. The namespace, the
collector instance, the PostgreSQL instance and the cluster name are the ones
`deploy/compose/inventory.yml` expects (its header says: one host Collector
`otelcol-host-1` collecting `pg-1` of cluster `main`); that file lists what the
alerts expect to see, so a Collector or database you add must be added there too
(then `docker compose up -d --force-recreate vmalert`: the file is a single-file
bind mount, and an editor replaces it, so vmalert would keep the old one). The other variables and
what they mean are in `packs/<pack>/README.md`, "Collector fragment".

A further host on the same backend needs its own identity: give
`OBENHUB_COLLECTOR_INSTANCE_ID`, `OBENHUB_HOST_INSTANCE_ID` and
`OBENHUB_PG_INSTANCE_ID` values no other host uses, and `OBENHUB_CLUSTER_NAME`
too when it is another cluster. They set `service.instance.id` on the Collector's
own series (`packs/collector/otelcol.yaml`), on the host series
(`packs/host/otelcol.yaml`) and on the PostgreSQL series
(`packs/postgresql/otelcol.yaml`, which also sets `obenhub.cluster.name`); with
the example's values the Collector and PostgreSQL series of two hosts carry the
same labels, and their host series share `service.instance.id` (only
`host.name` differs). Add each new Collector and database to `inventory.yml` as
above; the file's header shows the form. An agent install trial on Oracle Linux 9.9 with PGDG PostgreSQL 16, 2026-12-19 added a
second host this way.

`OBENHUB_HOST_JOURNAL_UNITS` is passed unchanged to the `units:` option of the
`journald` receiver (`packs/host/otelcol.yaml`, `journald/obenhub-host-units`).
Debian runs a cluster as an instance of the template unit
`postgresql@.service` (the test's cluster is `postgresql@18-vmtest`; the unit
name comes from the cluster name). Add the unit of your cluster to the list
(`[postgresql, postgresql@18-main, otelcol-contrib]`). `journalctl -u` does
not match a template instance by its prefix: on systemd 255 (checked on the
obenhub build host, 2026-12-02) `-u user` returns nothing for
`user@1000.service`, while `-u user@1000` and `-u 'user@*'` return its
records. That the receiver hands each entry to `journalctl --unit` is an
assumption from the upstream receiver, not checked here, and the test reads
only the Collector's own unit. On a PGDG RPM the unit is `postgresql-<v>` (see
"Settings on a server you already run"): `[postgresql-16, otelcol-contrib]`.

## 5. The unit

On the database host. No unit of our own: the package's takes the `--config` arguments from its
`OTELCOL_OPTIONS` and the obenhub variables from a drop-in. The order matters
(the TLS overlay comes last, because it replaces the self-telemetry reader of the
collector pack; add the `otelcol.yaml` of `pgbouncer`, `patroni`, `etcd` or
`pgbackrest` before it). This is `deploy/README.md`, "Host Collector", as
options of the service:

```sh
sed -i 's#^OTELCOL_OPTIONS=.*#OTELCOL_OPTIONS="--config=/etc/otelcol-contrib/packs/otelcol-base.yaml --config=/etc/otelcol-contrib/packs/collector/otelcol.yaml --config=/etc/otelcol-contrib/packs/host/otelcol.yaml --config=/etc/otelcol-contrib/packs/postgresql/otelcol.yaml --config=/etc/otelcol-contrib/otelcol-tls.yaml"#' \
  /etc/otelcol-contrib/otelcol-contrib.conf
install -d /etc/systemd/system/otelcol-contrib.service.d
cat >/etc/systemd/system/otelcol-contrib.service.d/obenhub.conf <<'UNIT'
[Service]
EnvironmentFile=/etc/otelcol-contrib/obenhub.env
StateDirectory=otelcol-contrib
SupplementaryGroups=systemd-journal
UNIT
systemctl daemon-reload
```

When the Collector reads the server's log files, add their group to
`SupplementaryGroups=` (`systemd-journal postgres`; see "Logs of a server that
already logs").

The drop-in adds to the unit, it does not replace it (a second
`EnvironmentFile=` is read after the first):

- `EnvironmentFile=` the obenhub variables. systemd keeps the quotes of the
  example's two list values out of the value, as the test's run shows (the
  `[postgresql, otelcol-contrib]` journal list was accepted by the Collector).
- `StateDirectory=otelcol-contrib` makes `/var/lib/otelcol-contrib` owned by the
  service user. The base pack's file storage writes under
  `OBENHUB_STORAGE_DIR` (`/var/lib/otelcol-contrib/obenhub`, `create_directory:
  true`), and the `.deb` does not create `/var/lib/otelcol-contrib`; without the
  directive the service user could not create it under the root-owned `/var/lib`
  (reasoning, not run).
- `SupplementaryGroups=systemd-journal` lets the service user read the journal for
  the host pack's two `journald` receivers (units and kernel). The Oracle lab does
  the same (`lab/oracle/README.md`). The test shows that journal records of
  `otelcol-contrib.service` arrive; what happens without the group was not run
  (assumption: the receivers get nothing).

### A second slow-tier database

Two receivers with a pipeline each, copied from `sql_query/obenhub-postgresql-slow`
and `sql_query/obenhub-postgresql-sequences` (the names behind the sequence share)
in `packs/postgresql/otelcol.yaml`. Write it
with a quoted heredoc: an unquoted one expands `${env:...}` to nothing and the
Collector refuses to start (`'host' or 'datasource' must be specified`). Replace
`crm` with your database:

```sh
cat >/etc/otelcol-contrib/obenhub-slow-crm.yaml <<'YAML'
receivers:
  sql_query/obenhub-postgresql-slow-crm:
    driver: postgres
    host: ${env:OBENHUB_PG_HOST}
    port: ${env:OBENHUB_PG_PORT}
    database: crm
    username: ${env:OBENHUB_PG_USER}
    password: ${env:OBENHUB_PG_PASSWORD}
    additional_params:
      sslmode: ${env:OBENHUB_PG_SSLMODE}
      sslrootcert: ${env:OBENHUB_PG_CA_FILE}
    max_open_conn: 1
    collection_interval: 5m
    timeout: 60s
    queries: ${file:/etc/otelcol-contrib/packs/postgresql/queries-slow.yaml}
  sql_query/obenhub-postgresql-sequences-crm:
    driver: postgres
    host: ${env:OBENHUB_PG_HOST}
    port: ${env:OBENHUB_PG_PORT}
    database: crm
    username: ${env:OBENHUB_PG_USER}
    password: ${env:OBENHUB_PG_PASSWORD}
    additional_params:
      sslmode: ${env:OBENHUB_PG_SSLMODE}
      sslrootcert: ${env:OBENHUB_PG_CA_FILE}
    max_open_conn: 1
    collection_interval: 5m
    timeout: 60s
    queries: ${file:/etc/otelcol-contrib/packs/postgresql/queries-sequences.yaml}

service:
  pipelines:
    metrics/obenhub-postgresql-slow-crm:
      receivers: [sql_query/obenhub-postgresql-slow-crm]
      processors: [memory_limiter/obenhub, resource/obenhub-postgresql, batch/obenhub]
      exporters: [otlp_http/obenhub]
    logs/obenhub-postgresql-sequences-crm:
      receivers: [sql_query/obenhub-postgresql-sequences-crm]
      processors: [memory_limiter/obenhub, resource/obenhub-postgresql, batch/obenhub]
      exporters: [otlp_http/obenhub]
YAML
sed -i 's#--config=/etc/otelcol-contrib/otelcol-tls.yaml#--config=/etc/otelcol-contrib/obenhub-slow-crm.yaml &#' \
  /etc/otelcol-contrib/otelcol-contrib.conf
```

The `sed` puts the file before the TLS overlay, which stays last; run it once,
after the `OTELCOL_OPTIONS` line of step 5 exists. Add the database to the
`otel_monitor` line of `pg_hba.conf` too, else the server answers "no
pg_hba.conf entry".

## 6. Start it and look

On the database host:

```sh
systemctl restart otelcol-contrib
systemctl status otelcol-contrib
```

Then see [what you should see](index.md#4-what-you-should-see), on the backend
machine. The test also
reads the unit's `NRestarts` (it must be 0), counts the lines with "error" in the journal of this start of the unit
(`journalctl _SYSTEMD_INVOCATION_ID=...`; printed and recorded, not asserted) and
asks VictoriaLogs for the journal records of the Collector's own unit. On the
backend machine (VictoriaLogs listens on its `127.0.0.1`):

```sh
curl -fsS http://127.0.0.1:9428/select/logsql/query \
  --data-urlencode 'query=service.name:host service.instance.id:host-1 journald._SYSTEMD_UNIT:otelcol-contrib.service _time:30m | stats count() c'
```

The form is the one `lab/oracle/README.md` uses for the same field names.

To open Grafana (3000) and Alertmanager (9093) of a backend without a browser,
from your workstation (the ports are the defaults of `deploy/compose/.env`):

```sh
ssh -L 3000:127.0.0.1:3000 -L 9093:127.0.0.1:9093 <backend>
```

and browse `http://127.0.0.1:3000` and `http://127.0.0.1:9093`.

## 7. Remove the copy

On the database host, when step 6 works: the directory holds `client.key`, which
step 3 copied to `/etc/otelcol-contrib/tls/`.

```sh
rm -rf /tmp/obenhub-vm-test
```

(The test removes it in its teardown; see below.)

## What the test cleans up and what you keep

On exit the test stops the unit, runs `apt-get purge otelcol-contrib` (which
removes the two conffiles), removes `/etc/otelcol-contrib`,
`/var/lib/otelcol-contrib` and the drop-in directory, deletes the user and group
the package created, drops the cluster with `pg_dropcluster --stop 18 vmtest`,
removes `/tmp/obenhub-vm-test` and takes the compose project down. You are
installing for real, so you keep all of that; to stop the Collector on the
host: `systemctl disable --now otelcol-contrib`, and drop the `otel_monitor` role
if you want it gone.

## Run the test yourself

```sh
mise run --skip-tools deploy:vm-test
```

Without `--force` it refuses a target with leftovers (below); add `-- --force`
only after reading what it would move aside.

Needs Docker, `jq`, `curl`, `openssl` and `ssh` on the machine that runs it, and
an ssh target (`VM_TEST_TARGET`, default `pg-lab`) that is Debian or Ubuntu with
passwordless `sudo`, `postgresql-18` and `postgresql-common`, and that can reach
this machine on the gateway port at `VM_TEST_ADDR` (default `10.0.0.11`, the
address that goes into the certificate). It took about 20 minutes on 2026-11-27, before the host pack's
`for: 30m` rule raised the settle to 1920 s, so expect more than 35 minutes now
(not measured); it is not part of `mise run check`. It appends a line with `"test": "vm-test"` to
`deploy/results/runs.jsonl` and prints a final `vm-test: PASS in <n>s, ...` line;
set `VM_TEST_EVIDENCE=0` to skip the line. Before it changes anything on the
target it checks, read-only, and refuses (exit 2, no line) when the target
already has a cluster `18/vmtest` or `/etc/postgresql/18/vmtest`, a package
`otelcol-contrib`, a listener on port 5433, `/tmp/obenhub-vm-test`, or a
`<path>.vm-test-aside` of an earlier run; none of these is ever forced or
touched. A `/etc/otelcol-contrib`, `/var/lib/otelcol-contrib` or drop-in
directory that is there also refuses, unless `--force`: the test then moves it
to `<path>.vm-test-aside` and moves it back on exit (and fails the run, leaving
the aside, if the path exists again by then). A failed teardown fails the run
and its line.
