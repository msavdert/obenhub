#!/usr/bin/env bash
# Scenario settings-pending-restart: ALTER SYSTEM SET shared_buffers on the primary and a reload, without the restart it needs; expect PostgresPendingRestart for pg-primary (5 minutes). after_detect reads that the server still runs with the old value and that shared_buffers is the only parameter waiting. Revert: ALTER SYSTEM RESET and a reload, which clears the flag without a restart.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresPendingRestart:pg-primary")
DETECT_TIMEOUT=600
waiting() { psql_p -c "SELECT coalesce(string_agg(name || '=' || setting, ' ' ORDER BY name), '') FROM pg_settings WHERE pending_restart"; }
nothing_waits() { local w; w=$(waiting) && [ -z "$w" ]; }
only_buffers_wait() { [ "$(waiting)" = "shared_buffers=$OLD" ]; }
inject() {
  OLD=$(psql_p -c "SELECT setting FROM pg_settings WHERE name = 'shared_buffers'") || return 1
  nothing_waits || { log "refusing: a parameter waits for a restart already: $(waiting)"; return 1; }
  psql_p -c "ALTER SYSTEM SET shared_buffers = '136MB'" -c "SELECT pg_reload_conf()" >/dev/null || return 1
  wait_until 30 "shared_buffers waits for a restart" only_buffers_wait
}
after_detect() {
  local w
  w=$(waiting) || return 1
  extra_set waiting "\"$w\""
  [ "$w" = "shared_buffers=$OLD" ] || FAILS+=("waiting for a restart is '$w', expected shared_buffers=$OLD")
}
revert() {
  reset_setting "$PRIMARY" shared_buffers || return 1
  wait_until 30 "no parameter waits for a restart" nothing_waits
}
run_scenario settings-pending-restart
