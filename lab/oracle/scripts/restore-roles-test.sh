#!/usr/bin/env bash
# Test of the ORA-38761 parser and the broker log marker logic of
# lab/oracle/scripts/restore-roles.sh (no VM, no database; ora_sh and
# rr_drc_log are replaced by stubs). Run by mise run lab:oracle:restore-roles-test
# (part of mise run check).
# shellcheck disable=SC2329  # stubs and extracted functions are called from eval-ed code
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# restore-roles.sh loads scenarios/lib.sh, which needs pair.sh: run it from a
# copy of the tree with the tracked pair.example.sh, not this site's pair.sh.
T=$(mktemp -d)
trap 'rm -rf "${T:?}"' EXIT
mkdir -p "$T/lab/oracle" "$T/lab/pgha"
cp -R "$here/../../scenarios" "$T/lab/"
cp "$here/../../pgha/lab-config.sh" "$T/lab/pgha/"
cp -R "$here/../scenarios" "$here/../scripts" "$T/lab/oracle/"
cp "$here/../pair.example.sh" "$T/lab/oracle/pair.sh"
# shellcheck source=lab/oracle/scripts/restore-roles.sh
. "$T/lab/oracle/scripts/restore-roles.sh"
fail=0
ok() { echo "[lab:oracle:restore-roles-test] ok   $1"; }
bad() { echo "[lab:oracle:restore-roles-test] FAIL $1: got '$2', wanted '$3'" >&2; fail=1; }
expect() { # expect <description> <wanted> <got>
  if [ "$3" = "$2" ]; then ok "$1"; else bad "$1" "$3" "$2"; fi
}
parse() { rr_parse_38761 <<<"$1"; }

expect "lowest sequence of the newest line's thread" "41 1" "$(parse "  ORA-38761: redo log sequence 43 in thread 1, incarnation 10 could
  ORA-38762: redo logs needed for SCN 9865328 to SCN 9869481
  ORA-38761: redo log sequence 41 in thread 1, incarnation 10 could
  ORA-38761: redo log sequence 42 in thread 1, incarnation 10 could")"
expect "numeric, not text, minimum" "9 1" "$(parse "ORA-38761: redo log sequence 100 in thread 1, x
ORA-38761: redo log sequence 9 in thread 1, x")"
expect "other threads do not count" "7 2" "$(parse "ORA-38761: redo log sequence 3 in thread 1, x
ORA-38761: redo log sequence 9 in thread 2, x
ORA-38761: redo log sequence 7 in thread 2, x")"
expect "no line" "" "$(parse "ORA-38762: redo logs needed for SCN 1 to SCN 2")"

# marker: ora_sh serves a fake broker log; only the lines after the marker are read
LOG=$(mktemp)
trap 'rm -rf "${T:?}" "${LOG:?}"' EXIT
PRIMARY_SID=CDB19
rr_drc_log() { echo "$LOG"; }
ora_sh() { shift; bash -c "$1"; }
printf '%s\n' "old" "ORA-38761: redo log sequence 5 in thread 1, x" >"$LOG"
rr_mark
expect "marker is the line count" "2" "$RR_MARK"
printf '%s\n' "ORA-38761: redo log sequence 99 in thread 1, x" "ORA-38761: redo log sequence 90 in thread 1, x" >>"$LOG"
new=$(ora_sh "$PRIMARY_SID" "tail -n +$((RR_MARK + 1)) $LOG | grep 'ORA-38761'" | rr_parse_38761) || true
expect "lines before the marker are ignored, minimum of the new ones" "90 1" "$new"
rr_mark
new=$(ora_sh "$PRIMARY_SID" "tail -n +$((RR_MARK + 1)) $LOG | grep 'ORA-38761'" | rr_parse_38761) || true
expect "no new line after a fresh marker: nothing" "" "$new"
# without a new line the restore falls back before RMAN is asked
RR_LAST_KEY=""
if rr_restore_archivelogs 2>/dev/null; then bad "restore falls back without a new line" "restored" "fallback"; else ok "restore falls back without a new line"; fi
expect "no attempt counted" "0/0" "$RR_ARCH_RESTORE_ROUNDS/$RR_ARCH_RESTORE_FAILED"
# the same sequence and thread as the last attempt is not tried again
printf '%s\n' "ORA-38761: redo log sequence 90 in thread 1, x" >>"$LOG"
RR_LAST_KEY="90:1"
MSG=$(mktemp)
trap 'rm -rf "${T:?}" "${LOG:?}" "${MSG:?}"' EXIT
rr_log() { echo "$*" >>"$MSG"; }
failed_before=$RR_ARCH_RESTORE_FAILED
if rr_restore_archivelogs; then bad "repeat of the last sequence is refused" "restored" "fallback"; else ok "repeat of the last sequence is refused"; fi
if grep 'tried already' "$MSG" >/dev/null; then ok "refused before RMAN (logged as tried already)"; else bad "refused before RMAN" "$(cat "$MSG")" "tried already"; fi
expect "the refusal is not a failed RMAN attempt" "$failed_before" "$RR_ARCH_RESTORE_FAILED"

# --- the rr_before_switchover hook of restore_roles, against a stub pair ---
# CDB19 is a mounted standby and CDB19_STBY the open primary (the state after a failover and a reinstate);
# the switchover command flips the stub states. sleep and rr_log are stubs, the hook may take real time.
swstub() { # swstub VALIDATE_FAILURES: stub states and broker; VALIDATE_FAILURES validate answers are "not ready" first
  printf '%s\n' 'MOUNTED|PHYSICAL STANDBY|MOUNTED' >"$T/st_CDB19"; printf '%s\n' 'OPEN|PRIMARY|READ WRITE' >"$T/st_CDB19_STBY"
  echo "$1" >"$T/validate_failures"; echo "${2:-0}" >"$T/switch_failures"; : >"$T/switch_cmds"
}
inst_state() { cat "$T/st_$1"; }
fsfo_enabled() { return 0; }
sleep() { :; }
dg_sysdg() {
  case "$2" in
    'validate database cdb19')
      n=$(cat "$T/validate_failures")
      if [ "$n" -gt 0 ]; then echo $((n - 1)) >"$T/validate_failures"; echo ' Ready for Switchover: No'; else echo ' Ready for Switchover: Yes'; fi ;;
    'switchover to cdb19')
      echo x >>"$T/switch_cmds"
      n=$(cat "$T/switch_failures")
      # a refused switchover leaves the roles as they are; it takes a second so that a retry gets a later epoch
      if [ "$n" -gt 0 ]; then echo $((n - 1)) >"$T/switch_failures"; command sleep 1; echo 'ORA-16000: refused (stub)'; return 0; fi
      printf '%s\n' 'OPEN|PRIMARY|READ WRITE' >"$T/st_CDB19"; printf '%s\n' 'MOUNTED|PHYSICAL STANDBY|MOUNTED' >"$T/st_CDB19_STBY"
      echo 'Switchover succeeded' ;;
  esac
}
rr_log() { :; }
RESTORE_TIMEOUT=1000
HOOKS=0
rr_before_switchover() { HOOKS=$((HOOKS + 1)); }
swstub 0; HOOKS=0; rc=0; restore_roles || rc=$?
expect "hook defined: roles restored, the hook was called once" "0 1" "$rc $HOOKS"
expect "hook defined: the switchover command ran once" "1" "$(wc -l <"$T/switch_cmds" | tr -d ' ')"
swstub 2; HOOKS=0; rc=0; restore_roles || rc=$?
expect "hook defined, the broker not ready twice: still called once" "0 1" "$rc $HOOKS"
expect "RR_SWITCH_LAST_AT is set and not before the first command" "yes" "$([ -n "$RR_SWITCH_LAST_AT" ] && [ "$RR_SWITCH_LAST_AT" -ge "$RR_SWITCH_CMD_AT" ] && echo yes || echo no)"
swstub 0 1; HOOKS=0; rc=0; restore_roles || rc=$?
expect "the first switchover refused and retried: roles restored, the hook was called once" "0 1" "$rc $HOOKS"
expect "RR_SWITCH_LAST_AT is the retried command, later than RR_SWITCH_CMD_AT" "yes" "$([ "$(wc -l <"$T/switch_cmds" | tr -d ' ')" = 2 ] && [ "$RR_SWITCH_LAST_AT" -gt "$RR_SWITCH_CMD_AT" ] && echo yes || echo no)"
unset -f rr_before_switchover
swstub 0; HOOKS=0; rc=0; restore_roles || rc=$?
expect "hook not defined: roles restored, nothing called" "0 0" "$rc $HOOKS"
expect "hook not defined: no hook seconds recorded" "" "$RR_HOOK_SECONDS"
# the hook's own time is not charged to RESTORE_TIMEOUT: an 8 s hook with a 6 s timeout still restores (2 s were too few
# for the restore itself on a loaded CI runner, 2026-12-30)
rr_before_switchover() { HOOKS=$((HOOKS + 1)); command sleep 8; }
RESTORE_TIMEOUT=6
swstub 0; HOOKS=0; rc=0; restore_roles || rc=$?
expect "a hook longer than RESTORE_TIMEOUT does not cost the restore its time" "0 1" "$rc $HOOKS"
# whole-second date +%s on both sides: an 8 s sleep reads as 8 or 9, one more on a loaded machine
expect "the hook's seconds are recorded (8 to 10)" "yes" "$(case "$RR_HOOK_SECONDS" in 8 | 9 | 10) echo yes ;; *) echo "no: $RR_HOOK_SECONDS" ;; esac)"
unset -f rr_before_switchover

# --- follow_check and rr_before_switchover of fsfo-failover.sh, against a stub VictoriaMetrics export ---
fsfo="$here/../scenarios/fsfo-failover.sh"
eval "$(grep -E '^(FOLLOW_SERIES|FOLLOW_MARGIN)=' "$fsfo")"
eval "$(sed -n '/^follow_first()/,/^}/p;/^follow_check()/,/^}/p;/^rr_before_switchover()/,/^}/p' "$fsfo")"
VM=http://stub
log() { :; }
CURLS=0
# the stub store: one series per metric, samples at NOW-AGE seconds; ADDR=set marks a series that has a server.address
# (the selector's server.address="" must exclude it); the stub answers like the export API of the selector it is given
NOW=$(date +%s)
curl() {
  CURLS=$((CURLS + 1))
  local sel; sel=$(printf '%s\n' "$@" | grep '^match' )
  local m=${sel#match\[\]=}; m=${m%%\{*}
  local ts; ts=$(grep "^$m " "$T/store" | head -n1 | cut -d' ' -f2-) || true
  [ -n "$ts" ] || return 0
  if grep -q "^$m SET " "$T/store" && [[ $sel == *'server.address=""'* ]]; then return 0; fi
  ts=${ts#SET }
  printf '{"metric":{},"values":[1],"timestamps":[%s]}\n' "$(for a in $ts; do printf '%s000,' $((NOW - a)); done | sed 's/,$//')"
}
# store lines: METRIC [SET] AGE...   (AGE = seconds before NOW)
FROM=$((NOW - 1000))
mkstore() { # mkstore ACCOUNT_AGE SLOW_AGE BACKUP_AGE [SET]
  { echo "oracledb.user.open ${4:-} $1"; echo "oracledb.instance.version ${4:-} $2"; echo "oracledb.backup.age ${4:-} $3"; } | sed 's/  / /' >"$T/store"
}
FAILS=()
mkstore 980 900 960   # first samples at FROM+20, +100, +40: all within the bounds (75, 360, 120)
FAILS=(); follow_check test CDB19_STBY $((NOW - 1000)) "$FROM" 0
expect "follow_check: on-time samples pass" "0" "${#FAILS[@]}"
mkstore 980 900 400   # backup sample at FROM+600 > 120
FAILS=(); follow_check test CDB19_STBY $((NOW - 1000)) "$FROM" 0
expect "follow_check: a late sample fails (one failure)" "1" "${#FAILS[@]}"
case "${FAILS[0]:-}" in *oracledb.backup.age*) ok "follow_check: the late one is the backup series" ;; *) bad "follow_check: the late one is the backup series" "${FAILS[0]:-none}" "backup.age" ;; esac
printf '%s\n' "oracledb.user.open 980" "oracledb.instance.version 900" >"$T/store"   # no backup series at all
FAILS=(); follow_check test CDB19_STBY $((NOW - 1000)) "$FROM" 0
expect "follow_check: a missing series fails (one failure)" "1" "${#FAILS[@]}"
mkstore 980 900 960 SET   # every series has a server.address: the receivers that follow the primary have none
FAILS=(); follow_check test CDB19_STBY $((NOW - 1000)) "$FROM" 0
expect "follow_check: samples of series with a server.address are not counted (three failures)" "3" "${#FAILS[@]}"
# a partial failover: no reference time, nothing is read and nothing fails here
mkstore 980 900 960
FAILS=(); CURLS=0; FAILOVER_OPEN_AT=""; FOLLOW_FAILOVER=null; rr_before_switchover
expect "rr_before_switchover with an empty FAILOVER_OPEN_AT: nothing read, nothing added" "0 0" "$CURLS ${#FAILS[@]}"
case "$FOLLOW_FAILOVER" in *skipped*) ok "rr_before_switchover with an empty FAILOVER_OPEN_AT: recorded as skipped" ;; *) bad "recorded as skipped" "$FOLLOW_FAILOVER" "skipped" ;; esac
exit "$fail"
