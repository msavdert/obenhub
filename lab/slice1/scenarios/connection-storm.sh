#!/usr/bin/env bash
# Scenario connection-storm: what an application does that lost its pool. pgbench -C opens a new session for every transaction, as the app role to database app over TCP (so each one authenticates), rate limited to about 60 a second with 10 clients, far from PostgresConnectionSaturation. A storm at this hour yesterday or a week ago would keep the alert quiet, so it first waits (up to 90 minutes). Expect PostgresConnectionStorm for pg-primary. after_detect records the measured new sessions per second in app and the largest number of open client sessions seen. The password is read from stdin, not argv or env of docker. Revert stops the load.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresConnectionStorm:pg-primary")
APPNAME=obenhub-connection-storm
CLIENTS=10
RATE=${RATE:-60}   # new sessions per second, all clients together
MAX_LIMIT=$((RATE * 2 / 3))   # the scenario waits while five times the usual rate is above this many sessions a second
CLIENT_PID=""
PGB_LOG=""

# sessions ever established to database app
app_sessions_total() { psql_quiet -d postgres -c "SELECT sessions FROM pg_stat_database WHERE datname = 'app'"; }
storm_started() { local n; n=$(app_sessions_total) && [ "$n" -ge $((SESSIONS_BEFORE + 100)) ]; }
storm_gone() { [ "$(psql_quiet -d postgres -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = '$APPNAME'")" = 0 ]; }

# five times the usual rate as the rule sees it: the largest, over the cluster's instances, of the highest around this
# hour a day or a week ago and the average of the last day (vector(0): nothing collected at all)
threshold() {
  local r='sum by (service.instance.id) (rate({"postgresql.session.established","obenhub.cluster.name"="slice1"}[5m]))'
  vm_query "5 * (max(union($(usual_hours "max_over_time(" "$r"), label_set(avg_over_time(($r)[1d:5m] offset 10m), \"h\", \"average\"))) or vector(0))"
}

inject() {
  [ -n "${APP_PASSWORD:-}" ] || { echo "passwords missing: run mise run lab:up" >&2; return 1; }
  wait_usual_below "$MAX_LIMIT" "five times the usual new sessions a second" || return 1
  docker exec "$PRIMARY" sh -c "printf 'SELECT 1;\n' >/tmp/storm.sql" || return 1
  SESSIONS_BEFORE=$(app_sessions_total) || return 1
  PGB_LOG=$(mktemp)
  printf '%s\n' "$APP_PASSWORD" | docker exec -i -e PGAPPNAME="$APPNAME" "$PRIMARY" sh -c '
    IFS= read -r PGPASSWORD; export PGPASSWORD
    exec pgbench -n -C -c '"$CLIENTS"' -j '"$CLIENTS"' -R '"$RATE"' -T 1200 -f /tmp/storm.sql -h pg-primary -U app -d app' >"$PGB_LOG" 2>&1 &
  CLIENT_PID=$!
  if ! wait_until 60 "100 new sessions in database app" storm_started; then
    echo "pgbench opens no sessions: $(tail -n 3 "$PGB_LOG")" >&2
    return 1
  fi
  log "pgbench running: $CLIENTS clients, a new session per transaction, $RATE a second"
}

after_detect() {
  local rc=0 first last t0 t1 per_s n i maxopen=0
  first=$(app_sessions_total) || return 1
  t0=$(date +%s.%N)
  for i in $(seq 1 30); do
    # the session that reads is not counted
    n=$(psql_quiet -d postgres -c "SELECT count(*) - 1 FROM pg_stat_activity WHERE backend_type = 'client backend'")
    [ -n "$n" ] && [ "$n" -gt "$maxopen" ] && maxopen=$n
    sleep 0.5
  done
  last=$(app_sessions_total) || return 1
  t1=$(date +%s.%N)
  per_s=$(awk -v a="$first" -v b="$last" -v s="$t0" -v e="$t1" 'BEGIN{printf "%.1f", (b - a) / (e - s)}')
  log "new sessions in app: $per_s a second; largest number of open client sessions seen: $maxopen"
  awk -v r="$per_s" 'BEGIN{exit !(r > 20)}' || { FAILS+=("only $per_s new sessions a second, not above the limit of 20"); rc=1; }
  EXTRA_JSON=$(jq -n -c --argjson c "$CLIENTS" --argjson r "$RATE" --argjson s "$per_s" --argjson m "$maxopen" --argjson l "$LIMIT" \
    '{clients: $c, rate_target: $r, sessions_per_second: $s, max_client_sessions: $m, limit_sessions_per_second: $l}')
  return "$rc"
}

revert() {
  [ -n "$CLIENT_PID" ] && kill "$CLIENT_PID" 2>/dev/null
  docker exec "$PRIMARY" pkill -f /tmp/storm.sql 2>/dev/null
  [ -n "$PGB_LOG" ] && rm -f "$PGB_LOG"
  wait_until 30 "the sessions of the storm gone" storm_gone
}
run_scenario connection-storm
