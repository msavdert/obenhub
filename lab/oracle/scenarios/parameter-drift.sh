#!/usr/bin/env bash
# Scenario parameter-drift (ADR 0010 tier 3, group 9): one harmless dynamic initialization parameter of the CDB19 primary on ora-au-lab is changed in memory only (ALTER SYSTEM SET <param> = <old + 1> SCOPE=MEMORY, root container) and put back to the exact old value. The parameter is PD9_PARAM, control_file_record_keep_time (the only accepted value; 21 in the lab: days a reusable control file record is kept; the 19c Reference says it is the minimum number of days before a record can be reused, so one day more changes nothing that is not already in the control file's slack).
# Expectation, derived from packs/oracledb-dg/rules.yml and queries-slow.yaml: the slow receiver (sql_query/primary_slow, every 5 minutes, primary only) reports oracledb.parameter.value for the parameter at the new value and oracledb.parameter.drifted 1 (the value in effect differs from the server parameter file, which still holds the old value); OracleParameterChanged (info, no hold) fires for the parameter and resolves 15 to 20 minutes after the sample that shows the old value again. The run reads the series back, then the alert, then the restore.
# Why control_file_record_keep_time: it is in the server parameter file (V$SPPARAMETER ISSPECIFIED TRUE), so after the restore the value in effect equals the file and the drifted series must read 0, which proves the restore. A parameter that is not in the file (undo_retention was measured by hand on 2026-12-16: ISDEFAULT stays TRUE after SET SCOPE=MEMORY) never reads drifted 1, so the run could not pass its inject step with it; the option was removed.
# Pre-flight refusals (all before any change): PD9_PARAM is not control_file_record_keep_time; the pair is not healthy and SYNCHRONIZED; the parameter is not an integer parameter changeable with ALTER SYSTEM IMMEDIATE at CON_ID 0, has a value that is not a plain integer; the net unit exists; the series of the parameter is missing from VictoriaMetrics or does not equal the value in the database, or reads drifted 1; OracleParameterChanged is pending or firing; the other listed parameters or the newest patch changed in the last 15 minutes (the alert would not be ours) or the release has other than one series in the last day; OracleStandardViolated is active or the redo and control file standard series do not read the lab baseline (3 single member redo groups, 1 control file standard violation 0).
# Revert: from the shared exit trap (also on Ctrl-C and when the inject failed half way), idempotent, three attempts: ALTER SYSTEM SET <param> = <old> SCOPE=MEMORY when the value in effect is not the old one, then read V$SYSTEM_PARAMETER back (must equal the old value and ISMODIFIED stays as the SET left it, read and recorded) and V$SPPARAMETER (must still equal the file value recorded before: nothing was written to it); the net timer is stopped last. The net: a transient systemd timer on the primary host (NET_AFTER 3000 s) runs the same SET as the oracle user, so a dead control machine does not leave the value changed.
# Not touched: the server parameter file (SCOPE=MEMORY only, never BOTH or SPFILE), the standby (the slow receiver does not read it, so no series from it is expected: asserted), broker managed parameters (log_archive_dest_n, fal_server and the like are not in the list and not set).
# Duration: the step is read after at most one 5 minute sample, the alert is up at once, and it resolves 15 to 20 minutes after the sample that shows the old value again (the value arm of the rule: the window of 15 minutes holds both values for 10 minutes, then the first sample differs from the one before for 5 more), once; the script then checks that the expression of the rule is empty; a run is about 25 minutes (trial 2026-12-16: detect 296.3 s, resolved 1197.6 s after the revert).
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PARAM=${PD9_PARAM:-control_file_record_keep_time}
NET=obenhub-pd9-net
ALERT=OracleParameterChanged
EXPECT=("OracleParameterChanged:$PRIMARY_SID")
ALLOW=()
# first sample after the change is at most 5 minutes plus the Collector's batching; the alert is evaluated every 15 s
DETECT_WAIT=480
DETECT_TIMEOUT=900
DETECT_DEADLINE=900
HOLD_AFTER_DETECT=0
NET_AFTER=3000
# the alert ends 15 minutes after the sample that shows the old value again, plus one sample interval and the evaluation
RESOLVE_TIMEOUT=2400
SETTLE_TIMEOUT=600
SERIES_TIMEOUT=480

START_AT="" STOP_AT="" NET_TRIED="" SET_TRIED="" OLD="" NEW="" FILE_BEFORE="" FILE_AFTER="" ISDEF_BEFORE="" ISDEF_AFTER="" MOD_BEFORE="" MOD_DURING="" MOD_AFTER=""
LAG_BEFORE="" LAG_DURING="" LAG_AFTER="" DETECT_AT="" VAL_AT="" DRIFT_AT="" VAL_BACK_S="" DRIFT_BACK_S="" PENDING_N=none STANDBY_SERIES=none OTHER_PARAMS=none
STD_REDO="" STD_CTL="" STD_ALERT=none VERSIONS=none RESTORE_OK=""

# the net, run as oracle by the timer unit (env: ORACLE_*, PARAM, OLD): put the value back when it differs; exit 0 when the value in effect is the old one afterwards
read -r -d '' NET_SCRIPT <<'NET_EOF'
export PATH="$ORACLE_HOME/bin:$PATH"
sqlplus -s -L '/ as sysdba' <<SQL
whenever sqlerror exit 4
set serveroutput on
DECLARE
  v VARCHAR2(4000);
BEGIN
  SELECT value INTO v FROM v\$system_parameter WHERE name = '$PARAM' AND con_id = 0;
  IF v <> '$OLD' THEN
    EXECUTE IMMEDIATE 'ALTER SYSTEM SET $PARAM = $OLD SCOPE=MEMORY';
  END IF;
END;
/
exit 0
SQL
NET_EOF
oracle_home() { rn "$PRIMARY_HOST" awk -F: -v s="$PRIMARY_SID" '$1==s {print $2}' /etc/oratab; }

# param_row: "<value>|<isdefault>|<ismodified>|<issys_modifiable>|<type>" of the parameter at CON_ID 0 (PARAM is validated in the pre-flight before any use)
param_row() { ora_sql "$PRIMARY_SID" <<<"SELECT value || '|' || isdefault || '|' || ismodified || '|' || issys_modifiable || '|' || type FROM v\$system_parameter WHERE name = '$PARAM' AND con_id = 0;" | tr -d '\r' | sed 's/^ *//; s/ *$//'; }
param_value() { local r; r=$(param_row) || return 1; echo "${r%%|*}"; }
# file_value: the DISPLAY_VALUE of the server parameter file row for the parameter, "-" when it is not specified there
file_value() { ora_sql "$PRIMARY_SID" <<<"SELECT NVL(MAX(display_value), '-') FROM v\$spparameter WHERE name = '$PARAM' AND isspecified = 'TRUE' AND ordinal = 1;" | tr -d '[:space:]'; }
set_param() { # VALUE
  local out
  [[ $1 =~ ^[0-9]+$ ]] || { log "set_param: '$1' is not a plain integer"; return 1; }
  out=$(ora_sql "$PRIMARY_SID" <<<"ALTER SYSTEM SET $PARAM = $1 SCOPE=MEMORY;") || { log "set_param: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"; return 1; }
  ! grep -q -E 'ORA-|SP2-' <<<"$out" || { log "set_param: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"; return 1; }
}
# series value of the parameter on the primary (latest sample in the last 6 minutes), empty when none
series_val() { vm_query "max(last_over_time(oracledb.parameter.value{service.instance.id=\"$PRIMARY_SID\",oracledb.parameter.name=\"$PARAM\"}[6m]))"; }
series_drift() { vm_query "max(last_over_time(oracledb.parameter.drifted{service.instance.id=\"$PRIMARY_SID\",oracledb.parameter.name=\"$PARAM\"}[6m]))"; }
alert_n() { vm_query "(count(ALERTS{alertname=\"$ALERT\",alertstate=~\"pending|firing\",service.instance.id=\"$PRIMARY_SID\"}) or vector(0))"; }
alert_gone() { [ "$(alert_n)" = 0 ]; }
# the value and patch arms of the rule (packs/oracledb-dg/rules.yml) for one instance, as a count of changed series: changed inside the
# last 15 minutes, or the first sample of the window differs from the last one before it (a change across a gap)
chg_n() { # METRIC SELECTOR-WITHOUT-BRACES
  local m=$1 s=$2
  vm_query "(count((min_over_time($m{$s}[15m]) != max_over_time($m{$s}[15m])) or (first_over_time($m{$s}[15m]) != last_over_time($m{$s}[1d] offset 15m))) or vector(0))"
}
# the whole expression of the alert for the instance: the two change arms, the drift arm (10 minute window) and the release arm
rule_n() {
  local sel="service.instance.id=\"$PRIMARY_SID\"" a b c d
  a=$(chg_n oracledb.parameter.value "$sel") && b=$(chg_n oracledb.sqlpatch.latest_id "$sel") || return 1
  c=$(vm_query "(count(max_over_time(oracledb.parameter.drifted{$sel}[10m]) > 0) or vector(0))") || return 1
  d=$(vm_query "(count(last_over_time(oracledb.instance.version{$sel}[15m]) unless on (service.instance.id, obenhub.cluster.name, oracledb.version) last_over_time(oracledb.instance.version{$sel}[1d] offset 15m) and on (service.instance.id, obenhub.cluster.name) last_over_time(oracledb.instance.version{$sel}[1d] offset 15m)) or vector(0))") || return 1
  echo $((a + b + c + d))
}
rule_empty() { [ "$(rule_n)" = 0 ]; }
# net state, "<timer> <service>" load states
net_state() { rn "$PRIMARY_HOST" systemctl show -p LoadState --value "$NET.timer" "$NET.service" | tr -s '\n' ' ' | sed 's/ *$//'; }
net_stop() {
  rn "$PRIMARY_HOST" systemctl stop "$NET.timer" "$NET.service" >/dev/null 2>&1
  rn "$PRIMARY_HOST" systemctl reset-failed "$NET.timer" "$NET.service" >/dev/null 2>&1
  [ "$(net_state)" = "not-found not-found" ]
}
restored() { [ "$(param_value)" = "$OLD" ]; }

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  local row v n
  base_pre || return 1
  case "$PARAM" in control_file_record_keep_time) ;; *) PRE_ERR="PD9_PARAM '$PARAM' is not control_file_record_keep_time"; return 1 ;; esac
  row=$(param_row) || { PRE_ERR="cannot read V\$SYSTEM_PARAMETER of $PRIMARY_SID"; return 1; }
  [[ $row =~ ^[0-9]+\|(TRUE|FALSE)\|[A-Z_]+\|IMMEDIATE\|3$ ]] || { PRE_ERR="$PARAM at CON_ID 0 reads '$row': expected '<integer>|<isdefault>|<ismodified>|IMMEDIATE|3' (an integer parameter changeable with ALTER SYSTEM at once)"; return 1; }
  OLD=${row%%|*}; v=${row#*|}; ISDEF_BEFORE=${v%%|*}; v=${v#*|}; MOD_BEFORE=${v%%|*}
  # ISMODIFIED is not refused: it stays MODIFIED after every ALTER SYSTEM until the instance restarts (manual step 2026-12-16: value restored, ISMODIFIED still MODIFIED), so a refusal would make the second run impossible.
  NEW=$((OLD + 1))
  FILE_BEFORE=$(file_value) || { PRE_ERR="cannot read V\$SPPARAMETER of $PRIMARY_SID"; return 1; }
  [ -n "$FILE_BEFORE" ] || { PRE_ERR="V\$SPPARAMETER returned nothing for $PARAM"; return 1; }
  if [ "$PARAM" = control_file_record_keep_time ]; then
    [ "$FILE_BEFORE" != - ] || { PRE_ERR="$PARAM is not in the server parameter file: the restore proof by the drifted series needs it there"; return 1; }
    [ "$FILE_BEFORE" = "$OLD" ] || { PRE_ERR="$PARAM is $OLD in memory and '$FILE_BEFORE' in the server parameter file: drift before the change"; return 1; }
  fi
  n=$(net_state)
  [ "$n" = "not-found not-found" ] || { PRE_ERR="the unit $NET.timer or $NET.service already exists on $PRIMARY_HOST (load states '$n'; stop it and reset-failed first)"; return 1; }
  sync_ok || { PRE_ERR="the pair is not SYNCHRONIZED (protection level and fast-start failover status)"; return 1; }
  [ "$(vm_query "count(last_over_time(oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}[2m]))")" -ge 1 ] 2>/dev/null \
    || { PRE_ERR="the receiver reports no heartbeat for $PRIMARY_SID"; return 1; }
  v=$(series_val); [ "$v" = "$OLD" ] || { PRE_ERR="oracledb.parameter.value of $PARAM reads '$v' in VictoriaMetrics, the database says $OLD (series missing, slow receiver not deployed, or a change not yet sampled)"; return 1; }
  v=$(series_drift); [ "$v" = 0 ] || { PRE_ERR="oracledb.parameter.drifted of $PARAM reads '$v', not 0, before the change"; return 1; }
  [ "$(alert_n)" = 0 ] 2>/dev/null || { PRE_ERR="$ALERT is already pending or firing for $PRIMARY_SID"; return 1; }
  v=$(chg_n oracledb.parameter.value "service.instance.id=\"$PRIMARY_SID\"")
  [ "$v" = 0 ] 2>/dev/null || { PRE_ERR="$v listed parameter(s) of $PRIMARY_SID changed value in the last 15 minutes: the alert would not be ours"; return 1; }
  VERSIONS=$(vm_query "count(last_over_time(oracledb.instance.version{service.instance.id=\"$PRIMARY_SID\"}[1d]))")
  [ "$VERSIONS" = 1 ] 2>/dev/null || { PRE_ERR="oracledb.instance.version has $VERSIONS series in the last day, expected 1"; return 1; }
  v=$(chg_n oracledb.sqlpatch.latest_id "service.instance.id=\"$PRIMARY_SID\"")
  [ "$v" = 0 ] 2>/dev/null || { PRE_ERR="the newest patch id of $PRIMARY_SID changed in the last 15 minutes: the alert would not be ours"; return 1; }
  STD_REDO=$(vm_query "max(last_over_time(oracledb.standard.violation.count{service.instance.id=\"$PRIMARY_SID\",oracledb.standard.name=\"redo_group_single_member\"}[6m]))")
  STD_CTL=$(vm_query "max(last_over_time(oracledb.standard.violation.count{service.instance.id=\"$PRIMARY_SID\",oracledb.standard.name=\"control_file_single\"}[6m]))")
  [ "$STD_REDO" = 3 ] && [ "$STD_CTL" = 0 ] || { PRE_ERR="standards read redo_group_single_member '$STD_REDO' and control_file_single '$STD_CTL', the lab baseline is 3 and 0"; return 1; }
  [ "$(vm_query "(count(ALERTS{alertname=\"OracleStandardViolated\",alertstate=~\"pending|firing\"}) or vector(0))")" = 0 ] 2>/dev/null \
    || { PRE_ERR="OracleStandardViolated is pending or firing"; return 1; }
  LAG_BEFORE=$(lag_pair)
  log "$PARAM is $OLD in memory (ISDEFAULT $ISDEF_BEFORE, file '$FILE_BEFORE'), the series reads it, no change in 15 minutes, no standard alert; the run sets $NEW with SCOPE=MEMORY; lag before (transport apply) $LAG_BEFORE"
}

inject() {
  local OH t0 now a b
  OH=$(oracle_home) && [ -n "$OH" ] || { FAILS+=("cannot resolve ORACLE_HOME of $PRIMARY_SID from /etc/oratab on $PRIMARY_HOST: nothing changed"); return 1; }
  NET_TRIED=1
  START_AT=$(date +%s)
  # the net first: it covers a half-made state
  rn "$PRIMARY_HOST" systemd-run --unit="$NET" --collect --quiet --on-active="$NET_AFTER" --uid=oracle \
    --setenv=ORACLE_SID="$PRIMARY_SID" --setenv=ORACLE_HOME="$OH" --setenv=PATH="/usr/bin:/bin" --setenv=PARAM="$PARAM" --setenv=OLD="$OLD" \
    bash -c "$NET_SCRIPT" || { FAILS+=("systemd-run of the net timer $NET failed"); return 1; }
  SET_TRIED=1
  set_param "$NEW" || { FAILS+=("ALTER SYSTEM SET $PARAM = $NEW SCOPE=MEMORY failed"); return 1; }
  a=$(param_row) || a=""
  v_after_set=${a%%|*}
  [ "$v_after_set" = "$NEW" ] || { FAILS+=("$PARAM reads '$v_after_set' after the SET, expected $NEW"); return 1; }
  a=${a#*|}; ISDEF_AFTER=${a%%|*}; a=${a#*|}; MOD_DURING=${a%%|*}
  FILE_AFTER=$(file_value) || FILE_AFTER=""
  [ "$FILE_AFTER" = "$FILE_BEFORE" ] || { FAILS+=("the server parameter file value of $PARAM is '$FILE_AFTER' after a SCOPE=MEMORY set, it was '$FILE_BEFORE'"); return 1; }
  log "set $PARAM = $NEW in memory (ISDEFAULT $ISDEF_AFTER, ISMODIFIED $MOD_DURING, file still '$FILE_AFTER')"
  # detection = the value series at the new value and the drifted series at 1 (the receiver reads every 5 minutes)
  t0=$(date +%s)
  while :; do
    a=$(series_val); b=$(series_drift)
    [ "$a" = "$NEW" ] && [ "$b" = 1 ] && break
    now=$(date +%s)
    if [ $((now - t0)) -ge "$DETECT_WAIT" ]; then
      FAILS+=("the series did not reach value $NEW and drifted 1 within ${DETECT_WAIT}s (read '$a' '$b')")
      return 1
    fi
    sleep 10
  done
  VAL_AT=$(now_ts)
  log "the series read back: value $a, drifted $b, $(($(date +%s) - START_AT)) s after the start"
  return 0
}

after_detect() {
  local rc=0 base=${START_AT:-0} now v
  now=$(date +%s)
  # no series from the standby (not read), no listed parameter other than ours changed or drifted, the standards and the release unchanged
  v=$(vm_query "count(last_over_time({__name__=~\"oracledb.parameter.(value|drifted)|oracledb.standard.violation.count|oracledb.instance.version|oracledb.sqlpatch.latest_id\",service.instance.id=\"$STANDBY_SID\"}[$((now - base + 60))s])) or vector(0)")
  STANDBY_SERIES=${v:-none}
  [ "$STANDBY_SERIES" = 0 ] || { FAILS+=("the standby $STANDBY_SID has series of the group ($STANDBY_SERIES): the slow receiver reads the primary only"); rc=1; }
  v=$(vm_query "count(last_over_time(oracledb.parameter.drifted{service.instance.id=\"$PRIMARY_SID\",oracledb.parameter.name!=\"$PARAM\"}[6m]) > 0) or vector(0)")
  OTHER_PARAMS=${v:-none}
  [ "$OTHER_PARAMS" = 0 ] || { FAILS+=("$OTHER_PARAMS other listed parameter(s) read drifted 1 during the run"); rc=1; }
  v=$(chg_n oracledb.parameter.value "service.instance.id=\"$PRIMARY_SID\",oracledb.parameter.name!=\"$PARAM\"")
  [ "$v" = 0 ] || { FAILS+=("$v other listed parameter(s) changed value during the run"); rc=1; }
  v=$(vm_query "count(ALERTS{alertname=\"OracleParameterChanged\",alertstate=~\"pending|firing\",service.instance.id=\"$PRIMARY_SID\",oracledb.parameter.name!=\"$PARAM\"}) or vector(0)")
  [ "$v" = 0 ] || { FAILS+=("OracleParameterChanged is active for $v item(s) other than $PARAM"); rc=1; }
  v=$(vm_query "(count(ALERTS{alertname=\"OracleStandardViolated\",alertstate=~\"pending|firing\"}) or vector(0))")
  STD_ALERT=${v:-none}
  [ "$STD_ALERT" = 0 ] || { FAILS+=("OracleStandardViolated is active during the run ($STD_ALERT)"); rc=1; }
  LAG_DURING=$(lag_pair)
  return "$rc"
}

revert() {
  local rc=0 t0 row v
  [ -n "$NET_TRIED" ] || return 0
  STOP_AT=$(date +%s)
  if [ -n "$SET_TRIED" ]; then
    # only when the value in effect is not the old one: the SET back is idempotent either way
    if ! restored; then
      retry set_param "$OLD" || { FAILS+=("ALTER SYSTEM SET $PARAM = $OLD SCOPE=MEMORY failed three times"); rc=1; }
    fi
    row=$(param_row) || row=""
    v=${row%%|*}
    if [ "$v" = "$OLD" ]; then
      RESTORE_OK=1
      v=${row#*|}; ISDEF_AFTER=${v%%|*}; v=${v#*|}; MOD_AFTER=${v%%|*}
      FILE_AFTER=$(file_value) || FILE_AFTER=""
      [ "$FILE_AFTER" = "$FILE_BEFORE" ] || { FAILS+=("the server parameter file value of $PARAM is '$FILE_AFTER' after the restore, it was '$FILE_BEFORE'"); rc=1; }
    else
      FAILS+=("$PARAM reads '$v' after the restore, expected the old value $OLD")
      rc=1
    fi
  fi
  if [ "$rc" = 0 ]; then
    retry net_stop || { FAILS+=("stopping the net timer $NET failed three times (it sets $PARAM back itself $NET_AFTER s after the start)"); rc=1; }
  else
    FAILS+=("the net timer $NET is left armed: the restore did not succeed, it retries $NET_AFTER s after the start")
  fi
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the restore"); rc=1; }
  LAG_AFTER=$(lag_pair)
  # the proof by the series: the value series reads the old value and drifted reads 0 (at most one sample interval plus the batching after the restore)
  if [ -n "$RESTORE_OK" ]; then
    t0=$(date +%s)
    while :; do
      v=$(series_val); row=$(series_drift)
      if [ "$v" = "$OLD" ] && [ "$row" = 0 ]; then
        VAL_BACK_S=$(($(date +%s) - STOP_AT))
        break
      fi
      if [ $(($(date +%s) - t0)) -ge "$SERIES_TIMEOUT" ]; then
        FAILS+=("${SERIES_TIMEOUT}s after the restore the series read value '$v' (old $OLD) and drifted '$row' (0 expected; ISDEFAULT after the restore '$ISDEF_AFTER', file '$FILE_AFTER')")
        rc=1
        break
      fi
      sleep 10
    done
  fi
  return "$rc"
}

extra_checks() {
  # the alert is resolved here (waited for above), so the expression of the rule must be empty for the instance; a longer wait would hide a
  # second firing (the earlier form of the rule had one 15 minutes after the first change; the next scenario's window would report a later one)
  wait_until 60 "the expression of OracleParameterChanged is empty for $PRIMARY_SID" rule_empty || FAILS+=("the expression of $ALERT still returns $(rule_n) series for $PRIMARY_SID 60 s after the alert resolved")
  [ "$(alert_n)" = 0 ] 2>/dev/null || FAILS+=("$ALERT is active again for $PRIMARY_SID after it resolved")
  local a=${START_AT:-} b=${STOP_AT:-} sv sd hb hbs err
  [ -n "$a" ] && [ -n "$b" ] || return 0
  sv=$(series_stats "oracledb.parameter.value{service.instance.id=\"$PRIMARY_SID\",oracledb.parameter.name=\"$PARAM\"}" "$a" "$b" 300) || sv=null
  sd=$(series_stats "oracledb.parameter.drifted{service.instance.id=\"$PRIMARY_SID\",oracledb.parameter.name=\"$PARAM\"}" "$a" "$b" 300) || sd=null
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hbs=null
  err=$(collector_errors "$START_AT" "$b") || err=null
  EXTRA_JSON=$(jq -n -c --argjson s0 "$START_AT" --argjson b "$b" --argjson sv "${sv:-null}" --argjson sd "${sd:-null}" \
    --argjson hb "${hb:-null}" --argjson hbs "${hbs:-null}" --argjson err "${err:-null}" --arg param "$PARAM" --arg old "$OLD" --arg new "$NEW" \
    --arg fb "$FILE_BEFORE" --arg fa "$FILE_AFTER" --arg idb "$ISDEF_BEFORE" --arg ida "$ISDEF_AFTER" --arg mb "$MOD_BEFORE" --arg md "$MOD_DURING" --arg ma "$MOD_AFTER" \
    --arg vat "$VAL_AT" --arg back "$VAL_BACK_S" --arg stby "$STANDBY_SERIES" --arg others "$OTHER_PARAMS" --arg sa "$STD_ALERT" --arg sr "$STD_REDO" --arg sc "$STD_CTL" --arg ver "$VERSIONS" \
    --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" \
    '{parameter: $param, old_value: $old, new_value: $new, scope: "MEMORY", start_epoch: $s0, stop_epoch: $b, held_s: ($b - $s0),
      spfile_value: {before: $fb, after_restore: $fa}, isdefault: {before: $idb, during: $ida}, ismodified: {before: $mb, during: $md, after_restore: $ma},
      series_read_back_at: $vat, series_back_to_old_s_after_restore: $back,
      oracledb_receiver: {value_series: $sv, drifted_series: $sd, standby_series: $stby, other_drifted_parameters: $others, release_series_in_1d: $ver},
      standards_baseline: {redo_group_single_member: $sr, control_file_single: $sc, standard_alert_active: $sa},
      heartbeat_primary: $hb, heartbeat_standby: $hbs, collector_log: $err,
      lag_transport_apply_s: {before: $l0, during: $l1, after_stop: $l2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario parameter-drift
