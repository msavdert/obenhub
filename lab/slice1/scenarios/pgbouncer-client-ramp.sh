#!/usr/bin/env bash
# Scenario pgbouncer-client-ramp (roadmap F8): the gradual counterpart of pgbouncer-client-limit. Idle app clients are opened quickly to about 80 % of max_client_conn, then one at a time at a fixed rate, so that going from 85 % to 100 % takes RAMP_BAND_SECONDS, until one is refused with "no more connections allowed (max_client_conn)". PgbouncerClientSaturation must fire for pgbouncer, and its first delivery must be the warning: the ramp holds the ratio between 85 % and 95 % longer than the rule's 75 s window. The record gets lead_seconds (first refused client minus the first delivery) and, in extra, the time the ramp crossed 85 % and the warning's latency from it. Whether the lead is positive is measured, not asserted.
# One psql per client, fed by sleep, as in pgbouncer-client-limit.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PgbouncerClientSaturation:pgbouncer")
RAMP_BAND_SECONDS=180   # fixed, not from the environment (it sets the measurement): time from 85 % to 100 % of max_client_conn
MAXC=0
OTHERS=0      # clients that are not the app's when the ramp starts
PREFILL=0     # app clients opened at once
STEP=0        # seconds between two app clients after the prefill
RAMP_TOKEN=""

cfg_value() { pgb_console "SHOW CONFIG" | awk -F'|' -v k="$1" '$1 == k { print $2 }'; }
list_items() { pgb_console "SHOW LISTS" | awk -F'|' -v k="$1" '$1 == k { print $2 }'; }
first_refusal() { docker exec "$PGBOUNCER" sh -c 'sort /tmp/ramp-errors.ts 2>/dev/null | head -n 1'; }
refused() { [ -n "$(first_refusal)" ]; }
prefill_open() { [ "$(docker exec "$PGBOUNCER" sh -c 'wc -l </tmp/ramp-opened.log' 2>/dev/null || echo 0)" -ge "$PREFILL" ]; }
# the loop writes its token to /tmp/ramp.done when it ends: a marker left by another run does not count
ramp_loop_gone() { [ "$(docker exec "$PGBOUNCER" cat /tmp/ramp.done 2>/dev/null)" = "$RAMP_TOKEN" ]; }

inject() {
  [ -n "${APP_PASSWORD:-}" ] && [ -n "${OTEL_MONITOR_PASSWORD:-}" ] || { echo "passwords missing: run mise run lab:up" >&2; return 1; }
  MAXC=$(cfg_value max_client_conn)
  case "$MAXC" in ''|*[!0-9]*) echo "cannot read max_client_conn: '$MAXC'" >&2; return 1 ;; esac
  docker exec "$PGBOUNCER" pkill -x psql 2>/dev/null
  docker exec "$PGBOUNCER" pkill -x sleep 2>/dev/null
  # used_clients includes the console connection that reads it: not counted
  local used
  used=$(list_items used_clients)
  case "$used" in ''|*[!0-9]*) echo "console gave no used_clients: '$used'" >&2; return 1 ;; esac
  OTHERS=$((used - 1))
  PREFILL=$((MAXC * 80 / 100 - OTHERS))
  [ "$PREFILL" -gt 0 ] || { echo "already $OTHERS clients of $MAXC before the ramp" >&2; return 1; }
  STEP=$(awk -v b="$RAMP_BAND_SECONDS" -v c="$MAXC" 'BEGIN{printf "%.1f", b / (0.15 * c)}')
  log "max_client_conn=$MAXC, other clients $OTHERS -> $PREFILL idle app clients at once, then one every ${STEP}s until refused"
  RAMP_TOKEN="$$-$(date +%s%N)"
  docker exec "$PGBOUNCER" sh -c 'rm -f /tmp/ramp.done /tmp/ramp-opened.log /tmp/ramp-errors.ts /tmp/ramp.*.err; echo "$1" >/tmp/ramp.run' _ "$RAMP_TOKEN"
  # Each client writes "index start-time" when it starts, and the time of a
  # refusal. The loop stops at the first refusal, after MAXC + 10 clients, or
  # when /tmp/ramp.run no longer holds its token (revert removes it).
  printf '%s\n' "$APP_PASSWORD" | docker exec -i "$PGBOUNCER" sh -c '
    IFS= read -r PGPASSWORD; export PGPASSWORD
    i=1
    while [ "$i" -le $(($2 + 10)) ] && [ "$(cat /tmp/ramp.run 2>/dev/null)" = "$1" ] && [ ! -s /tmp/ramp-errors.ts ]; do
      echo "$i $(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)" >>/tmp/ramp-opened.log
      # inside the pipeline: the pipeline itself ends only when sleep does
      ( sleep 1500 ) | { psql -h 127.0.0.1 -p 6432 -U app -X -d app >/dev/null 2>/tmp/ramp.$i.err
        if grep -q "no more connections allowed (max_client_conn)" /tmp/ramp.$i.err; then
          date -u +%Y-%m-%dT%H:%M:%S.%3NZ >>/tmp/ramp-errors.ts
        fi; } &
      if [ "$i" -lt "$3" ]; then sleep 0.1; else sleep "$4"; fi
      i=$((i + 1))
    done
    echo "$1" >/tmp/ramp.done
    wait' _ "$RAMP_TOKEN" "$MAXC" "$PREFILL" "$STEP" >/dev/null 2>&1 &
  wait_until 60 "prefill of $PREFILL app clients started" prefill_open
}

after_detect() {
  local rc=0 cross k warn=false latency="" cw
  wait_until $((RAMP_BAND_SECONDS * 2 + 120)) "an app client refused" refused || { FAILS+=("no app client was refused during the ramp"); rc=1; }
  client_error_at "$(first_refusal)"
  # the client whose start took the ratio above 0.85 (OTHERS + k > 0.85 * MAXC);
  # approximate: the Collector's console connections come and go
  k=$(awk -v o="$OTHERS" -v c="$MAXC" 'BEGIN{k = int(0.85 * c - o) + 1; print (k < 1 ? 1 : k)}')
  cross=$(docker exec "$PGBOUNCER" awk -v k="$k" '$1 == k { print $2 }' /tmp/ramp-opened.log)
  [ -n "$cross" ] && [ -n "$T_DETECT" ] && latency=$(secs "$cross" "$T_DETECT")
  log "ratio above 0.85 from ${cross:-?} (client $k), first delivery $T_DETECT (${latency:-?}s later), first refusal ${T_CLIENT_ERROR:-none}"
  if wait_until 30 "PgbouncerClientSaturation warning delivered" severity_seen PgbouncerClientSaturation pgbouncer "$T_INJECT" warning; then
    warn=true
  else
    FAILS+=("PgbouncerClientSaturation warning was not delivered during the ramp"); rc=1
  fi
  # idle clients take no server connection: nobody may wait, as in pgbouncer-client-limit
  cw=$(pool_field cl_waiting)
  [ "${cw:-1}" = 0 ] || { FAILS+=("a client waits (cl_waiting=$cw): not the pure refusal case"); rc=1; }
  EXTRA_JSON=$(jq -n -c --argjson m "$MAXC" --argjson o "$OTHERS" --argjson p "$PREFILL" --argjson s "$STEP" \
    --argjson b "$RAMP_BAND_SECONDS" --arg x "${cross:-}" --arg l "${latency:-}" --argjson w "$warn" \
    '{max_client_conn: $m, others_at_start: $o, prefill: $p, step_seconds: $s, band_seconds: $b, warning_seen: $w,
      threshold_crossed: (if $x == "" then null else $x end),
      warning_latency_seconds: (if $l == "" then null else ($l | tonumber) end)}')
  return "$rc"
}

revert() {
  local LOOP_RC=0
  docker exec "$PGBOUNCER" rm -f /tmp/ramp.run
  # the loop checks its token before each new client and marks its end in
  # /tmp/ramp.done; nothing to wait for when inject failed before starting it
  if [ -n "$RAMP_TOKEN" ]; then
    wait_until 60 "ramp loop ended" ramp_loop_gone || { echo "the ramp loop did not end" >&2; LOOP_RC=1; }
  fi
  docker exec "$PGBOUNCER" pkill -x psql 2>/dev/null
  docker exec "$PGBOUNCER" pkill -x sleep 2>/dev/null
  local n=0 u
  while [ "$n" -lt 12 ]; do
    u=$(list_items used_clients)
    [ -n "$u" ] && [ "$u" -le "$CLIENTS_LEFT" ] && return "$LOOP_RC"
    sleep 5; n=$((n + 1))
  done
  return 1
}
run_scenario pgbouncer-client-ramp
