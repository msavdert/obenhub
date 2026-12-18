#!/usr/bin/env bash
# Scenario planned-switchover: the roles of the CDB19 pair are exchanged by the broker, "switchover to cdb19_stby" run on CDB19 as C##OBENHUB_DG AS SYSDG (dg_sysdg in scripts/restore-roles.sh says why not with operating-system authentication), the way a planned maintenance does it. Nothing fails: both instances and the observer are up, the broker says "Ready for Switchover: Yes" before. The scenario answers two questions: how long the cluster has no open primary, and which alerts a clean switchover delivers.
# Expectation, derived from packs/oracledb-dg/rules.yml: CDB19_STBY reports role PRIMARY after PHYSICAL STANDBY, so OraclePrimaryChanged (no hold, cluster level) fires; the broker restarts CDB19 as the new standby, so OracleInstanceRestarted (no hold, age below 300 s) fires for CDB19. OracleNoPrimary, OracleMultiplePrimaries, OracleTargetAbsent, OracleStandbyApplyStopped and OracleStandbyLagUnknown hold 1 to 3 minutes for this very moment and are not allowed: one of them fails the run.
# ALLOW: see the list below, each with its reason; extra.alerts_switchover (from the command to the revert) and extra.alerts_switchback (the revert, the same operation in the other direction) list every notification, so the record shows what each leg delivered.
# Open primary: one loop per VM reads role and open mode about twice a second through a local sysdba connection, timestamps from the VM clocks (chrony; chronyc tracking read on 2026-12-18 showed both below 0.1 ms). extra.open_primary.no_open_primary_s is [shortest, longest] time without a database that is PRIMARY and READ WRITE: longest from the start of the last query that saw CDB19 open to the end of the first that saw CDB19_STBY open, shortest from the first that saw CDB19 not open to the last that saw CDB19_STBY not open. It is what the database shows, not what a client sees (no client runs here).
# Hold: the pair is waited for in its exchanged roles (broker SUCCESS, CDB19_STBY SYNCHRONIZED, extra.switched_healthy_s), then 240 s more, so that an alert with a hold of up to 3 minutes on the exchanged pair is delivered before the revert.
# Guard: roles_preflight in lib-roles.sh (pair healthy, roles, SYNCHRONIZED, broker settings, flashback, no backup running or due) and "Ready for Switchover: Yes" for cdb19_stby.
# Revert: restore_roles in scripts/restore-roles.sh (switchover back, any intermediate state), then roles_settled in lib-roles.sh. Safety net: the transient user timer obenhub-switchover-restore runs restore-roles.sh when this shell cannot (lib-roles.sh, limits in the header of fsfo-failover.sh).
# shellcheck disable=SC1091,SC2034,SC2016
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-backup.sh"
. "$(dirname "${BASH_SOURCE[0]}")/../scripts/restore-roles.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-roles.sh"

EXPECT=("OraclePrimaryChanged:" "OracleInstanceRestarted:$PRIMARY_SID")
# Evidence for each entry: the trial of 2026-12-17 21:03 to 21:16 UTC, ALERTS of the lab VictoriaMetrics for that window
# (max by alertname, instance and state, step 15 s), read 2026-12-18.
# OracleInstanceRestarted for CDB19_STBY: the switchover back restarts it, as the first one restarts CDB19; firing 21:10:15-21:14:45.
# OracleBackupStale and OracleBackupMissing are not allowed: both are per cluster and read the newest backup of any database of the pair (28 h
#   window), so the new primary's own controlfile (no record of the backups of CDB19, an age of about 1.4 million s) raises neither. History:
#   OracleBackupStale for CDB19_STBY was delivered in the trial of 2026-12-17 against the per-database rule; the trial of 2026-12-18 04:00 UTC
#   ran against the first per-cluster version (no reporting gate, OracleBackupMissing still per database): Stale quiet, Missing pending 6 minutes
#   of its 30 for the new primary. The final rules (Stale gated on a member reporting in the last 15 minutes, Missing per cluster) ran in the
#   trial of 2026-12-18 06:46 to 06:59 UTC from a worktree: neither alert was pending or firing (ALERTS of the lab VictoriaMetrics, step 15 s).
# OracleProtectionDegraded, both databases: the new primary has no synchronised standby until the old one is mounted again;
#   pending 90 s for each (21:03:30-21:10:15 for CDB19, 21:03:45-21:10:00 for CDB19_STBY, over both legs) of its 60 s hold.
# Not allowed: OracleBackupFailed (not pending in that window) and OracleFastStartFailoverNotSynchronized (pending at most 45 s of 120 s).
ALLOW=("OracleInstanceRestarted:$STANDBY_SID" "OracleProtectionDegraded:$STANDBY_SID" "OracleProtectionDegraded:$PRIMARY_SID")
DETECT_TIMEOUT=360
DETECT_DEADLINE=420
HOLD_AFTER_DETECT=240
SWITCHED_WAIT=300
SWITCH_TIMEOUT=300
# OracleInstanceRestarted lasts 300 s after the last restart of the revert
SETTLE_TIMEOUT=600
RUN_WINDOW=30
BK_NEAR_BEFORE=$RUN_WINDOW
BK_WAIT_CLEAR=$(((BK_NEAR_BEFORE + BK_NEAR_AFTER + 1) * 60))
# longest the run can hold the lab lock, plus a margin of 300 s (the arithmetic is explained in fsfo-failover.sh)
NET_UNIT=obenhub-switchover-restore
NET_DELAY=$((RR_OVERRUN + SWITCH_TIMEOUT + DETECT_DEADLINE + SWITCHED_WAIT + HOLD_AFTER_DETECT + RESTORE_TIMEOUT + ROLES_SETTLED_MAX + 2 * RESOLVE_TIMEOUT + SETTLE_TIMEOUT + 300))

SWITCH_AT="" SWITCH_DONE_AT="" SWITCHED_HEALTHY_AT="" REVERT_AT="" GAP=null ROLE_SWITCHED=null POLL_DIR="" POLL_PIDS=()

# poll_state SID FILE: "START END ROLE|OPEN_MODE" about twice a second (VM clock), for at most 300 s, until the ssh is killed
poll_state() {
  REMOTE_TIMEOUT=330 ora_sh "$1" 'end=$((SECONDS + 300)); while [ $SECONDS -lt $end ]; do a=$(date +%s.%3N); s=$(printf "set pagesize 0 feedback off heading off\nwhenever sqlerror exit 1\nselect database_role || chr(124) || open_mode from v\$database;\n" | sqlplus -S -L / as sysdba 2>&1) || s="unreadable"; echo "$a $(date +%s.%3N) $(head -n1 <<<"$s" | tr -d "\r")" || exit; sleep 0.2; done' </dev/null >"$2" 2>/dev/null
}
poll_start() {
  POLL_DIR=$(mktemp -d) || return 1
  poll_state "$PRIMARY_SID" "$POLL_DIR/old" & POLL_PIDS+=("$!")
  poll_state "$STANDBY_SID" "$POLL_DIR/new" & POLL_PIDS+=("$!")
  # a first sample of each, so that the last open moment of CDB19 is seen
  wait_until 30 "first samples of both databases" test -s "$POLL_DIR/old" -a -s "$POLL_DIR/new"
}
poll_stop() {
  local p
  for p in ${POLL_PIDS[@]+"${POLL_PIDS[@]}"}; do pkill -TERM -P "$p" 2>/dev/null; kill "$p" 2>/dev/null; wait "$p" 2>/dev/null; done
  POLL_PIDS=()
  [ -z "$POLL_DIR" ] || rm -rf "${POLL_DIR:?}"
  POLL_DIR=""
}
# open_gap OLD NEW: the two polls -> {"no_open_primary_s": [shortest, longest], ...}, null when CDB19_STBY was never seen open.
# An unreadable sample (sqlplus failed, as while CDB19 restarts as a standby) is neither open nor closed: it is skipped and
# counted ("unreadable": [old, new]; "unreadable_in_window": those overlapping the time from the last open sample of CDB19
# to the first open one of CDB19_STBY). The bounds stay valid without them: the longest needs only the last sample that saw
# CDB19 open and the first that saw CDB19_STBY open, the shortest only the first readable closed sample of CDB19 and the
# last readable not-open one of CDB19_STBY; an unreadable sample can only make the true gap shorter than the longest.
open_gap() {
  awk '
    { st = $0; sub(/^[^ ]+ [^ ]+ /, "", st); open = (st == "PRIMARY|READ WRITE"); bad = (st == "unreadable" || st == "") }
    FNR == NR { no++; if (bad) { ou++; ua[++u] = $1; ub[u] = $2; next }
                if (open && !oldclosed) lastopen = $1; else if (!open && !oldclosed) oldclosed = $2; next }
    { nn++; if (bad) { nu++; ua[++u] = $1; ub[u] = $2; next }
      if (!newopen) { if (open) { newopen = $2 } else lastnot = $1 } }
    END {
      if (!newopen || !lastopen || !oldclosed) { print "null"; exit }
      for (i = 1; i <= u; i++) if (ub[i] > lastopen && ua[i] < newopen) w++
      lo = lastnot - oldclosed; if (lo < 0) lo = 0; b = sprintf("[%.1f,%.1f]", lo, newopen - lastopen)
      printf "{\"no_open_primary_s\":%s,\"old_last_open\":%.3f,\"new_first_open\":%.3f,\"samples\":[%d,%d],\"unreadable\":[%d,%d],\"unreadable_in_window\":%d}\n", b, lastopen, newopen, no, nn, ou, nu, w
    }' "$1" "$2"
}

# switched_healthy: the pair in its exchanged roles, broker SUCCESS, the new primary at its protection mode and SYNCHRONIZED
switched_healthy() {
  local c; c=$(dg "$STANDBY_SID" 'show configuration') || return 1
  grep -q '^SUCCESS' <<<"$c" && grep -qi '^ *cdb19_stby *- Primary' <<<"$c" && grep -qi '^ *cdb19 .*Physical standby' <<<"$c" || return 1
  [ "$(ora_sql "$STANDBY_SID" <<'SQL'
SELECT CASE WHEN protection_level = protection_mode AND fs_failover_status = 'SYNCHRONIZED' AND fs_failover_observer_present = 'YES' THEN 1 ELSE 0 END FROM v$database;
SQL
)" -eq 1 ] 2>/dev/null
}

lab_precondition() {
  roles_preflight || return 1
  dg_sysdg "$PRIMARY_SID" 'validate database cdb19_stby' | grep '^ *Ready for Switchover: *Yes' >/dev/null || { PRE_ERR="the broker does not report cdb19_stby ready for switchover"; return 1; }
}

inject() {
  local out
  arm_net || { FAILS+=("safety net not armed: $NET_NOTE"); return 1; }
  poll_start || { FAILS+=("cannot sample the open mode of both databases"); return 1; }
  SWITCH_AT=$(date +%s)
  out=$(REMOTE_TIMEOUT=$SWITCH_TIMEOUT dg_sysdg "$PRIMARY_SID" 'switchover to cdb19_stby') || out="dgmgrl did not connect or timed out; $out"
  SWITCH_DONE_AT=$(date +%s)
  log "switchover ($((SWITCH_DONE_AT - SWITCH_AT)) s): $(tr '\n' ' ' <<<"$out" | tail -c 400)"
  grep -i 'Switchover succeeded' <<<"$out" >/dev/null || { FAILS+=("the switchover to cdb19_stby did not succeed: $(tr '\n' ' ' <<<"$out" | tail -c 300)"); return 1; }
  sleep 3
  GAP=$(open_gap "$POLL_DIR/old" "$POLL_DIR/new") || GAP=null
  poll_stop
  log "open primary: $GAP"
  [ "$GAP" != null ] || { FAILS+=("the samples do not show CDB19 closing and CDB19_STBY opening"); return 1; }
}

after_detect() {
  if wait_until "$SWITCHED_WAIT" "pair healthy in its exchanged roles" switched_healthy; then
    SWITCHED_HEALTHY_AT=$(date +%s)
  else
    FAILS+=("the pair is not SUCCESS and SYNCHRONIZED in its exchanged roles ${SWITCHED_WAIT}s after the detection")
  fi
  ROLE_SWITCHED=$(role_view) || ROLE_SWITCHED=null
}

revert() {
  local rc=0
  poll_stop
  # the switchover was not started: nothing to restore
  [ -n "$SWITCH_AT" ] || { cancel_net; return; }
  REVERT_AT=$(date +%s)
  restore_roles || { FAILS+=("restore_roles: ${RR_LAST_ERR:-failed}; run lab/oracle/scripts/restore-roles.sh"); log "the safety net $NET_UNIT stays armed"; return 1; }
  roles_settled || rc=1
  if [ "$rc" = 0 ]; then
    cancel_net || { FAILS+=("safety net not cancelled: $NET_NOTE"); rc=1; }
  else
    log "revert failed: the safety net $NET_UNIT stays armed (restore-roles.sh at +${NET_DELAY}s)"
  fi
  return "$rc"
}

extra_checks() {
  local fwd back
  [ -n "$SWITCH_AT" ] || return 0
  fwd=$(alert_log "$T_START" "$(iso_of "$REVERT_AT")") || fwd=null
  back=$(alert_log "$(iso_of "$REVERT_AT")" "$T_END") || back=null
  EXTRA_JSON=$(jq -n -c --argjson a "$SWITCH_AT" --argjson d "${SWITCH_DONE_AT:-null}" --arg h "$SWITCHED_HEALTHY_AT" --argjson r "$REVERT_AT" --arg rr "$RR_RESTORED_AT" --arg ok "$HEALTHY_AT" \
    --argjson gap "${GAP:-null}" --argjson fwd "${fwd:-null}" --argjson back "${back:-null}" --argjson rv "${ROLE_SWITCHED:-null}" --argjson rs "${ROLE_SWITCHBACK:-null}" \
    --argjson restarted "$COLLECTOR_RESTARTED" --arg reason "$COLLECTOR_RESTART_REASON" --arg sb "$STATE_BEFORE" --arg sa "$STATE_AFTER" --argjson net "$(net_json)" \
    'def since(b): if . == "" then null else tonumber - b end;
     {switchover_epoch: $a, switchover_command_s: ($d - $a), open_primary: $gap, switched_healthy_s: ($h | since($a)),
      revert_epoch: $r, roles_restored_s: ($rr | since($r)), healthy_s: ($ok | since($r)),
      alerts_switchover: $fwd, alerts_switchback: $back, role_after_switchover: $rv, role_after_switchback: $rs,
      collector_restarted: $restarted, collector_restart_reason: $reason, instance_states_before: $sb, instance_states_after: $sa, safety_net: $net}')
  log "extra: $EXTRA_JSON"
}
run_scenario planned-switchover
