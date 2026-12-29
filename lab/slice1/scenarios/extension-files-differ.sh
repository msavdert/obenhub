#!/usr/bin/env bash
# Scenario extension-files-differ: the extension files of the standby's host offer another version than the primary's, what an upgrade of the packages on one server only leaves. On pg-standby the default_version in plpgsql.control is set to 0.9, the original kept next to it (plpgsql.control.orig, a name pg_available_extensions does not read). plpgsql, because the slow tier of this lab reads database app and it is the one extension installed there (read 2026-12-29); only the control file changes, the library and the SQL of the extension stay. Expect PostgresStandbyExtensionDiffers for pg-standby: the next slow collection (up to 5 minutes) plus the 10 minute hold. after_detect requires the series of pg-standby with that version. Revert: the original back, also after a half-finished inject.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresStandbyExtensionDiffers:pg-standby")
DETECT_TIMEOUT=1200
RESOLVE_TIMEOUT=600
offered() { "$1" -d app -c "SELECT default_version FROM pg_available_extensions WHERE name = 'plpgsql'"; }
standby_older() { [ "$(offered psql_s)" = 0.9 ]; }
both_same() { local p; p=$(offered psql_p) && [ -n "$p" ] && [ "$(offered psql_s)" = "$p" ]; }
inject() {
  both_same || { log "refusing: the files of plpgsql offer another version on pg-standby than on pg-primary already"; return 1; }
  older_extension_control 0.9 || return 1
  wait_until 30 "the files of pg-standby offer plpgsql 0.9" standby_older
}
after_detect() {
  local n
  n=$(vm_query 'count(last_over_time(postgresql.extension.mismatched{"service.instance.id"="pg-standby","postgresql.extension.name"="plpgsql","postgresql.extension.default_version"="0.9"}[10m]) == 1)')
  [ "$n" = 1 ] || FAILS+=("postgresql.extension.mismatched of pg-standby with default_version 0.9: '${n:-none}' series at 1, expected 1")
  extra_set offered_versions "{\"primary\": \"$(offered psql_p)\", \"standby\": \"$(offered psql_s)\"}"
}
revert() {
  restore_extension_control || return 1
  wait_until 30 "the files of both servers offer the same plpgsql" both_same
}
run_scenario extension-files-differ
