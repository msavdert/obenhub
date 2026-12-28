#!/usr/bin/env bash
# Scenario connections-ramp (roadmap F8): the gradual counterpart of connections-exhausted. App sessions are opened quickly to about 80 % of the ordinary capacity (max_connections - superuser_reserved - reserved_connections, the limit of PostgresConnectionSaturation), then one at a time at a fixed rate, so that going from 85 % to 100 % takes RAMP_BAND_SECONDS, until one is rejected. PostgresConnectionSaturation must fire for pg-primary, and its first delivery must be the warning: the ramp holds the ratio between 85 % and 95 % longer than the rules' 75 s window. The record gets lead_seconds (first rejected client minus the first delivery) and, in extra, the time the ramp crossed 85 % and the warning's latency from it. Whether the lead is positive is measured, not asserted.
# One psql per client, fed by sleep so the session is idle: a running pg_sleep holds a snapshot for the whole ramp and fires PostgresSnapshotHeldTooLong (first smoke run, 2026-12-02).
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresConnectionSaturation:pg-primary")
RAMP_BAND_SECONDS=180   # fixed, not from the environment (it sets the measurement): time from 85 % to 100 % of the limit
CAPACITY=0
OTHERS=0      # client backends that are not the app's when the ramp starts
PREFILL=0     # app sessions opened at once
STEP=0        # seconds between two app sessions after the prefill
RAMP_TOKEN=""

app_sessions_gone() { [ "$(psql_p -c "SELECT count(*) FROM pg_stat_activity WHERE usename = 'app' AND $NOT_ACME")" = 0 ]; }
first_rejection() { docker exec "$PRIMARY" sh -c 'sort /tmp/ramp-errors.ts 2>/dev/null | head -n 1'; }
rejected() { [ -n "$(first_rejection)" ]; }
prefill_open() { [ "$(docker exec "$PRIMARY" sh -c 'wc -l </tmp/ramp-opened.log' 2>/dev/null || echo 0)" -ge "$PREFILL" ]; }
# the loop writes its token to /tmp/ramp.done when it ends: a marker left by another run does not count
ramp_loop_gone() { [ "$(docker exec "$PRIMARY" cat /tmp/ramp.done 2>/dev/null)" = "$RAMP_TOKEN" ]; }

inject() {
  [ -n "${APP_PASSWORD:-}" ] || { echo "passwords missing: run mise run lab:up" >&2; return 1; }
  local maxc sres res
  maxc=$(psql_p -c "SHOW max_connections") && sres=$(psql_p -c "SHOW superuser_reserved_connections") \
    && res=$(psql_p -c "SHOW reserved_connections") || return 1
  CAPACITY=$((maxc - sres - res))
  # the psql_p session reading this is a client backend too: not counted
  OTHERS=$(psql_p -c "SELECT count(*) - 1 FROM pg_stat_activity WHERE backend_type = 'client backend'") || return 1
  PREFILL=$((CAPACITY * 80 / 100 - OTHERS))
  [ "$PREFILL" -gt 0 ] || { echo "already $OTHERS client backends of $CAPACITY before the ramp" >&2; return 1; }
  STEP=$(awk -v b="$RAMP_BAND_SECONDS" -v c="$CAPACITY" 'BEGIN{printf "%.1f", b / (0.15 * c)}')
  log "ordinary capacity $CAPACITY, other client backends $OTHERS -> $PREFILL app sessions at once, then one every ${STEP}s until rejected"
  if [ "$(psql_p -c "SELECT count(*) FROM pg_roles WHERE rolname = 'app'")" = 0 ]; then
    psql_p -c "CREATE ROLE app LOGIN" >/dev/null || return 1
  fi
  printf "SET pg_stat_statements.track = 'none';\nSET log_min_duration_statement = -1;\nSET log_statement = \047none\047;\nSET log_min_error_statement = panic;\nALTER ROLE app PASSWORD '%s';\n" "$APP_PASSWORD" | psql_p >/dev/null || return 1
  RAMP_TOKEN="$$-$(date +%s%N)"
  docker exec "$PRIMARY" sh -c 'rm -f /tmp/ramp.done /tmp/ramp-opened.log /tmp/ramp-errors.ts /tmp/ramp.*.err; echo "$1" >/tmp/ramp.run' _ "$RAMP_TOKEN"
  # Each client writes "index start-time" when it starts, and the time of a
  # rejection. The loop stops at the first rejection, after CAPACITY + 10
  # clients, or when /tmp/ramp.run no longer holds its token (revert removes it).
  printf '%s\n' "$APP_PASSWORD" | docker exec -i "$PRIMARY" sh -c '
    IFS= read -r PGPASSWORD; export PGPASSWORD
    i=1
    while [ "$i" -le $(($2 + 10)) ] && [ "$(cat /tmp/ramp.run 2>/dev/null)" = "$1" ] && [ ! -s /tmp/ramp-errors.ts ]; do
      echo "$i $(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)" >>/tmp/ramp-opened.log
      # inside the pipeline: the pipeline itself ends only when sleep does
      ( sleep 1500 ) | { psql -h pg-primary -U app -X -d postgres >/dev/null 2>/tmp/ramp.$i.err
        if grep -q "remaining connection slots are reserved" /tmp/ramp.$i.err; then
          date -u +%Y-%m-%dT%H:%M:%S.%3NZ >>/tmp/ramp-errors.ts
        fi; } &
      if [ "$i" -lt "$3" ]; then sleep 0.05; else sleep "$4"; fi
      i=$((i + 1))
    done
    echo "$1" >/tmp/ramp.done
    wait' _ "$RAMP_TOKEN" "$CAPACITY" "$PREFILL" "$STEP" >/dev/null 2>&1 &
  wait_until 60 "prefill of $PREFILL app sessions started" prefill_open
}

after_detect() {
  local rc=0 cross k warn=false latency=""
  wait_until $((RAMP_BAND_SECONDS * 2 + 120)) "an app session rejected" rejected || { FAILS+=("no app session was rejected during the ramp"); rc=1; }
  client_error_at "$(first_rejection)"
  # the client whose start took the ratio above 0.85 (OTHERS + k > 0.85 * CAPACITY);
  # approximate: the Collector's own connections come and go
  k=$(awk -v o="$OTHERS" -v c="$CAPACITY" 'BEGIN{k = int(0.85 * c - o) + 1; print (k < 1 ? 1 : k)}')
  cross=$(docker exec "$PRIMARY" awk -v k="$k" '$1 == k { print $2 }' /tmp/ramp-opened.log)
  [ -n "$cross" ] && [ -n "$T_DETECT" ] && latency=$(secs "$cross" "$T_DETECT")
  log "ratio above 0.85 from ${cross:-?} (client $k), first delivery $T_DETECT (${latency:-?}s later), first rejection ${T_CLIENT_ERROR:-none}"
  if wait_until 30 "PostgresConnectionSaturation warning delivered" severity_seen PostgresConnectionSaturation pg-primary "$T_INJECT" warning; then
    warn=true
  else
    FAILS+=("PostgresConnectionSaturation warning was not delivered during the ramp"); rc=1
  fi
  EXTRA_JSON=$(jq -n -c --argjson c "$CAPACITY" --argjson o "$OTHERS" --argjson p "$PREFILL" --argjson s "$STEP" \
    --argjson b "$RAMP_BAND_SECONDS" --arg x "${cross:-}" --arg l "${latency:-}" --argjson w "$warn" \
    '{capacity: $c, others_at_start: $o, prefill: $p, step_seconds: $s, band_seconds: $b, warning_seen: $w,
      threshold_crossed: (if $x == "" then null else $x end),
      warning_latency_seconds: (if $l == "" then null else ($l | tonumber) end)}')
  return "$rc"
}

revert() {
  local LOOP_RC=0
  docker exec "$PRIMARY" rm -f /tmp/ramp.run
  # the loop checks its token before each new client and marks its end in
  # /tmp/ramp.done; nothing to wait for when inject failed before starting it
  if [ -n "$RAMP_TOKEN" ]; then
    wait_until 60 "ramp loop ended" ramp_loop_gone || { echo "the ramp loop did not end" >&2; LOOP_RC=1; }
  fi
  psql_p -c "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE usename = 'app' AND $NOT_ACME" >/dev/null || return 1
  docker exec "$PRIMARY" pkill -x psql 2>/dev/null
  docker exec "$PRIMARY" pkill -f "^sleep 1500$" 2>/dev/null
  wait_until 30 "app sessions gone" app_sessions_gone || return 1
  return "$LOOP_RC"
}
run_scenario connections-ramp
