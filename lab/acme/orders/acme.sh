#!/usr/bin/env bash
# Acme Corp (a fictional company): the orders system on the running slice 1 lab.
#   acme.sh up|down|load-start|load-stop|status|incident-start|incident-stop
# up creates database orders_prod and role inventory_sync, seeds them and starts the load; down removes
# everything again. Needs the slice 1 lab (mise run lab:up) and lab/slice1/.env, or the same variables in the
# environment. The helpers (psql_quiet, forget_statements, pgb_console, wait_until, the suite lock) are those
# of the slice 1 scenarios.
# shellcheck disable=SC1091
set -uo pipefail

ACME_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$ACME_DIR/../../slice1/scenarios/lib.sh"

DB=orders_prod
SYNC_ROLE=inventory_sync
HOLDER_SLEEP=604803 # a week: keeps the input of inventory-sync 2.0 open; also how incident-stop finds that process
DIR=/tmp/acme       # in pg-primary: the scripts and logs of the load and of the stock sync
# the Collector that sends ops.change_log as log records (otelcol.yaml), on the network of slice 1
CHANGES_C=obenhub-acme-otelcol
CHANGES_NET=${PROJECT}_mon

die() { echo "acme: $*" >&2; exit 1; }
sql() { psql_quiet -d "$DB" "$@"; }
sql_admin() { psql_quiet -d postgres "$@"; }
db_exists() { [ "$(sql_admin -c "SELECT count(*) FROM pg_database WHERE datname = '$DB'")" = 1 ]; }
running() { docker exec "$1" pgrep -f "$2" >/dev/null; } # CONTAINER PATTERN
load_running() { running "$PRIMARY" " acme-load $DIR"; }
sync_running() { running "$PRIMARY" " acme-sync $DIR"; }
pgbench_running() { running "$PRIMARY" "^[^ ]*pgbench .*$DB"; }
load_gone() { ! load_running && ! pgbench_running; }
sync_gone() { ! sync_running; }
sync_sessions() { sql_admin -c "SELECT count(*) FROM pg_stat_activity WHERE datname = '$DB' AND application_name = '$SYNC_ROLE' AND ${1:-true}"; }
holder_idle() { [ "$(sync_sessions "state = 'idle in transaction'")" = 1 ]; }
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
    local f newest
    newest=$(newest_order) || return 1
    for f in "$ACME_DIR"/load/*.sql; do put "$f" || return 1; done
    docker exec "$PRIMARY" rm -f "$DIR/load.stop" || return 1
    # pgbench is in the server image, not in the PgBouncer one: it runs in pg-primary and connects to PgBouncer over
    # the network. The password is read from stdin, not argv; pgbench is restarted every 5 minutes with the rate of
    # the hour (UTC).
    printf '%s\n' "$APP_PASSWORD" | setsid -f docker exec -i "$PRIMARY" sh -c '
      IFS= read -r PGPASSWORD; export PGPASSWORD PGAPPNAME=order_api
      cd "$1" || exit 1
      while [ ! -e load.stop ]; do
        case $(date -u +%H) in
          0[0-5]) rate=5 ;; 06) rate=10 ;; 07) rate=15 ;; 08) rate=22 ;; 09 | 10 | 11) rate=30 ;; 12) rate=25 ;;
          13 | 14 | 15 | 16) rate=28 ;; 17) rate=24 ;; 18 | 19) rate=18 ;; 20 | 21) rate=12 ;; *) rate=7 ;;
        esac
        echo "$(date -u +%FT%TZ) rate $rate/s" >>load.log
        pgbench -n -h pgbouncer -p 6432 -U app -c 8 -j 1 -T 300 -R "$rate" -L 2000 -P 10 \
          -f place-order.sql@40 -f read-order.sql@30 -f stock-lookup.sql@28 -f report.sql@2 "$2" >>load.log 2>&1
        sleep 1
      done' acme-load "$DIR" "$DB" >/dev/null 2>&1 9>&-
    # with inventory-sync 2.0 still open no order can be placed, so only the client is checked then
    if holder_idle; then wait_until 30 "pgbench running" pgbench_running; else wait_until 60 "the first order placed" order_after "$newest"; fi \
      || { docker exec "$PRIMARY" tail -n 5 "$DIR/load.log" >&2; load_stop; return 1; }
  fi
  sync_start
}

# starts the version of inventory-sync that the change log names, over the container's socket
sync_start() {
  local v
  v=$(last_version) || return 1
  case "$v" in
    1.4) sync_start_14 ;;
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

# stops the 1.4 loop; load_stop also ends 2.0
sync_stop() {
  docker exec "$PRIMARY" sh -c 'mkdir -p "$1" && touch "$1/sync.stop"' sh "$DIR" || return 1
  wait_until 60 "the stock sync stopped" sync_gone
}

load_stop() {
  local rc=0
  docker exec "$PRIMARY" sh -c 'mkdir -p "$1" && touch "$1/load.stop"' sh "$DIR" || rc=1
  docker exec "$PRIMARY" pkill -f "^[^ ]*pgbench .*$DB"
  wait_until 60 "the load stopped" load_gone || rc=1
  sync_stop || rc=1
  holder_end || rc=1 # also without the database: the process that holds the input open may be left
  return "$rc"
}

# ends the input of inventory-sync 2.0: psql disconnects and the transaction rolls back by itself. Terminating
# the session is the fallback.
holder_end() {
  docker exec "$PRIMARY" pkill -f "^sleep $HOLDER_SLEEP\$"
  wait_until 30 "the $SYNC_ROLE session gone" no_sync_session && return 0
  sql_admin -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '$DB' AND application_name = '$SYNC_ROLE'" >/dev/null || return 1
  wait_until 30 "the $SYNC_ROLE session terminated" no_sync_session
}

change_log() { # VERSION SUMMARY AUTHOR LINK
  sql -v v="$1" -v s="$2" -v a="$3" -v l="$4" <<'SQL' >/dev/null
INSERT INTO ops.change_log (component, version, summary, author, link) VALUES ('inventory-sync', :'v', :'s', :'a', :'l');
SQL
}
last_version() { sql -c "SELECT version FROM ops.change_log WHERE component = 'inventory-sync' ORDER BY applied_at DESC, id DESC LIMIT 1"; }

incident_start() {
  db_exists || die "database $DB does not exist: acme.sh up"
  if [ "$(last_version)" = 2.0 ]; then
    ! holder_idle || die "inventory-sync 2.0 is already running"
  else
    change_log 2.0 "Stock sync applies the whole update in one transaction and confirms it with the supplier before committing." \
      "mira.kaya (warehouse team)" "changes/inventory-sync-2.0.sql" || return 1
  fi
  sync_stop || return 1
  sync_start
}

incident_stop() {
  db_exists || die "database $DB does not exist: acme.sh up"
  holder_end || return 1
  if [ "$(last_version)" = 2.0 ]; then
    change_log 1.4 "Rolled back from 2.0 to 1.4." "deniz.aydin (warehouse team)" "changes/inventory-sync-1.4.sql" || return 1
  fi
  sync_start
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
changes_interrupted() {
  trap '' INT TERM HUP
  changes_remove
  log "interrupted: the change Collector is removed; run up again"
  exit 130
}
# (re)created on every up, so that it runs this checkout's configuration; the image is slice 1's Collector's
changes_start() {
  local image since
  image=$(dc config --format json | jq -r '.services.otelcol.image // empty') || return 1
  [ -n "$image" ] || { log "no otelcol image in compose.yaml"; return 1; }
  changes_remove || return 1
  since=$(now_ts)
  trap changes_interrupted INT TERM HUP
  # -e takes the name only: the password is not on the command line
  OTEL_MONITOR_PASSWORD="$OTEL_MONITOR_PASSWORD" docker run -d --name "$CHANGES_C" --network "$CHANGES_NET" \
    --restart unless-stopped --memory 128m -e OTEL_MONITOR_PASSWORD \
    -v "$ACME_DIR/otelcol.yaml:/etc/otelcol/config.yaml:ro" "$image" --config=/etc/otelcol/config.yaml >/dev/null \
    && wait_until 90 "a heartbeat of $CHANGES_C in VictoriaLogs" changes_arrived "$since"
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
  sql <"$ACME_DIR/schema.sql" >/dev/null || return 1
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
  changes_start || { log "the change records are not collected"; return 1; }
  log "up: database $DB, load running, change records collected"
}

down() {
  local rc=0 oid
  changes_remove || rc=1 # first: it needs neither the lab nor the database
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
    docker exec "$PRIMARY" tail -n 3 "$DIR/load.log"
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
  incident-start) need_lab; incident_start ;;
  incident-stop) need_lab; incident_stop ;;
  *) echo "usage: $0 up|down|load-start|load-stop|status|incident-start|incident-stop" >&2; exit 2 ;;
esac
