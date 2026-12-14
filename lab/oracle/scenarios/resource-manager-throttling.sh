#!/usr/bin/env bash
# Scenario resource-manager-throttling: in PDB19 of the CDB19 primary (ora-au-lab only) a lab Resource Manager plan LAB_RM_PLAN with the consumer group LAB_RM_GROUP (utilization_limit 10, mgmt_p1 50; OTHER_GROUPS gets the other 50) is enabled with ALTER SYSTEM SET resource_manager_plan = 'LAB_RM_PLAN' SCOPE = MEMORY inside PDB19, three sessions mapped to the group by MODULE_NAME burn CPU in short calls, the group waits on resmgr:cpu quantum, and the scenario expects OracleResourceManagerThrottling for the instance (ADR 0010 tier 2, group 3). CDB19B and CDB26 are never touched, nor the standby, nor the root's resource_manager_plan.
# Why MODULE_NAME and no LAB_ user: the sessions are bequeath SYSDBA like every load scenario of this lab (no password anywhere), so ORACLE_USER would be SYS, and the default mapping puts SYS in SYS_GROUP; the lab mapping is by the module that each session sets itself (DBMS_APPLICATION_INFO), assumed to outrank ORACLE_USER in the default mapping priorities (unverified until the trial; the scenario reads V$SESSION.RESOURCE_CONSUMER_GROUP of its sessions and fails, then reverts, if they are not in LAB_RM_GROUP).
# What touches the CDB plan, read before the trial: "If a PDB resource plan contains CPU or parallel statement queuing directives and a CDB resource plan is not specified, then Resource Manager will automatically enable the DEFAULT_CDB_PLAN plan" (19c Database Reference, RESOURCE_MANAGER_PLAN, read 2026-12-06). The root's parameter stays '' (not written), but V$RSRC_PLAN of the root changes from ORA$INTERNAL_CDB_PLAN to DEFAULT_CDB_PLAN while the PDB plan is on (equal shares for the PDBs, no limits: the lab history shows that DEFAULT_CDB_PLAN did go with a window's PDB plan after the instance start of 2026-12-06 and ended with it, V$RSRC_PLAN_HISTORY). The scenario records the root plan before, during and after, and fails the run if the root plan is not back at ORA$INTERNAL_CDB_PLAN after the revert. DEFAULT_CDB_PLAN has no limits, so no other PDB is limited (PDB19 is the only application PDB); that is the one change outside PDB19 and the reason this is a trial item, not a given.
# CPU safety: the burner unit has CPUQuota 150 % (of 4 vCPU: at most 1.5), CPUWeight 20, RuntimeMaxSec; with the plan's utilization_limit 10 the three sessions were measured (trial 2026-12-06) at about 1.4 CPU of the 4 in total (the limit throttles them to a CPU wait of about 0.9 s per second, it does not hold them to 10 percent), under the OS cap. Unverified: that Resource Manager, and not the OS quota (150 percent is 1.5 CPU, near the 1.4 measured), is what limited the sessions; the 10 percent cap itself was not seen. cpu_count read 2026-12-06: 4 in CDB19 (root, default) and 4 in PDB19 (default, so the PDB sees the instance's CPUs); utilization_limit is assumed to be a percentage of the CPU available to the PDB, which would be 0.4 CPU here (assumption, not confirmed from the documentation). If the limit is not enforced (the group's CPU_WAIT_TIME stays 0 60 s after the start) the scenario fails and reverts at once, the OS cap holding in between. FSFO threshold 30 s: the lag and the pair are read before, during and after.
# Short calls: each call is a 15 s PL/SQL loop, then the next one is sent, so OracleLongActiveCall (60 s in the lab) never sees one call longer than 60 s and OracleLongTransaction has no transaction (no DML).
# Expectation (assumptions until the trial): the group's CPU wait rate is about 3 s per second (three sessions, each held back for most of the time), above the 0.5 default of obenhub.oracledb.resource_manager_wait.limit; the 5 minute increase passes it within about a minute and the hold is 5 minutes, so the alert is expected 6 to 8 minutes after the start. The alert carries oracledb.resource_plan.name=LAB_RM_PLAN and oracledb.scheduler.window.name=none: asserted from ALERTS.
# Maintenance windows: the lab schedule (DBA_SCHEDULER_WINDOWS, read 2026-12-06) is MONDAY..FRIDAY_WINDOW at 22:00 for 4 hours and SATURDAY_WINDOW and SUNDAY_WINDOW at 06:00 for 20 hours, in each container's scheduler time zone (DEFAULT_TIMEZONE of DBA_SCHEDULER_GLOBAL_ATTRIBUTE: Etc/UTC in the root, PST8PDT in PDB19, read 2026-12-09, obenhub-runs/t3g3/p4.log for PDB19; in winter the root's windows therefore open at 22:00 and 06:00 UTC and PDB19's at 06:00 and 14:00 UTC); each enables DEFAULT_MAINTENANCE_PLAN in the root and in PDB19 (V$RSRC_PLAN_HISTORY), which would replace the lab plan when it closes and holds the plan parameter under its own name. A window that is OPEN when the scenario starts (the root's or PDB19's V$RSRC_PLAN_HISTORY has a row with no end time) is closed by the scenario as the first step of inject(), after all read-only pre-flight checks passed: DBMS_SCHEDULER.CLOSE_WINDOW in the root and in PDB19, each attempted on its own (a failure of one does not skip the other); then it waits until no window plan is active and fails the run if one still is, reads the plan parameters and current plans again (the baseline the revert checks; the parameter checks themselves, root empty and PDB plain, already ran in the pre-flight, where an open window is tolerated) and records in window_closed what was actually closed (for example root:SUNDAY_WINDOW,PDB19:SUNDAY_WINDOW; null when none was open). A failed close fails the run before anything is created. The window is NOT reopened by the revert: a closed window stays closed until its next scheduled start, harmless because Oracle opens it again then; closing a window also stops the automatic maintenance tasks running in it (statistics, space advisor, SQL tuning advisor), which are skipped until the next window (Oracle behaviour, unverified: no document read). A window that will OPEN within the run (enabled, with a plan, next start within HOLD_CAP + 1200 s = 2700 s = 45 minutes, asked in the root and inside PDB19, which has its own DBA_SCHEDULER_WINDOWS; the window open now in that container is not counted, since inject() closes it: an open window apparently keeps NEXT_START_DATE at its current start, which made suite oracle-20261207T211417Z-8400b7d refuse on the open MONDAY_WINDOW; inferred from that run, not observed directly) still refuses in the pre-flight: a suite must not reach this scenario in the last 45 minutes before a window starts.
# Guard: the shared pre-flight (pair healthy), PDB19 READ WRITE, resource_manager_plan of PDB19 and the CDB root as read now (the PDB's value is the one restored; it must be a plain name or empty, the root's must be empty; both are checked in the pre-flight also with a window open, and re-read after a close), no enabled window opening within the run, the lab plan, group, mapping and unit absent, no session with the lab module, the receiver reporting the plan and consumer group series, the alert not firing.
# Revert: from the shared exit trap (also on Ctrl-C and when the inject failed half way), idempotent, three attempts, in this order: stop the burner unit (its sessions end; its ExecStopPost sets the PDB plan back by itself when it is still the lab plan, which is also the VM-side net when this shell dies: RuntimeMaxSec ends the unit), set resource_manager_plan of PDB19 back to the value read at the start, wait for the lab sessions to be gone, delete the mapping, plan and group, check that the lab objects are gone, that OTHER_GROUPS still exists in PDB19 and that the PDB's and the root's current plans are the ones recorded at the start, the pair healthy.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-long.sh"

EXPECT=("OracleResourceManagerThrottling:$PRIMARY_SID")
ALLOW=()
DETECT_DEADLINE=900
DETECT_TIMEOUT=900
HOLD_AFTER_DETECT=0
# the rule looks at 5 minutes: after the stop the window still holds the waits for up to 5 minutes
RESOLVE_TIMEOUT=900

PDB=PDB19
UNIT=obenhub-resource-manager-load
# OWNER and TAB: not used by the burner (no lab user, no table); start_holder in lib-long.sh puts both in the unit's environment with set -u, so they carry placeholders
OWNER=LAB_RM_NONE
TAB=none
PLAN=LAB_RM_PLAN
GROUP=LAB_RM_GROUP
MODULE=lab-resource-manager-throttling
HOLD_CAP=1500
SESSIONS=3
CALL_SECS=15

NAME_RE='^[A-Za-z0-9_$#]*$'
WINDOW_RE='^SCHEDULER\[0x[0-9A-Fa-f]+\]:[A-Za-z0-9_$#]+$'
WINDOW_ROOT=none WINDOW_PDB=none WINDOW_CLOSED=""
CON="" PREV_PLAN="" ROOT_PLAN_BEFORE="" PDB_PLAN_BEFORE="" ROOT_PARAM_BEFORE=""
TRIED="" START_AT="" LOAD_AT="" STOP_AT="" LAG_BEFORE="" LAG_DURING="" LAG_AFTER=""
ROOT_PLAN_DURING="" PDB_PLAN_DURING="" ROOT_PLAN_AFTER="" PDB_PLAN_AFTER="" ROOT_PARAM_AFTER=""
GROUPS_SEEN="" WAIT_AFTER_60="" RATE="" ALERT_LABELS="" LOADED_S=""

# the burner, run as oracle inside its unit (env: ORACLE_*, PDB, MODULE, CAP, SESSIONS, CALLSECS): short CPU-bound calls on the database clock
read -r -d '' BURNER <<'BURNER_EOF'
export PATH="$ORACLE_HOME/bin:$PATH"
blk="declare t0 date := sysdate; n number := 0; begin while (sysdate - t0) * 86400 < $CALLSECS loop n := n + sqrt(n + 1); end loop; end;"
one() {
  {
    printf "alter session set container=%s;\nexec dbms_application_info.set_module('%s', null)\n" "$PDB" "$MODULE"
    timeout "$CAP" bash -c 'while :; do printf "%s\n/\n" "$0"; done' "$blk"
  } | sqlplus -s -L '/ as sysdba' >/dev/null
}
for _ in $(seq 1 "$SESSIONS"); do one & done
wait
BURNER_EOF

# the unit's ExecStopPost and the revert's first step: the PDB's plan back to the previous value, only while it is still the lab plan (env: ORACLE_SID, ORACLE_HOME, PDB, PREV_PLAN)
read -r -d '' PLAN_BACK <<'PLAN_BACK_EOF'
export PATH="$ORACLE_HOME/bin:$PATH"
timeout 60 sqlplus -s -L '/ as sysdba' <<SQL
alter session set container=$PDB;
declare
  v varchar2(200);
begin
  select value into v from v\$parameter where name = 'resource_manager_plan';
  if v = 'LAB_RM_PLAN' then
    execute immediate 'alter system set resource_manager_plan = ''$PREV_PLAN'' scope = memory';
  end if;
end;
/
exit
SQL
PLAN_BACK_EOF

plan_param() { in_pdb <<<"SELECT value FROM v\$parameter WHERE name = 'resource_manager_plan';" | tr -d '[:space:]'; }
root_param() { ora_sql "$PRIMARY_SID" <<<"SELECT value FROM v\$system_parameter WHERE name = 'resource_manager_plan' AND con_id = 0;" | tr -d '[:space:]'; }
# the current top plan of a container, from the root as the receiver reads it
top_plan() { ora_sql "$PRIMARY_SID" <<<"SELECT MAX(name) FROM v\$rsrc_plan WHERE is_top_plan = 'TRUE' AND con_id = $1;" | tr -d '[:space:]'; }
# the window whose plan is active in a container now (V$RSRC_PLAN_HISTORY row with no end time), or none; $1 is the CON_ID (1 = root)
open_window() { ora_sql "$PRIMARY_SID" <<<"SELECT NVL(MAX(window_name), 'none') FROM v\$rsrc_plan_history WHERE end_time IS NULL AND con_id = $1;" | tr -d '[:space:]'; }
no_window() { [ "$(open_window 1)" = none ] && [ "$(open_window "$CON")" = none ]; }
# close_window: close the open window of the root and of PDB19, each attempt independent (a failure of one does not skip the other); WINDOW_CLOSED lists what was actually closed, e.g. root:SUNDAY_WINDOW,PDB19:SUNDAY_WINDOW; fails when an ORA- error came back or a window plan is still active 60 s later
close_window() {
  local w rc=0
  WINDOW_CLOSED=""
  w=$(open_window 1)
  if [ "$w" != none ]; then
    if ora_sql "$PRIMARY_SID" <<<"EXEC DBMS_SCHEDULER.CLOSE_WINDOW('$w');" >/dev/null; then
      WINDOW_CLOSED="root:$w"; log "closed window $w in the root"
    else log "closing window $w in the root failed"; rc=1; fi
  fi
  w=$(open_window "$CON")
  if [ "$w" != none ]; then
    if in_pdb >/dev/null <<<"EXEC DBMS_SCHEDULER.CLOSE_WINDOW('$w');"; then
      WINDOW_CLOSED="${WINDOW_CLOSED:+$WINDOW_CLOSED,}PDB19:$w"; log "closed window $w in $PDB"
    else log "closing window $w in $PDB failed"; rc=1; fi
  fi
  wait_until 60 "no window plan active" no_window || rc=1
  return "$rc"
}
# parameters and current plans the revert restores; read when no window is open (the window changes the parameter's display and the current plans); its checks also run in the pre-flight when no window is open, and after a close they are the re-read of what the pre-flight could only see through the window
# read_baseline [open]: with an argument a window is open and only the parameter checks run (the pre-flight). An open window shows in the parameter as SCHEDULER[0x<id>]:<plan> (lab read 2026-12-06 23:39Z, PDB19 under SUNDAY_WINDOW: 'SCHEDULER[0x4D55]:DEFAULT_MAINTENANCE_PLAN'); that value is accepted in the root and in the PDB while a window is open, and the value restored at the end is the one read again after the close (read_baseline without argument). Without it the current plans are read too
read_baseline() {
  PREV_PLAN=$(plan_param); ROOT_PARAM_BEFORE=$(root_param)
  # the window value is accepted only in a container whose own window is open (WINDOW_PDB, WINDOW_ROOT from the pre-flight)
  # limit: an open window hides the persistent value of the parameter, so a value that is not a plain name is only seen in the re-read after the close, and the run then fails with the window already closed (nothing created)
  if [ -n "${1:-}" ] && [ "${WINDOW_PDB:-none}" != none ] && [[ $PREV_PLAN =~ $WINDOW_RE ]]; then :; else
    [[ $PREV_PLAN =~ $NAME_RE ]] || { PRE_ERR="resource_manager_plan of $PDB is '$PREV_PLAN': not a plain name, the revert would not restore it"; return 1; }
  fi
  [ "$PREV_PLAN" != "$PLAN" ] || { PRE_ERR="resource_manager_plan of $PDB is already $PLAN"; return 1; }
  [ -z "$ROOT_PARAM_BEFORE" ] || { [ -n "${1:-}" ] && [ "${WINDOW_ROOT:-none}" != none ] && [[ $ROOT_PARAM_BEFORE =~ $WINDOW_RE ]]; } || { PRE_ERR="resource_manager_plan of the root is '$ROOT_PARAM_BEFORE': the scenario is written for a root without a CDB plan (the root's value is never written)"; return 1; }
  [ -z "${1:-}" ] || return 0
  ROOT_PLAN_BEFORE=$(top_plan 1); PDB_PLAN_BEFORE=$(top_plan "$CON")
  [ -n "$ROOT_PLAN_BEFORE" ] && [ -n "$PDB_PLAN_BEFORE" ] || { PRE_ERR="cannot read the current plans from V\$RSRC_PLAN: '$ROOT_PLAN_BEFORE' '$PDB_PLAN_BEFORE'"; return 1; }
}
objects_left() { in_pdb <<<"SELECT (SELECT COUNT(*) FROM dba_rsrc_plans WHERE plan = '$PLAN') + (SELECT COUNT(*) FROM dba_rsrc_consumer_groups WHERE consumer_group = '$GROUP') + (SELECT COUNT(*) FROM dba_rsrc_group_mappings WHERE consumer_group = '$GROUP') FROM dual;" | tr -d '[:space:]'; }
other_groups() { in_pdb <<<"SELECT COUNT(*) FROM dba_rsrc_consumer_groups WHERE consumer_group = 'OTHER_GROUPS';" | tr -d '[:space:]'; }
objects_gone() { [ "$(objects_left)" = 0 ] && [ "$(other_groups)" = 1 ]; }
sessions_up() { [ "$(module_sessions)" -ge "$SESSIONS" ] 2>/dev/null; }
lab_groups() { ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) FROM v\$session WHERE module = '$MODULE' AND resource_consumer_group = '$GROUP';" | tr -d '[:space:]'; }
in_group() { [ "$(lab_groups)" -ge "$SESSIONS" ]; }
group_wait_ms() { ora_sql "$PRIMARY_SID" <<<"SELECT NVL(SUM(cpu_wait_time), 0) FROM v\$rsrc_consumer_group WHERE name = '$GROUP' AND con_id = $CON;" | tr -d '[:space:]'; }
rate_now() { vm_query "sum(increase(oracledb.consumer_group.cpu_wait.time{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}[$1s])) / $1"; }

drop_objects() {
  local out
  out=$(in_pdb <<SQL
DECLARE
  n NUMBER;
BEGIN
  FOR i IN 1 .. 30 LOOP
    SELECT COUNT(*) INTO n FROM v\$session WHERE module = '$MODULE';
    EXIT WHEN n = 0;
    DBMS_SESSION.SLEEP(2);
  END LOOP;
  DBMS_RESOURCE_MANAGER.CREATE_PENDING_AREA;
  SELECT COUNT(*) INTO n FROM dba_rsrc_group_mappings WHERE consumer_group = '$GROUP';
  IF n > 0 THEN DBMS_RESOURCE_MANAGER.SET_CONSUMER_GROUP_MAPPING(DBMS_RESOURCE_MANAGER.MODULE_NAME, '$MODULE', NULL); END IF;
  SELECT COUNT(*) INTO n FROM dba_rsrc_plans WHERE plan = '$PLAN';
  IF n > 0 THEN DBMS_RESOURCE_MANAGER.DELETE_PLAN_CASCADE('$PLAN'); END IF;
  -- DELETE_PLAN_CASCADE already deletes the group in the pending area (the dictionary view does not show that yet): ORA-29368 then means nothing is left to delete (trial 2026-12-06)
  SELECT COUNT(*) INTO n FROM dba_rsrc_consumer_groups WHERE consumer_group = '$GROUP';
  IF n > 0 THEN
    BEGIN
      DBMS_RESOURCE_MANAGER.DELETE_CONSUMER_GROUP('$GROUP');
    EXCEPTION WHEN OTHERS THEN
      IF SQLCODE != -29368 THEN RAISE; END IF;
    END;
  END IF;
  DBMS_RESOURCE_MANAGER.VALIDATE_PENDING_AREA;
  DBMS_RESOURCE_MANAGER.SUBMIT_PENDING_AREA;
EXCEPTION WHEN OTHERS THEN
  BEGIN DBMS_RESOURCE_MANAGER.CLEAR_PENDING_AREA; EXCEPTION WHEN OTHERS THEN NULL; END;
  RAISE;
END;
/
SQL
  ) || { log "drop_objects: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"; return 1; }
}
plan_back() {
  rn "$PRIMARY_HOST" runuser -u oracle -- env ORACLE_SID="$PRIMARY_SID" ORACLE_HOME="$(oracle_home)" PDB="$PDB" PREV_PLAN="$PREV_PLAN" bash -c "$PLAN_BACK" >/dev/null
  [ "$(plan_param)" = "$PREV_PLAN" ]
}
stop_unit_all() { rn "$PRIMARY_HOST" systemctl stop "$UNIT" >/dev/null 2>&1; unit_down; }

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  local s n m q
  base_pre || return 1
  sync_ok || { PRE_ERR="the pair is not SYNCHRONIZED (protection level and fast-start failover status)"; return 1; }
  s=$(ora_sql "$PRIMARY_SID" <<<"SELECT open_mode FROM v\$containers WHERE name = '$PDB';" | tr -d '\r')
  [ "$s" = 'READ WRITE' ] || { PRE_ERR="$PDB on $PRIMARY_SID is '$s', not READ WRITE"; return 1; }
  CON=$(pdb_con_id)
  [[ $CON =~ ^[0-9]+$ ]] || { PRE_ERR="cannot read the CON_ID of $PDB"; return 1; }
  s=$(unit_load)
  [ "$s" = not-found ] || { PRE_ERR="the unit $UNIT on $PRIMARY_HOST has load state '$s' (stop it first)"; return 1; }
  [ "$(module_sessions)" = 0 ] || { PRE_ERR="a session with MODULE $MODULE exists"; return 1; }
  [ "$(objects_left)" = 0 ] || { PRE_ERR="$PLAN, $GROUP or a mapping to it exists in $PDB (not ours, not dropped)"; return 1; }
  # a window open now is closed in inject(); every refusal is decided here, before any window is closed
  WINDOW_ROOT=$(open_window 1); WINDOW_PDB=$(open_window "$CON")
  [[ $WINDOW_ROOT =~ $NAME_RE && -n $WINDOW_ROOT && $WINDOW_PDB =~ $NAME_RE && -n $WINDOW_PDB ]] || { PRE_ERR="cannot read the open windows from V\$RSRC_PLAN_HISTORY: '$WINDOW_ROOT' '$WINDOW_PDB'"; return 1; }
  if [ "$WINDOW_ROOT" = none ] && [ "$WINDOW_PDB" = none ]; then read_baseline || return 1; else read_baseline open || return 1; fi
  # PDB19 has its own scheduler windows and its own OPEN_WINDOW (trial 2026-12-06): ask both containers
  # the window open now in a container is left out of its count: inject() closes it, and an open window apparently keeps NEXT_START_DATE at its current start (suite oracle-20261207T211417Z-8400b7d refused on the open MONDAY_WINDOW; inferred, not observed directly). Assumed, not re-read after the close: the closed window's next start is outside the run (the lab windows repeat daily or weekly). A window ACTIVE in the scheduler without a V$RSRC_PLAN_HISTORY row (seen 2026-12-06, docs/runbooks/oracledb-dg.md) is not excluded and still refuses: fail-closed
  q="SELECT COUNT(*) FROM dba_scheduler_windows WHERE enabled = 'TRUE' AND resource_plan IS NOT NULL AND next_start_date < SYSTIMESTAMP + NUMTODSINTERVAL($((HOLD_CAP + 1200)), 'SECOND') AND window_name <>"
  n=$(ora_sql "$PRIMARY_SID" <<<"$q '$WINDOW_ROOT';" | tr -d '[:space:]'); m=$(in_pdb <<<"$q '$WINDOW_PDB';" | tr -d '[:space:]')
  [[ $n =~ ^[0-9]+$ && $m =~ ^[0-9]+$ ]] || { PRE_ERR="cannot read DBA_SCHEDULER_WINDOWS: root '$n', $PDB '$m'"; return 1; }
  [ "$n" = 0 ] && [ "$m" = 0 ] || { PRE_ERR="enabled scheduler windows with a plan open within $((HOLD_CAP + 1200)) s (root $n, $PDB $m): a window would switch the plan during the run"; return 1; }
  for s in oracledb.resource_plan.active oracledb.consumer_group.cpu_wait.time; do
    [ "$(vm_query "count(last_over_time($s{service.instance.id=\"$PRIMARY_SID\"}[2m]))")" -ge 3 ] 2>/dev/null || { PRE_ERR="the receiver reports fewer than 3 $s series for $PRIMARY_SID (mise run lab:oracle:collector)"; return 1; }
  done
  [ -z "$(vm_query "ALERTS{alertname=\"OracleResourceManagerThrottling\",alertstate=\"firing\"}")" ] || { PRE_ERR="OracleResourceManagerThrottling is firing before the run"; return 1; }
  if [ -n "$ROOT_PLAN_BEFORE" ]; then
    log "$PDB is CON_ID $CON; resource_manager_plan of the PDB '${PREV_PLAN:-(empty)}', of the root '(empty)'; current plans: root $ROOT_PLAN_BEFORE, $PDB $PDB_PLAN_BEFORE, no window"
  else
    log "$PDB is CON_ID $CON; window open now: root $WINDOW_ROOT, $PDB $WINDOW_PDB (closed by inject, baseline read after)"
  fi
}

inject() {
  START_AT=$(date +%s)
  # first step, before anything is created (TRIED stays empty: a failure here has nothing to revert): close an open maintenance window
  if [ "$WINDOW_ROOT" != none ] || [ "$WINDOW_PDB" != none ]; then
    log "maintenance window open (root $WINDOW_ROOT, $PDB $WINDOW_PDB): closing it, it is not reopened by the revert"
    close_window || { FAILS+=("closing the open maintenance window (root $WINDOW_ROOT, $PDB $WINDOW_PDB) failed, closed so far '${WINDOW_CLOSED:-nothing}', or a window plan is still active 60 s later"); return 1; }
    read_baseline || { FAILS+=("after closing (${WINDOW_CLOSED:-nothing}): ${PRE_ERR:-baseline unreadable}"); return 1; }
    log "no window plan active; current plans: root $ROOT_PLAN_BEFORE, $PDB $PDB_PLAN_BEFORE; resource_manager_plan of the PDB '${PREV_PLAN:-(empty)}'"
  fi
  TRIED=1
  LAG_BEFORE=$(lag_pair)
  in_pdb >/dev/null <<SQL || { FAILS+=("creating the lab plan, group and mapping in $PDB failed"); return 1; }
BEGIN
  DBMS_RESOURCE_MANAGER.CREATE_PENDING_AREA;
  DBMS_RESOURCE_MANAGER.CREATE_CONSUMER_GROUP('$GROUP', 'obenhub lab: throttled group');
  DBMS_RESOURCE_MANAGER.CREATE_PLAN('$PLAN', 'obenhub lab: PDB plan');
  DBMS_RESOURCE_MANAGER.CREATE_PLAN_DIRECTIVE(plan => '$PLAN', group_or_subplan => '$GROUP', comment => 'obenhub lab: limited', mgmt_p1 => 50, utilization_limit => 10);
  DBMS_RESOURCE_MANAGER.CREATE_PLAN_DIRECTIVE(plan => '$PLAN', group_or_subplan => 'OTHER_GROUPS', comment => 'obenhub lab: the rest', mgmt_p1 => 50);
  DBMS_RESOURCE_MANAGER.SET_CONSUMER_GROUP_MAPPING(DBMS_RESOURCE_MANAGER.MODULE_NAME, '$MODULE', '$GROUP');
  DBMS_RESOURCE_MANAGER.VALIDATE_PENDING_AREA;
  DBMS_RESOURCE_MANAGER.SUBMIT_PENDING_AREA;
EXCEPTION WHEN OTHERS THEN
  BEGIN DBMS_RESOURCE_MANAGER.CLEAR_PENDING_AREA; EXCEPTION WHEN OTHERS THEN NULL; END;
  RAISE;
END;
/
SQL
  log "created $PLAN and $GROUP (utilization_limit 10) with a mapping of MODULE $MODULE in $PDB"
  # the burner unit first (its sessions wait in OTHER_GROUPS or SYS_GROUP until the plan is on), with the VM-side net: RuntimeMaxSec ends it, ExecStopPost sets the PDB plan back
  start_holder "$UNIT" "$BURNER" --setenv=CALLSECS="$CALL_SECS" --setenv=SESSIONS="$SESSIONS" --setenv=PREV_PLAN="$PREV_PLAN" \
    --property=CPUQuota=150% --property=TasksMax=100 --property=RuntimeMaxSec=$((HOLD_CAP + 60)) \
    --property="ExecStopPost=/bin/bash -c 'echo $(printf '%s\n' "$PLAN_BACK" | base64 -w0) | base64 -d | bash'" \
    || { FAILS+=("systemd-run of the burner unit failed"); return 1; }
  wait_until 60 "the burner sessions" sessions_up || { FAILS+=("fewer than $SESSIONS sessions with module $MODULE 60 s after the unit started"); return 1; }
  LOAD_AT=$(date +%s)
  in_pdb >/dev/null <<<"ALTER SYSTEM SET resource_manager_plan = '$PLAN' SCOPE = MEMORY;" || { FAILS+=("ALTER SYSTEM SET resource_manager_plan in $PDB failed (this is the feasibility gate: see the message above)"); return 1; }
  [ "$(plan_param)" = "$PLAN" ] || { FAILS+=("resource_manager_plan of $PDB is not $PLAN after the statement"); return 1; }
  ROOT_PLAN_DURING=$(top_plan 1); PDB_PLAN_DURING=$(top_plan "$CON"); ROOT_PARAM_AFTER=$(root_param)
  log "plan on: current plans root '$ROOT_PLAN_DURING', $PDB '$PDB_PLAN_DURING'; root parameter '${ROOT_PARAM_AFTER:-(empty)}'"
  [ "$ROOT_PARAM_AFTER" = "$ROOT_PARAM_BEFORE" ] || { FAILS+=("the root's resource_manager_plan changed from '$ROOT_PARAM_BEFORE' to '$ROOT_PARAM_AFTER' by a PDB statement"); return 1; }
  [ "$PDB_PLAN_DURING" = "$PLAN" ] || { FAILS+=("V\$RSRC_PLAN shows '$PDB_PLAN_DURING' for $PDB, not $PLAN"); return 1; }
  wait_until 60 "the sessions in $GROUP" in_group || true
  GROUPS_SEEN=$(lab_groups)
  [ "${GROUPS_SEEN:-0}" -ge "$SESSIONS" ] 2>/dev/null || { FAILS+=("only '$GROUPS_SEEN' of $SESSIONS lab sessions are in $GROUP: the MODULE_NAME mapping did not win over the default mapping of SYS"); return 1; }
  sleep 45
  WAIT_AFTER_60=$(group_wait_ms)
  log "$GROUPS_SEEN sessions in $GROUP; CPU_WAIT_TIME of the group ${WAIT_AFTER_60} ms after the start"
  [ "${WAIT_AFTER_60:-0}" -gt 0 ] 2>/dev/null || { FAILS+=("CPU_WAIT_TIME of $GROUP is '$WAIT_AFTER_60' ms 45 s after the plan was enabled: the limit is not enforced (the burners run at the OS cap of 150 percent)"); return 1; }
}

# alert_labels_read: container|plan|window of the firing alert for PDB19 (last value in 2 minutes) into ALERT_LABELS_READ; false while absent
alert_labels_read() {
  ALERT_LABELS_READ=$(curl -fsS "$VM/api/v1/query" --data-urlencode "query=last_over_time(ALERTS{alertname=\"OracleResourceManagerThrottling\",alertstate=\"firing\",service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}[2m])" | jq -r '.data.result[0].metric // empty | "\(.["oracledb.container.name"])|\(.["oracledb.resource_plan.name"])|\(.["oracledb.scheduler.window.name"])"' 2>/dev/null) || ALERT_LABELS_READ=""
  [ -n "$ALERT_LABELS_READ" ]
}
after_detect() {
  local rc=0 d
  LAG_DURING=$(lag_pair)
  unit_alive || { FAILS+=("the burner unit is no longer active"); rc=1; }
  d=$(($(date +%s) - LOAD_AT))
  LOADED_S=$d
  RATE=$(rate_now "$d") || RATE=""
  # the labels are read from the ALERTS series over the last 2 minutes and retried for up to 60 s: a query at "now" right after the
  # delivery found no series in suite oracle-20261207T001936Z-70e5075 (the same query pinned to that second, read later, had them)
  wait_until 60 "the alert's labels in VictoriaMetrics" alert_labels_read || true
  ALERT_LABELS=${ALERT_LABELS_READ:-}
  log "loaded for ${d}s: CPU wait ${RATE:-none} s per second over the container; alert labels container|plan|window '${ALERT_LABELS:-none}'"
  [ "$ALERT_LABELS" = "$PDB|$PLAN|none" ] || { FAILS+=("the alert does not name $PDB, $PLAN and no window: '$ALERT_LABELS'"); rc=1; }
  return "$rc"
}

revert() {
  local rc=0
  [ -n "$TRIED" ] || return 0
  STOP_AT=$(date +%s)
  retry stop_unit_all || { FAILS+=("stopping $UNIT failed three times: it ends $((HOLD_CAP + 60)) s after its start and sets the plan back"); rc=1; }
  if retry plan_back; then log "plan of $PDB set back to '${PREV_PLAN:-(empty)}'"
  else FAILS+=("setting resource_manager_plan of $PDB back to '${PREV_PLAN:-(empty)}' failed three times"); log "plan of $PDB NOT set back (failed three times)"; rc=1; fi
  retry drop_objects || { FAILS+=("dropping $PLAN, $GROUP and the mapping in $PDB failed three times"); return 1; }
  wait_until 60 "$PLAN, $GROUP and the mapping gone" objects_gone || { FAILS+=("a lab Resource Manager object is still in $PDB 60 s after the drop, or OTHER_GROUPS is gone"); rc=1; }
  ROOT_PLAN_AFTER=""; PDB_PLAN_AFTER=""
  wait_until 120 "the current plans back" plans_back || true
  ROOT_PLAN_AFTER=$(top_plan 1); PDB_PLAN_AFTER=$(top_plan "$CON"); ROOT_PARAM_AFTER=$(root_param)
  plans_back || { FAILS+=("current plans after the revert: root '$ROOT_PLAN_AFTER' (was '$ROOT_PLAN_BEFORE'), $PDB '$PDB_PLAN_AFTER' (was '$PDB_PLAN_BEFORE'): DEFAULT_CDB_PLAN stays on only if the root's plan is set by hand to ORA\$INTERNAL_CDB_PLAN, which this scenario does not do"); rc=1; }
  [ "$ROOT_PARAM_AFTER" = "$ROOT_PARAM_BEFORE" ] || { FAILS+=("the root's resource_manager_plan is '$ROOT_PARAM_AFTER' after the run, was '$ROOT_PARAM_BEFORE'"); rc=1; }
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the revert"); rc=1; }
  LAG_AFTER=$(lag_pair)
  return "$rc"
}
plans_back() { [ "$(top_plan 1)" = "$ROOT_PLAN_BEFORE" ] && [ "$(top_plan "$CON")" = "$PDB_PLAN_BEFORE" ]; }

extra_checks() {
  local a=${LOAD_AT:-} b=${STOP_AT:-} hb hbs err
  [ -n "$a" ] && [ -n "$b" ] || return 0
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hbs=null
  err=$(collector_errors "$START_AT" "$b") || err=null
  EXTRA_JSON=$(jq -n -c --argjson s0 "$START_AT" --argjson a "$a" --argjson b "$b" --arg pdb "$PDB" --arg con "$CON" --arg prev "$PREV_PLAN" \
    --arg rb "$ROOT_PLAN_BEFORE" --arg rd "$ROOT_PLAN_DURING" --arg ra "$ROOT_PLAN_AFTER" --arg pb "$PDB_PLAN_BEFORE" --arg pd "$PDB_PLAN_DURING" --arg pa "$PDB_PLAN_AFTER" \
    --arg wc "${WINDOW_CLOSED:-}" --arg rpb "$ROOT_PARAM_BEFORE" --arg rpa "$ROOT_PARAM_AFTER" --arg gs "${GROUPS_SEEN:-none}" --arg w "${WAIT_AFTER_60:-none}" --arg rate "${RATE:-none}" --arg al "${ALERT_LABELS:-none}" \
    --argjson hb "${hb:-null}" --argjson hbs "${hbs:-null}" --argjson err "${err:-null}" --argjson ls "${LOADED_S:-null}" --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" \
    '{pdb: $pdb, con_id: $con, start_epoch: $s0, load_epoch: $a, stop_epoch: $b, loaded_s: ($b - $a),
      lab_plan: {consumer_group_limit_percent: 10, sessions: 3, call_s: 15, os_cpu_quota_percent: 150, previous_pdb_parameter: $prev},
      current_plan_root: {before: $rb, during: $rd, after: $ra}, current_plan_pdb: {before: $pb, during: $pd, after: $pa},
      root_parameter: {before: $rpb, after: $rpa}, window_closed: (if $wc == "" then null else $wc end),
      sessions_in_group: $gs, cpu_wait_ms_45s_after_plan_on: $w, cpu_wait_rate_s_per_s_over_loaded_period: $rate, alert_labels_container_plan_window: $al, loaded_period_s: $ls,
      heartbeat_primary: $hb, heartbeat_standby: $hbs, collector_log: $err,
      lag_transport_apply_s: {before: $l0, during: $l1, after_stop: $l2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario resource-manager-throttling
