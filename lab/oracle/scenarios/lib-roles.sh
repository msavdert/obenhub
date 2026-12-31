# shellcheck shell=bash disable=SC2034,SC2016
# Shared by the scenarios that take the primary of the CDB19 pair away or move
# its role (fsfo-failover.sh, planned-switchover.sh, pair-down.sh): the
# pre-flight, the safety net outside the scenario's shell, what the collectors
# report about the roles, and the checks after the roles are back. Source it
# after lib.sh, lib-backup.sh and scripts/restore-roles.sh; do not run it.
# redo-gap.sh sources it after lib.sh and lib-backup.sh only, for alert_log:
# the role functions are not defined without scripts/restore-roles.sh.
#
# The caller sets NET_UNIT (name of the transient user unit) and NET_DELAY (its
# delay in seconds, longer than the scenario can hold the lab lock), RUN_WINDOW
# with BK_NEAR_BEFORE and BK_WAIT_CLEAR (lib-backup.sh) and SETTLE_TIMEOUT.

# restore_roles stops starting a restore round at its deadline (RESTORE_TIMEOUT), but a round in flight finishes:
# at most the trace directory query and the log read (2 x REMOTE_TIMEOUT 180) + RMAN (900) + the new mark (trace
# directory query and wc, 2 x 180) + the reinstate (180) = 1800 s past the deadline
RR_OVERRUN=1800
RECEIVER_WAIT=180
# longest wait after restore_roles in roles_settled: healthy 600, synchronized 300, sql_query view 120, receiver, restart 180
ROLES_SETTLED_MAX=$((600 + 300 + 120 + RECEIVER_WAIT + 180))

HEALTHY_AT="" VIEW_OK_AT="" RESTART_AT=""
FSFO_BEFORE="" CRON_NEXT="" ROLE_SWITCHBACK=null ROLE_RESTART=null COLLECTOR_RESTARTED=false COLLECTOR_RESTART_REASON=""
STATE_BEFORE="" STATE_AFTER=""
NET_ARMED=false NET_CANCELLED=false NET_ARMED_AT="" NET_NOTE="" LINGER=""

# minutes until the next managed backup cron time (the list of cron_near, same on both VMs)
next_backup_due() {
  local t f d best=99999 m; t=$(host_minute_of_day) || return 1
  for f in 45 105 165 285 525 765 1005 1245; do
    for d in 0 1440; do m=$((f + d - t)); [ "$m" -ge 0 ] && [ "$m" -lt "$best" ] && best=$m; done
  done
  echo "$best"
}
# fsfo_summary: protection mode, fast-start failover state, threshold, active target, Shutdown Primary and Auto-reinstate of the broker, one line
fsfo_summary() {
  { dg_up 'show configuration' | sed -n 's/^ *\(Protection Mode\): *\(.*[^ ]\) *$/\1=\2/p'
    dg_up 'show fast_start failover' | sed -n -e 's/^\(Fast-Start Failover\): *\(.*[^ ]\) *$/\1=\2/p' -e 's/^ *\(Threshold\|Active Target\|Shutdown Primary\|Auto-reinstate\): *\(.*[^ ]\) *$/\1=\2/p'
  } | tr '\n' ';'
}

# safety net: a transient user timer of this box that runs restore-roles.sh when the scenario's shell cannot;
# arm it before the fault, cancel it after a revert that returned 0. It does not survive a reboot of the box.
arm_net() {
  LINGER=$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null) || LINGER=unknown
  local out
  out=$(systemd-run --user --unit="$NET_UNIT" --description="obenhub $SCENARIO safety net: restore-roles.sh" --on-active="$NET_DELAY" "$LAB_DIR/scripts/restore-roles.sh" 2>&1) || { NET_NOTE="systemd-run failed: $(tr '\n' ' ' <<<"$out" | cut -c1-200)"; return 1; }
  NET_ARMED=true; NET_ARMED_AT=$(date +%s)
}
# a transient unit that fired and failed stays loaded (failed) until reset-failed
unit_loaded() { [ "$(systemctl --user show -p LoadState --value "$1" 2>/dev/null)" = loaded ]; }
net_present() { unit_loaded "$NET_UNIT.timer" || unit_loaded "$NET_UNIT.service"; }
cancel_net() {
  [ "$NET_ARMED" = true ] || return 0
  systemctl --user stop "$NET_UNIT.timer" "$NET_UNIT.service" 2>/dev/null
  systemctl --user reset-failed "$NET_UNIT.timer" "$NET_UNIT.service" 2>/dev/null
  if net_present; then NET_NOTE="the safety net unit is still loaded after stop and reset-failed"; return 1; fi
  NET_CANCELLED=true
}

# role_view: what the sql_query pack and the oracledb receiver report now, as JSON
role_view() {
  local now s r
  now=$(date +%s)
  s=$(curl -fsS "$VM/api/v1/query" --data-urlencode 'query=last_over_time(oracledb.database.primary[1m])' \
    | jq -c '[.data.result[] | {id: .metric["service.instance.id"], role: .metric["oracledb.database.role"], primary: (.value[1] | tonumber)}] | sort_by(.id, .role)') || s=null
  r=$(curl -fsS "$VM/api/v1/query" --data-urlencode 'query=tlast_over_time(oracledb.processes.usage[10m])' \
    | jq -c --argjson now "$now" '[.data.result[] | {id: .metric["service.instance.id"], role: .metric["oracle.db.role"], open_mode: .metric["oracle.db.open_mode"], newest_sample_age_s: ($now - (.value[1] | tonumber) | floor)}]') || r=null
  jq -n -c --argjson s "${s:-null}" --argjson r "${r:-null}" '{sql_query_primary_flag: $s, oracledb_receiver_series: $r}'
}
# receiver_fresh [SINCE]: the receiver's newest sample of CDB19 is younger than 45 s and, when SINCE (epoch) is given, newer than SINCE
receiver_fresh() {
  local t
  # max(): after a Collector restart the old and the new label set are both in the window
  t=$(vm_query "max(tlast_over_time(oracledb.processes.usage{service.instance.id=\"$PRIMARY_SID\"}[10m]))") || return 1
  [ -n "$t" ] && [ "${t%.*}" -gt "${1:-0}" ] && [ "$(($(date +%s) - ${t%.*}))" -lt 45 ]
}
# receiver_role: oracle.db.role and oracle.db.open_mode of the receiver's newest series of CDB19, "ROLE|MODE"
receiver_role() {
  curl -fsS "$VM/api/v1/query" --data-urlencode "query=tlast_over_time(oracledb.processes.usage{service.instance.id=\"$PRIMARY_SID\"}[3m])" \
    | jq -r '[.data.result[]] | sort_by(.value[1] | tonumber) | (last // {}) | (.metric // {}) | (.["oracle.db.role"] // "none") + "|" + (.["oracle.db.open_mode"] // "none")'
}
# switchback_view_ok: the sql_query flags show exactly CDB19 primary 1 and CDB19_STBY standby 0 in the last 30 s
switchback_view_ok() {
  [ "$(curl -fsS "$VM/api/v1/query" --data-urlencode 'query=last_over_time(oracledb.database.primary[30s])' \
    | jq -r '[.data.result[] | .metric["service.instance.id"] + ":" + .metric["oracledb.database.role"] + ":" + .value[1]] | sort | join(",")')" = "CDB19:PRIMARY:1,CDB19_STBY:PHYSICAL STANDBY:0" ]
}
# target_ok: the broker's active target is cdb19_stby and the primary is synchronized
target_ok() { dg "$PRIMARY_SID" 'show fast_start failover' | grep '^ *Active Target: *cdb19_stby' >/dev/null && sync_ok; }

# alert_log SINCE UNTIL: every delivered notification of the window (RFC 3339 times, no Watchdog) in order, as JSON
# [time, "Alert:instance", status]; a notification is one Alertmanager group, repeats included
alert_log() {
  vl "_time:>$1 _time:<=$2 status:* -commonLabels.alertname:=Watchdog | sort by (_time) | fields _time, commonLabels.alertname, commonLabels.service_instance_id, status" \
    | jq -s -c 'map([._time, .["commonLabels.alertname"] + ":" + (.["commonLabels.service_instance_id"] // ""), .status])'
}
# iso_of EPOCH: the epoch as vl wants it
iso_of() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%S.%3NZ; }
# net_json: the safety net for the record
net_json() {
  jq -n -c --arg u "$NET_UNIT" --argjson d "$NET_DELAY" --argjson a "$NET_ARMED" --argjson c "$NET_CANCELLED" --arg n "$NET_NOTE" --arg l "$LINGER" \
    '{unit: $u, delay_s: $d, armed: $a, cancelled: $c, note: $n, linger: $l}'
}

# roles_preflight: lab_precondition of these scenarios, on top of the adapter's
eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
roles_preflight() {
  local h rc
  # first, so that every state read below is from the moment of the fault, not up to the window earlier
  wait_cron_clear || { PRE_ERR=${PRE_ERR:-"a managed backup cron job fires within ${BK_NEAR_BEFORE} minutes before to ${BK_NEAR_AFTER} after now (VM clock) after ${BK_WAIT_CLEAR}s of waiting"}; return 1; }
  wait_until "$SETTLE_TIMEOUT" "only Watchdog active in Alertmanager" am_clean || { PRE_ERR="Alertmanager not clean after the backup window: $(am_active | tr '\n' ' ')"; return 1; }
  base_pre || return 1
  STATE_BEFORE="$(inst_state "$PRIMARY_SID") / $(inst_state "$STANDBY_SID")"
  [ "$STATE_BEFORE" = 'OPEN|PRIMARY|READ WRITE / MOUNTED|PHYSICAL STANDBY|MOUNTED' ] || { PRE_ERR="roles are not the lab's (CDB19 / CDB19_STBY: $STATE_BEFORE); lab/oracle/scripts/restore-roles.sh"; return 1; }
  sync_ok || { PRE_ERR="the primary is not SYNCHRONIZED at its protection level"; return 1; }
  FSFO_BEFORE=$(fsfo_summary)
  for h in 'Protection Mode=MaxAvailability' 'Fast-Start Failover=Enabled in Zero Data Loss Mode' 'Threshold=30 seconds' 'Active Target=cdb19_stby' 'Shutdown Primary=TRUE' 'Auto-reinstate=TRUE'; do
    grep -qF "$h;" <<<"$FSFO_BEFORE" || { PRE_ERR="broker fast-start failover settings lack '$h' (read: $FSFO_BEFORE)"; return 1; }
  done
  [ "$(ora_sql "$PRIMARY_SID" <<<'SELECT flashback_on FROM v$database;')" = YES ] || { PRE_ERR="flashback is not on for $PRIMARY_SID (reinstatement needs it)"; return 1; }
  for h in "$PRIMARY_HOST" "$STANDBY_HOST"; do
    rman_running "$h"; rc=$?
    [ "$rc" = 1 ] || { PRE_ERR="an RMAN process (rman or rman-backup.sh) runs on $h (or the host cannot be read: status $rc)"; return 1; }
  done
  ! net_present || { PRE_ERR="the safety net unit $NET_UNIT is already present (systemctl --user stop $NET_UNIT.timer $NET_UNIT.service; systemctl --user reset-failed $NET_UNIT.timer $NET_UNIT.service)"; return 1; }
  CRON_NEXT=$(next_backup_due) || { PRE_ERR="cannot read the clock of $PRIMARY_HOST"; return 1; }
  log "guard ok: $STATE_BEFORE; $FSFO_BEFORE next managed backup cron time in $CRON_NEXT min"
}

# roles_settled: after restore_roles returned 0, wait for the healthy synchronized pair, compare the instance states with
# the ones before the run, and check what the collectors report about the roles; restart the Collector when the oracledb
# receiver's role labels differ from the database (it reads them once at its start). Adds to FAILS, returns 1 on a failure.
roles_settled() {
  local rc=0 st
  wait_until 600 "pair healthy in its lab roles" healthy_pair || { FAILS+=("pair not healthy 600 s after the roles were restored"); rc=1; }
  HEALTHY_AT=$(date +%s)
  wait_until 300 "synchronized with target cdb19_stby" target_ok || { FAILS+=("fast-start failover not SYNCHRONIZED with target cdb19_stby 300 s after the restore"); rc=1; }
  STATE_AFTER="$(inst_state "$PRIMARY_SID") / $(inst_state "$STANDBY_SID")"
  [ "$STATE_AFTER" = "$STATE_BEFORE" ] || { FAILS+=("instance states after the revert differ from before: $STATE_AFTER vs $STATE_BEFORE"); rc=1; }
  # roles as the collectors report them, once the old role series have aged out of the window
  wait_until 120 "sql_query flags show CDB19 primary and CDB19_STBY standby" switchback_view_ok && VIEW_OK_AT=$(date +%s)
  wait_until "$RECEIVER_WAIT" "oracledb receiver emitting for $PRIMARY_SID" receiver_fresh
  ROLE_SWITCHBACK=$(role_view) || ROLE_SWITCHBACK=null
  log "role view after the restore: $ROLE_SWITCHBACK"
  st=$(receiver_role) || st=""
  if [ "$st" != 'PRIMARY|READ WRITE' ]; then
    COLLECTOR_RESTART_REASON="receiver labels '${st:-none}' for CDB19, the database is PRIMARY|READ WRITE (or the receiver emits nothing)"
  elif ! receiver_fresh; then
    COLLECTOR_RESTART_REASON="receiver not emitting for CDB19 ${RECEIVER_WAIT}s after the restore"
  fi
  if [ -n "$COLLECTOR_RESTART_REASON" ]; then
    log "restarting otelcol-contrib on $OBSERVER_HOST: $COLLECTOR_RESTART_REASON"
    retry rn "$OBSERVER_HOST" systemctl restart otelcol-contrib || { FAILS+=("otelcol-contrib restart on $OBSERVER_HOST failed three times"); rc=1; }
    COLLECTOR_RESTARTED=true
    RESTART_AT=$(date +%s)
    wait_until 180 "oracledb receiver emitting after the restart" receiver_fresh "$RESTART_AT" || { FAILS+=("receiver not emitting for $PRIMARY_SID 180 s after the Collector restart"); rc=1; }
    ROLE_RESTART=$(role_view) || ROLE_RESTART=null
  fi
  return "$rc"
}
