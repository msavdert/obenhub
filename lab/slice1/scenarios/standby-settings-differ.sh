#!/usr/bin/env bash
# Scenario standby-settings-differ: ALTER SYSTEM SET work_mem on the standby and a reload, what is left when a change was made on one server only; expect PostgresStandbySettingDiffers for pg-standby (10 minutes). after_detect reads both values and that no other compared parameter differs. Revert: ALTER SYSTEM RESET and a reload.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresStandbySettingDiffers:pg-standby")
DETECT_TIMEOUT=900
work_mem() { "$1" -c "SELECT setting FROM pg_settings WHERE name = 'work_mem'"; }
standby_changed() { [ "$(work_mem psql_s)" = 5120 ]; }
both_same() { local p; p=$(work_mem psql_p) && [ -n "$p" ] && [ "$(work_mem psql_s)" = "$p" ]; }
inject() {
  local p s
  p=$(work_mem psql_p) && s=$(work_mem psql_s) || return 1
  [ -n "$p" ] && [ "$p" = "$s" ] || { log "refusing: work_mem is '$p' on pg-primary and '$s' on pg-standby already"; return 1; }
  psql_s -c "ALTER SYSTEM SET work_mem = '5MB'" -c "SELECT pg_reload_conf()" >/dev/null || return 1
  wait_until 30 "work_mem is 5120 kB on pg-standby" standby_changed
}
after_detect() {
  local n
  extra_set work_mem_kb "{\"primary\": $(work_mem psql_p), \"standby\": $(work_mem psql_s)}"
  n=$(vm_query 'count(last_over_time(postgresql.setting.value{service.instance.id="pg-standby"}[1m]) != on(postgresql.setting.name) last_over_time(postgresql.setting.value{service.instance.id="pg-primary"}[1m]))')
  [ "$n" = 1 ] || FAILS+=("$n compared parameters differ between pg-standby and pg-primary, expected 1")
}
revert() {
  reset_setting "$STANDBY" work_mem || return 1
  wait_until 30 "work_mem is the same on both servers" both_same
}
run_scenario standby-settings-differ
