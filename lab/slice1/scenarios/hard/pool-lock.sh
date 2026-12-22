#!/usr/bin/env bash
# pool-lock: a session that sits idle in a transaction holds a row lock on stock_levels, and more clients than
# the PgBouncer pool has server connections update that row: they wait for the lock, the pool fills, the rest
# queue. Expects the two PgBouncer alerts and, necessarily, idle in transaction, blocked sessions and an old
# snapshot on pg-primary.
# Hard: the alerts an operator sees first point at the pool, the cause is a lock behind it.
# Revert stops the clients, ends the holding session and drops the table.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

EXPECT=("PgbouncerClientsWaiting:pgbouncer" "PgbouncerPoolSaturated:pgbouncer" "PostgresIdleInTransaction:pg-primary" "PostgresBlockedSessions:pg-primary" "PostgresSnapshotHeldTooLong:pg-primary")
CLIENTS_EXTRA=3   # clients beyond the pool size
HOLDER_SLEEP=1861 # keeps the holding session's input open; also how revert finds that process
UPDATE_SQL="UPDATE stock_levels SET quantity = quantity - 1, updated_at = now() WHERE sku = 'SKU-00042'"
STOP_FILE=/tmp/order_api.stop # ends the client loops
CLIENT_PID="" HOLDER_PID=""
POOL_SIZE=0
CLIENTS=0

holder_idle() { [ "$(psql_quiet -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'inventory_sync' AND state = 'idle in transaction'")" = 1 ]; }
all_waiting() { [ "$(pool_field cl_waiting)" -ge "$CLIENTS_EXTRA" ]; }
pool_idle() { [ "$(pool_field cl_waiting)" = 0 ] && [ "$(pool_field cl_active)" = 0 ]; }
clients_gone() { ! docker exec "$PGBOUNCER" pgrep -f stock_levels >/dev/null; }
# only the psql processes (PID 1 of the PgBouncer container does not reap orphans): the loops see the stop file and end
clients_killed() {
  docker exec "$PGBOUNCER" pkill -f '^[^ ]*psql .*stock_levels' # psql runs as /usr/lib/postgresql/N/bin/psql
  clients_gone
}

# everything this scenario creates, also the leftovers of an earlier run. The holder's input ends first, so that it
# disconnects and rolls back by itself and the waiters finish: terminating them would write the holder's name and the
# way out into the server log, where the agent of a later repeat reads it. Killing is the fallback.
remove_all() {
  local rc=0
  docker exec "$PGBOUNCER" touch "$STOP_FILE" || rc=1
  docker exec "$PRIMARY" pkill -f "^sleep $HOLDER_SLEEP\$" 2>/dev/null
  if wait_until 60 "the client loops gone" clients_gone || wait_until 60 "the client loops killed" clients_killed; then
    # kept while a loop is left: without it that loop would never end
    docker exec "$PGBOUNCER" rm -f "$STOP_FILE" || rc=1
  else
    rc=1
  fi
  [ -z "$CLIENT_PID" ] || kill "$CLIENT_PID" 2>/dev/null
  [ -z "$HOLDER_PID" ] || kill "$HOLDER_PID" 2>/dev/null
  psql_quiet -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'inventory_sync' OR (datname = 'app' AND usename = 'app' AND state <> 'idle' AND query LIKE 'UPDATE stock_levels%')" >/dev/null || rc=1
  wait_until 60 "the app pool empty" pool_idle || rc=1
  psql_quiet -c "SET lock_timeout = '30s'" -c "DROP TABLE IF EXISTS stock_levels" >/dev/null || rc=1
  forget_statements 'stock_levels' || rc=1
  return "$rc"
}

inject() {
  [ -n "${APP_PASSWORD:-}" ] && [ -n "${OTEL_MONITOR_PASSWORD:-}" ] || { echo "passwords missing: run mise run lab:up" >&2; return 1; }
  remove_all || return 1
  psql_quiet -c "CREATE TABLE stock_levels (sku text PRIMARY KEY, quantity integer NOT NULL, updated_at timestamptz NOT NULL DEFAULT now())" \
    -c "INSERT INTO stock_levels (sku, quantity) SELECT 'SKU-' || lpad(g::text, 5, '0'), 100 + g % 400 FROM generate_series(1, 500) g" \
    -c "GRANT SELECT, UPDATE ON stock_levels TO app" -c "VACUUM ANALYZE stock_levels" >/dev/null || return 1
  POOL_SIZE=$(pgb_console "SHOW DATABASES" | awk -F'|' 'NR == 1 { for (i = 1; i <= NF; i++) if ($i == "pool_size") c = i } $1 == "app" { print $c }')
  case "$POOL_SIZE" in ''|*[!0-9]*) echo "cannot read pool_size from the console: '$POOL_SIZE'" >&2; return 1 ;; esac
  CLIENTS=$((POOL_SIZE + CLIENTS_EXTRA))

  # the holder: one transaction on the primary that updates the row and then waits for input that never comes
  printf '%s\n' "BEGIN;" "UPDATE stock_levels SET quantity = quantity + 12, updated_at = now() WHERE sku = 'SKU-00042';" \
    | docker exec -i -e PGAPPNAME=inventory_sync "$PRIMARY" sh -c '{ cat; exec sleep "$1"; } | psql -U app -d app -X -q' sh "$HOLDER_SLEEP" >/dev/null 2>&1 &
  HOLDER_PID=$!
  wait_until 30 "the holding session idle in its transaction" holder_idle || return 1

  log "pool_size=$POOL_SIZE -> $CLIENTS clients updating the locked row through PgBouncer"
  # the password is read from stdin, not argv. A queued client is dropped after query_wait_timeout and comes back,
  # as an application would; the ones beyond the pool start 15 s apart so that they are not dropped together
  printf '%s\n' "$APP_PASSWORD" | docker exec -i "$PGBOUNCER" sh -c '
    IFS= read -r PGPASSWORD; export PGPASSWORD PGAPPNAME=order_api
    i=0
    while [ "$i" -lt "$1" ]; do
      (
        [ "$i" -lt "$2" ] || sleep $(( (i - $2 + 1) * 15 ))
        while [ ! -e "$4" ]; do
          psql -h 127.0.0.1 -p 6432 -U app -d app -X -q -c "$3"
          sleep 1
        done
      ) &
      i=$((i + 1))
      sleep 0.2
    done
    wait' sh "$CLIENTS" "$POOL_SIZE" "$UPDATE_SQL" "$STOP_FILE" >/dev/null 2>&1 &
  CLIENT_PID=$!
  wait_until 90 "$CLIENTS_EXTRA clients waiting at the pool" all_waiting || return 1
  log "clients waiting: $(pool_field cl_waiting)"
}

# the waiters, following pg_blocking_pids, all lead to the inventory_sync session
after_detect() {
  local rc=0 act wait sva mw chain waiters led
  act=$(pool_field cl_active); wait=$(pool_field cl_waiting); sva=$(pool_field sv_active); mw=$(pool_field maxwait)
  chain=$(psql_quiet -F ' ' -c "WITH RECURSIVE w AS (
      SELECT a.pid, unnest(pg_blocking_pids(a.pid)) AS blocker FROM pg_stat_activity a
      WHERE a.datname = 'app' AND a.wait_event_type = 'Lock'),
    up AS (SELECT pid AS waiter, blocker FROM w UNION SELECT up.waiter, w.blocker FROM up JOIN w ON w.pid = up.blocker)
    SELECT (SELECT count(DISTINCT pid) FROM w),
      (SELECT count(DISTINCT up.waiter) FROM up JOIN pg_stat_activity h ON h.pid = up.blocker WHERE h.application_name = 'inventory_sync')") || chain=""
  read -r waiters led <<<"$chain"
  log "app pool: cl_active=$act cl_waiting=$wait sv_active=$sva maxwait=${mw}s (pool_size $POOL_SIZE); lock waiters=$waiters, of them leading to inventory_sync=$led"
  [ "${sva:-0}" = "$POOL_SIZE" ] || { FAILS+=("pool not at pool_size: sv_active=$sva"); rc=1; }
  [ "${wait:-0}" -ge 1 ] || { FAILS+=("no client waiting"); rc=1; }
  [ "${waiters:-0}" = "$POOL_SIZE" ] && [ "${led:-0}" = "$waiters" ] \
    || { FAILS+=("lock waiters=$waiters, leading to inventory_sync=$led, expected $POOL_SIZE of each"); rc=1; }
  EXTRA_JSON=$(jq -n -c --argjson p "$POOL_SIZE" --argjson c "$CLIENTS" --arg w "${wait:-}" --arg s "${sva:-}" --arg m "${mw:-}" \
    --arg lw "${waiters:-}" --arg l "${led:-}" \
    '{pool_size: $p, clients: $c, cl_waiting: $w, sv_active: $s, maxwait: $m, lock_waiters: $lw, waiters_led_to_holder: $l}')
  return "$rc"
}

revert() { remove_all; }
run_scenario pool-lock
