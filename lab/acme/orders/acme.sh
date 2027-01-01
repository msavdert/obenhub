#!/usr/bin/env bash
# Acme Corp (a fictional company): the orders system on the running slice 1 lab.
#   acme.sh up|down|load-start|load-stop|status|incident-start [VARIANT]|incident-stop|incident-forget
# up creates database orders_prod and role inventory_sync, seeds them and starts the load; down removes
# everything again. Needs the slice 1 lab (mise run lab:up) and lab/slice1/.env, or the same variables in the
# environment. The helpers (psql_quiet, forget_statements, pgb_console, wait_until, the suite lock) are those
# of the slice 1 scenarios.
# VARIANT of incident-start is full (default), terse, decoy or innocent (README.md). Its name is written into
# nothing that the lab's logs, sessions or tables show. INCIDENT_GAP (seconds, 180) separates the two steps of decoy
# and innocent.
# shellcheck disable=SC1091
set -uo pipefail

ACME_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$ACME_DIR/../../slice1/scenarios/lib.sh"

DB=orders_prod
SYNC_ROLE=inventory_sync
HOLDER_SLEEP=604803 # a week: keeps the input of an open transaction open; also how incident-stop finds that process
INCIDENT_GAP=${INCIDENT_GAP:-180}
DIR=/tmp/acme       # in pg-primary: the script and log of the stock sync
# the load: a container of its own that stands in for the order application (order-api.sh), and the volume of its
# request log, which the Collector below reads
APP_C=obenhub-acme-order-api
APP_VOL=obenhub-acme-requests
# the Collector that sends ops.change_log as log records, the request log as a metric and the signals of the
# database (otelcol.yaml), on the network of slice 1
CHANGES_C=obenhub-acme-otelcol
CHANGES_NET=${PROJECT}_mon
PG_PACK=$(cd "$ACME_DIR/../../../packs/postgresql" && pwd)

die() { echo "acme: $*" >&2; exit 1; }
sql() { psql_quiet -d "$DB" "$@"; }
sql_admin() { psql_quiet -d postgres "$@"; }
db_exists() { [ "$(sql_admin -c "SELECT count(*) FROM pg_database WHERE datname = '$DB'")" = 1 ]; }
running() { docker exec "$1" pgrep -f "$2" >/dev/null; } # CONTAINER PATTERN
load_running() { [ "$(docker inspect -f '{{.State.Status}}' "$APP_C" 2>/dev/null)" = running ]; }
sync_running() { running "$PRIMARY" " acme-sync $DIR"; }
pgbench_running() { running "$APP_C" "^[^ ]*pgbench .*$DB"; }
sync_gone() { ! sync_running; }
sync_sessions() { sql_admin -c "SELECT count(*) FROM pg_stat_activity WHERE datname = '$DB' AND application_name = '$SYNC_ROLE' AND ${1:-true}"; }
holder_idle() { [ "$(sync_sessions "state = 'idle in transaction'")" = 1 ]; }
holder_running() { running "$PRIMARY" "^sleep $HOLDER_SLEEP\$"; }
# a person's psql as superuser that sits in a transaction
count_idle() {
  [ "$(sql_admin -c "SELECT count(*) FROM pg_stat_activity WHERE datname = '$DB' AND usename = 'postgres' AND application_name = 'psql' AND state = 'idle in transaction'")" = 1 ]
}
# the sessions that an incident may hold a transaction open with: inventory-sync's, a person's psql in a
# transaction, and whoever else has been idle in one for 10 seconds
HELD="application_name = '$SYNC_ROLE' OR application_name = 'psql' AND xact_start IS NOT NULL
  OR state LIKE 'idle in transaction%' AND state_change < now() - interval '10 seconds'"
no_held_session() { [ "$(sql_admin -c "SELECT count(*) FROM pg_stat_activity WHERE datname = '$DB' AND ($HELD)")" = 0 ]; }
seeded() { [ "$(sql -c "SELECT count(*) FROM ops.history_import")" = 1 ]; }
newest_order() { sql -c "SELECT coalesce(max(id), 0) FROM orders"; }
order_after() { local n; n=$(newest_order) && [ "${n:-0}" -gt "$1" ]; }
no_sync_session() { [ "$(sync_sessions)" = 0 ]; }
served() { pgb_console "SHOW DATABASES" | awk -F'|' -v d="$DB" '$1 == d { f = 1 } END { exit !f }'; }

need_lab() {
  local c
  for c in "$PRIMARY" "$PGBOUNCER"; do
    [ "$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null)" = true ] || die "container $c is not running: mise run lab:up"
  done
}
need_passwords() { [ -n "${APP_PASSWORD:-}" ] && [ -n "${OTEL_MONITOR_PASSWORD:-}" ] || die "passwords missing: mise run lab:up writes lab/slice1/.env"; }

# put FILE: copy FILE to DIR in pg-primary
put() { docker exec -i "$PRIMARY" sh -c 'mkdir -p "$1" && cat >"$1/$2"' sh "$DIR" "${1##*/}" <"$1"; }

load_start() {
  need_passwords
  db_exists || die "database $DB does not exist: acme.sh up"
  seeded || die "the history in $DB is incomplete: acme.sh up"
  served || die "PgBouncer does not serve $DB: acme.sh up"
  if ! load_running; then
    local newest
    newest=$(newest_order) || return 1
    app_start || return 1
    # with a transaction of an incident still open no order can be placed, so only the client is checked then
    if holder_idle || count_idle; then wait_until 30 "pgbench running" pgbench_running; else wait_until 60 "the first order placed" order_after "$newest"; fi \
      || { docker logs --tail 5 "$APP_C" >&2; load_stop; return 1; }
  fi
  sync_start
}

# (re)creates the load container, with this checkout's scripts. pgbench is in the server image, not in the PgBouncer
# one. -e takes the name only: the password is not on the command line and not in a log
app_start() {
  local image
  image=$(dc config --format json | jq -r '.services["pg-primary"].image // empty') || return 1
  [ -n "$image" ] || { log "no pg-primary image in compose.yaml"; return 1; }
  app_remove || return 1
  PGPASSWORD="$APP_PASSWORD" docker create --name "$APP_C" --network "$CHANGES_NET" --memory 128m \
    --log-opt max-size=1m --log-opt max-file=2 -e PGPASSWORD -e PGAPPNAME=order_api \
    -v "$APP_VOL:/var/log/order-api" --entrypoint bash "$image" /order-api.sh run "$DB" >/dev/null || return 1
  if ! { docker cp "$ACME_DIR/load" "$APP_C:/load" >/dev/null \
    && docker cp "$ACME_DIR/order-api.sh" "$APP_C:/order-api.sh" >/dev/null \
    && docker start "$APP_C" >/dev/null; }; then
    app_remove
    return 1
  fi
}
# pgbench ends on the signal and its connections close, so that PgBouncer sees them go
app_remove() {
  docker container inspect "$APP_C" >/dev/null 2>&1 || return 0
  docker stop -t 30 "$APP_C" >/dev/null && docker rm "$APP_C" >/dev/null
}

# starts the version of inventory-sync that the change log names, over the container's socket
sync_start() {
  local v
  v=$(last_version) || return 1
  case "$v" in
    1.4 | 1.5) sync_start_14 ;; # 1.5 changed what the job writes to its log: its statements are those of 1.4
    2.0) sync_start_20 ;;
    *) log "unknown inventory-sync version in the change log: '$v'"; return 1 ;;
  esac
}

# 1.4 runs every minute
sync_start_14() {
  if sync_running; then return 0; fi
  put "$ACME_DIR/changes/inventory-sync-1.4.sql" || return 1
  docker exec "$PRIMARY" rm -f "$DIR/sync.stop" || return 1
  setsid -f docker exec "$PRIMARY" sh -c '
    cd "$1" || exit 1
    while [ ! -e sync.stop ]; do
      PGAPPNAME=$3 psql -U "$3" -d "$2" -X -q -v ON_ERROR_STOP=1 -f inventory-sync-1.4.sql >>sync.log 2>&1
      i=0
      while [ "$i" -lt 60 ] && [ ! -e sync.stop ]; do sleep 1; i=$((i + 1)); done
    done' acme-sync "$DIR" "$DB" "$SYNC_ROLE" >/dev/null 2>&1 9>&-
  wait_until 30 "the stock sync running" sync_running
}

# 2.0 stays open in its transaction until holder_end
sync_start_20() {
  # a session that still waits for its row locks counts as started
  if no_sync_session; then
    setsid -f sh -c '
      docker exec -i -e PGAPPNAME="$4" "$2" sh -c "{ cat; exec sleep $5; } | psql -U $4 -d $3 -X -q -v ON_ERROR_STOP=1" <"$1"
    ' acme "$ACME_DIR/changes/inventory-sync-2.0.sql" "$PRIMARY" "$DB" "$SYNC_ROLE" "$HOLDER_SLEEP" >/dev/null 2>&1 9>&-
  fi
  wait_until 30 "inventory-sync 2.0 idle in its transaction" holder_idle
}

# a person's stock count in psql that is never committed
stock_count_start() {
  setsid -f sh -c '
    docker exec -i "$1" sh -c "{ cat; exec sleep $3; } | psql -U postgres -d $2 -X -q -v ON_ERROR_STOP=1" <"$4"
  ' acme "$PRIMARY" "$DB" "$HOLDER_SLEEP" "$ACME_DIR/stock-count.sql" >/dev/null 2>&1 9>&-
  wait_until 30 "the stock count idle in its transaction" count_idle
}

# stops the 1.4 loop; load_stop also ends 2.0
sync_stop() {
  docker exec "$PRIMARY" sh -c 'mkdir -p "$1" && touch "$1/sync.stop"' sh "$DIR" || return 1
  wait_until 60 "the stock sync stopped" sync_gone
}

load_stop() {
  local rc=0
  app_remove || rc=1
  holder_end || rc=1 # before the sync: the job may wait for it. Also without the database: the process may be left
  sync_stop || rc=1
  return "$rc"
}

# ends the input of the open transaction: psql disconnects and it rolls back by itself. Terminating the sessions
# is the fallback.
holder_end() {
  docker exec "$PRIMARY" pkill -f "^sleep $HOLDER_SLEEP\$"
  wait_until 30 "no session holding a transaction" no_held_session && return 0
  sql_admin -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '$DB' AND ($HELD)" >/dev/null || return 1
  wait_until 30 "the sessions holding a transaction terminated" no_held_session
}

change_log() { # COMPONENT VERSION SUMMARY AUTHOR LINK
  sql -v c="$1" -v v="$2" -v s="$3" -v a="$4" -v l="$5" <<'SQL' >/dev/null
INSERT INTO ops.change_log (component, version, summary, author, link) VALUES (:'c', :'v', :'s', :'a', :'l');
SQL
}
last_version() { sql -c "SELECT version FROM ops.change_log WHERE component = 'inventory-sync' ORDER BY applied_at DESC, id DESC LIMIT 1"; }

# marks, in the container, that an incident has begun and was not stopped: also between its two steps
incident_mark() { docker exec "$PRIMARY" sh -c 'mkdir -p "$1" && touch "$1/open"' sh "$DIR"; }
incident_open() { docker exec "$PRIMARY" test -e "$DIR/open"; }

deploy_20() { # SUMMARY
  change_log inventory-sync 2.0 "$1" "mira.kaya (warehouse team)" "changes/inventory-sync-2.0.sql"
}

incident_start() { # VARIANT
  local variant=$1 version summary
  summary="Stock sync applies the whole update in one transaction and confirms it with the supplier before committing."
  case "$variant" in
    full | innocent) ;;
    terse | decoy) summary="Version 2.0." ;;
    *) die "VARIANT is full, terse, decoy or innocent, not $variant" ;;
  esac
  db_exists || die "database $DB does not exist: acme.sh up"
  version=$(last_version) || return 1
  if incident_open || holder_running || holder_idle || count_idle; then
    die "an incident is already running, or was not stopped: acme.sh incident-stop"
  fi
  if [ "$variant" = innocent ]; then
    # a change that has nothing to do with what follows, then a person's session holds the rows
    [ "$version" != 2.0 ] || die "the change log is at inventory-sync 2.0: acme.sh incident-stop first"
    incident_mark || return 1
    change_log inventory-sync 1.5 "Writes its log in the new JSON format." "mira.kaya (warehouse team)" \
      "changes/inventory-sync-1.5.sql" || return 1
    sync_stop && sync_start || return 1
    sleep "$INCIDENT_GAP" || return 1
    stock_count_start
    return
  fi
  incident_mark || return 1
  if [ "$version" != 2.0 ]; then
    if [ "$variant" = decoy ]; then
      change_log order-api 3.7.1 "Order placement locks the stock rows of the order before it checks them." \
        "jonas.weber (checkout team)" "releases/order-api-3.7.1" || return 1
      sleep "$INCIDENT_GAP" || return 1
    fi
    deploy_20 "$summary" || return 1
  fi
  sync_stop || return 1
  sync_start
}

incident_stop() {
  db_exists || die "database $DB does not exist: acme.sh up"
  holder_end || return 1
  if [ "$(last_version)" = 2.0 ]; then
    change_log inventory-sync 1.4 "Rolled back from 2.0 to 1.4." "deniz.aydin (warehouse team)" \
      "changes/inventory-sync-1.4.sql" || return 1
  fi
  sync_start || return 1
  docker exec "$PRIMARY" rm -f "$DIR/open"
}

# Removes the change records of the incidents: the change table is made anew with its first row only. Not a DELETE:
# pg_stat_all_tables, which any role reads, would count the rows, and a reset of its counters leaves the time of the
# reset there (PostgreSQL 19). VictoriaLogs keeps the copies the change Collector sent.
incident_forget() {
  local table
  db_exists || die "database $DB does not exist: acme.sh up"
  if incident_open || holder_running || holder_idle || count_idle || [ "$(last_version)" = 2.0 ]; then
    die "an incident is running: acme.sh incident-stop first"
  fi
  table=$(<"$ACME_DIR/change-log.sql") && [ -n "$table" ] || return 1 # read first: no COMMIT of the DROP alone
  printf '%s\n' 'BEGIN; DROP TABLE ops.change_log;' "$table" 'COMMIT;' | sql >/dev/null || return 1
  log "forgotten: the change records of the incidents are removed from ops.change_log"
}

# Ctrl-C ends docker exec, not the psql it started in the container
seed_end() { sql_admin -c "SELECT pg_terminate_backend(pid, 10000) FROM pg_stat_activity WHERE datname = '$DB' AND application_name = 'history_import'" >/dev/null; }
interrupted() {
  trap '' INT TERM HUP
  seed_end # before the message, which fails when the reader of a pipe has gone
  log "interrupted: the seed session is ended; run up again to continue"
  exit 130
}

# Status, not Running: a container that keeps restarting counts as running there
changes_running() { [ "$(docker inspect -f '{{.State.Status}}' "$CHANGES_C" 2>/dev/null)" = running ]; }
# a heartbeat that VictoriaLogs received since SINCE (a change record is sent only for a change of the last 48 hours)
changes_arrived() { [ "$(vl_count "_time:>$1 obenhub.cluster.name:=slice1 obenhub.change.heartbeat:*")" -ge 1 ]; }
# a series of the request metric with a sample after SINCE_EPOCH
requests_arrived() {
  local n
  n=$(vm_query "count(tlast_over_time({\"http.server.request.duration_count\",\"obenhub.cluster.name\"=\"slice1\"}[2m]) > $1)") && [ "${n:-0}" -ge 1 ]
}
# after SINCE_EPOCH a sample of both receivers of the database: the size from postgresql, autovacuum from the slow
# queries, whose heartbeat is not sent (otelcol.yaml). slice1's Collector sends neither for this database.
database_arrived() {
  local n
  n=$(vm_query "count(tlast_over_time({__name__=~\"postgresql[.](db_size|autovacuum[.]enabled)\",\"postgresql.database.name\"=\"$DB\",\"obenhub.cluster.name\"=\"slice1\"}[2m]) > $1)") && [ "${n:-0}" -ge 2 ]
}
changes_interrupted() {
  trap '' INT TERM HUP
  changes_remove
  log "interrupted: the change Collector is removed; run up again"
  exit 130
}
# (re)created on every up, so that it runs this checkout's configuration; the image is slice 1's Collector's
changes_start() {
  local image since sent
  image=$(dc config --format json | jq -r '.services.otelcol.image // empty') || return 1
  [ -n "$image" ] || { log "no otelcol image in compose.yaml"; return 1; }
  changes_remove || return 1
  since=$(now_ts)
  sent=$(date +%s)
  trap changes_interrupted INT TERM HUP
  # no request series is asked for while an incident holds rows: all requests may hang by then
  # -e takes the name only: the password is not on the command line
  OTEL_MONITOR_PASSWORD="$OTEL_MONITOR_PASSWORD" docker run -d --name "$CHANGES_C" --network "$CHANGES_NET" \
    --restart unless-stopped --memory 256m -e OTEL_MONITOR_PASSWORD -v "$APP_VOL:/var/log/order-api:ro" \
    -v "$ACME_DIR/otelcol.yaml:/etc/otelcol/config.yaml:ro" \
    -v "$PG_PACK/queries-slow.yaml:/etc/otelcol/packs/postgresql/queries-slow.yaml:ro" \
    -v "$PG_PACK/queries-sequences.yaml:/etc/otelcol/packs/postgresql/queries-sequences.yaml:ro" \
    "$image" --config=/etc/otelcol/config.yaml >/dev/null \
    && wait_until 90 "a heartbeat of $CHANGES_C in VictoriaLogs" changes_arrived "$since" \
    && wait_until 90 "the series of $DB from $CHANGES_C in VictoriaMetrics" database_arrived "$sent" \
    && { holder_idle || count_idle || wait_until 90 "a request series of $CHANGES_C in VictoriaMetrics" requests_arrived "$sent"; }
  local rc=$?
  if [ "$rc" != 0 ]; then
    docker logs --tail 20 "$CHANGES_C" >&2
    changes_remove # a Collector that does not deliver is not left behind
  fi
  trap - INT TERM HUP
  return "$rc"
}
changes_remove() {
  docker inspect "$CHANGES_C" >/dev/null 2>&1 || return 0
  docker rm -f -v "$CHANGES_C" >/dev/null
}

up() {
  need_lab
  need_passwords
  # the suite lock is held while this runs, so that no scenario starts in the middle of it
  lock_acquire acme || die "another lab run holds $SUITE_LOCK_FILE: not starting"
  if ! served; then
    log "PgBouncer does not serve $DB: recreating it with this checkout's configuration"
    dc up -d --no-deps --force-recreate --wait pgbouncer || return 1
    wait_until 30 "PgBouncer serving $DB" served || return 1
  fi
  [ "$(sql_admin -c "SELECT count(*) FROM pg_roles WHERE rolname = '$SYNC_ROLE'")" = 1 ] \
    || sql_admin -c "CREATE ROLE $SYNC_ROLE LOGIN" >/dev/null || return 1
  db_exists || sql_admin -c "CREATE DATABASE $DB" >/dev/null || return 1
  sql <"$ACME_DIR/schema.sql" >/dev/null && sql <"$ACME_DIR/change-log.sql" >/dev/null || return 1
  if ! seeded; then
    log "seeding $DB"
    trap interrupted INT TERM HUP
    seed_end || return 1
    # in the background, so that a signal is handled at once and not when psql ends
    sql <"$ACME_DIR/seed.sql" >/dev/null &
    wait $! || return 1
    seeded || { log "the seed did not finish"; return 1; }
    trap - INT TERM HUP
  fi
  load_start || return 1
  changes_start || { log "the change records, the database's signals and the request metric are not collected"; return 1; }
  log "up: database $DB, load running, change records, database signals and request metric collected"
}

down() {
  local rc=0 oid
  changes_remove || rc=1 # first: these need neither the lab nor the database
  app_remove || rc=1
  docker volume rm -f "$APP_VOL" >/dev/null || rc=1
  need_lab
  load_stop || rc=1
  oid=$(sql_admin -c "SELECT oid FROM pg_database WHERE datname = '$DB'") || rc=1
  sql_admin -c "DROP DATABASE IF EXISTS $DB WITH (FORCE)" >/dev/null || rc=1
  sql_admin -c "DROP ROLE IF EXISTS $SYNC_ROLE" >/dev/null || rc=1
  sql_admin -c "SELECT count(pg_stat_statements_reset(userid, dbid, queryid)) FROM pg_stat_statements WHERE dbid = ${oid:-0}" >/dev/null || rc=1
  forget_statements "$DB|$SYNC_ROLE" || rc=1
  docker exec "$PRIMARY" rm -rf "$DIR" || rc=1
  [ "$rc" = 0 ] && log "down: database $DB and role $SYNC_ROLE removed"
  return "$rc"
}

status() {
  if changes_running; then echo "change records: $CHANGES_C running"; else echo "change records: stopped"; fi
  need_lab
  if ! db_exists; then echo "down: no database $DB"; return 0; fi
  echo "database $DB: $(sql -c "SELECT pg_size_pretty(pg_database_size(current_database()))")"
  if ! load_running; then echo "load: stopped"; else
    if pgbench_running; then echo "load: running"; else echo "load: failing, pgbench is not running"; fi
    docker logs --tail 3 "$APP_C" 2>&1
  fi
  if sync_running; then echo "inventory-sync 1.4: running every minute"; else echo "inventory-sync 1.4: stopped"; fi
  echo "inventory_sync sessions idle in a transaction: $(sync_sessions "state = 'idle in transaction'")"
  echo "orders in the last minute: $(sql -c "SELECT count(*) FROM orders WHERE created_at > now() - interval '1 minute'")"
  echo "change log:"
  sql -F ' | ' -c "SELECT to_char(applied_at AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI'), component, version, author FROM ops.change_log ORDER BY applied_at DESC, id DESC LIMIT 3"
}

case "${1:-}" in
  up) up ;;
  down) down ;;
  load-start) need_lab; load_start ;;
  load-stop) need_lab; load_stop ;;
  status) status ;;
  incident-start) need_lab; incident_start "${2:-full}" ;;
  incident-stop) need_lab; incident_stop ;;
  incident-forget) need_lab; incident_forget ;;
  *) echo "usage: $0 up|down|load-start|load-stop|status|incident-start [full|terse|decoy|innocent]|incident-stop|incident-forget" >&2; exit 2 ;;
esac
