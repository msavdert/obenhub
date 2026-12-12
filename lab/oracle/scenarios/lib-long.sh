# shellcheck shell=bash disable=SC2034,SC2016
# Shared by long-transaction.sh and long-active-call.sh (source after lib.sh):
# the pre-flight and the helpers for one held session of PDB19 on the CDB19
# primary, run in a transient systemd unit on ora-au-lab so that the revert is
# `systemctl stop` (ADR 0010 tier 1, group 7). Nothing here carries a password:
# the sessions are bequeath sysdba (OS authentication) and the lab schema owner
# has no authentication and is never logged in as.
#
# Callers set PDB, UNIT, OWNER, TAB, MODULE, HOLD_CAP and the inventory limits
# they expect (LIM_WARN, LIM_CRIT) before the pre-flight.

unit_state() { rn "$PRIMARY_HOST" systemctl show -p ActiveState --value "$UNIT"; }
unit_load() { rn "$PRIMARY_HOST" systemctl show -p LoadState --value "$UNIT"; }
unit_down() { case $(unit_state) in inactive | failed) true ;; *) false ;; esac; }
unit_alive() { [ "$(unit_state)" = active ]; }
stop_unit() { rn "$PRIMARY_HOST" systemctl stop "$UNIT" >/dev/null 2>&1; unit_down; }
unit_log() { rn "$PRIMARY_HOST" journalctl -u "$UNIT" --since "@$START_AT" -o short-unix --no-pager 2>/dev/null; }
oracle_home() { rn "$PRIMARY_HOST" awk -F: -v s="$PRIMARY_SID" '$1==s {print $2}' /etc/oratab; }
# start_holder NAME SCRIPT [EXTRA systemd-run property ...]: SCRIPT runs as oracle in unit NAME with ORACLE_*, PDB, OWNER, TAB, MODULE and CAP in its environment
start_holder() {
  local name=$1 script=$2
  shift 2
  rn "$PRIMARY_HOST" systemd-run --unit="$name" --collect --quiet --uid=oracle \
    --property=MemoryMax=1G --property=TasksMax=50 --property=CPUWeight=20 "$@" \
    --setenv=ORACLE_SID="$PRIMARY_SID" --setenv=ORACLE_HOME="$(oracle_home)" --setenv=PATH="/usr/bin:/bin" \
    --setenv=PDB="$PDB" --setenv=OWNER="$OWNER" --setenv=TAB="$TAB" --setenv=MODULE="$MODULE" --setenv=CAP="$HOLD_CAP" \
    bash -c 'export PATH="$ORACLE_HOME/bin:$PATH"; '"$script"
}
# the lab objects of this run
owner_count() { in_pdb <<<"SELECT COUNT(*) FROM dba_users WHERE username = '$OWNER';" | tr -d '[:space:]'; }
# open transactions and sessions of the lab, read from the CDB root as the receiver reads them (CON_ID 3 is PDB19, read 2026-12-05)
pdb_con_id() { ora_sql "$PRIMARY_SID" <<<"SELECT con_id FROM v\$containers WHERE name = '$PDB';" | tr -d '[:space:]'; }
txn_count() { ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) FROM v\$transaction WHERE con_id = $CON;" | tr -d '[:space:]'; }
# txn_holders: "transactions: <n>, holders: <username>|<module>|<program>; ..." of the sessions with a transaction in the PDB, and the open scheduler window (the automated maintenance tasks run their jobs in it: a 19c SATURDAY_WINDOW opened at 06:00 UTC and one of its jobs, SYS through DBMS_SCHEDULER, held a transaction of PDB19 when parallel-downgrade began in suite oracle-20261212T000652Z-6e9d8c8)
txn_holders() {
  ora_sql "$PRIMARY_SID" <<<"SELECT 'transactions: ' || COUNT(*) || ', holders: ' || CASE WHEN COUNT(*) = 0 THEN 'none' ELSE NVL(LISTAGG(s.username || '|' || s.module || '|' || s.program, '; ' ON OVERFLOW TRUNCATE) WITHIN GROUP (ORDER BY s.sid), 'no session row') END FROM v\$transaction t LEFT JOIN v\$session s ON s.taddr = t.addr WHERE t.con_id = $CON;
SELECT 'open window: ' || NVL(MAX(window_name), 'none') FROM dba_scheduler_windows WHERE active = 'TRUE';" | tr -d '\r' | sed 's/^ *//; s/ *$//' | grep . | paste -sd ' ' -
}
# txn_quiet: no transaction of the PDB (TXN_N keeps the last reading; a failed read is not a number)
txn_quiet() { TXN_N=$(txn_count); [ "$TXN_N" = 0 ]; }
# age_quiet: the newest sample (within 2 minutes) of the receiver's oldest transaction and oldest active call of the PDB is 0 for both (AGE_SERIES names the first that is not)
age_quiet() {
  local s
  for s in oracledb.transaction.oldest_age oracledb.call.oldest_active_age; do
    AGE_SERIES=$s
    [ "$(vm_query "max(last_over_time($s{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}[2m]))")" = 0 ] 2>/dev/null || return 1
  done
}
module_sessions() { ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) FROM v\$session WHERE module = '$MODULE';" | tr -d '[:space:]'; }
# "<status>|<last_call_et>|<state>|<wait_class>|<event>|<taddr is set>" of the lab session
session_row() {
  ora_sql "$PRIMARY_SID" <<<"SELECT status || '|' || last_call_et || '|' || state || '|' || wait_class || '|' || event || '|' || CASE WHEN taddr IS NULL THEN 'no-txn' ELSE 'txn' END FROM v\$session WHERE module = '$MODULE' AND ROWNUM = 1;" | tr -d '\r' | sed 's/^ *//; s/ *$//'
}
# firing_seen ALERT SINCE: a delivered firing notification for ALERT on the primary since SINCE
firing_seen() { [ -n "$(vl "_time:>$2 status:=firing commonLabels.alertname:=$1 commonLabels.service_instance_id:=$PRIMARY_SID | limit 1 | fields _time" | head -n1)" ]; }
# first_firing_epoch ALERT SEVERITY SINCE: epoch seconds of the first delivered notification of ALERT that held a member with that severity in status firing (the same expression as severity_seen in lib.sh: a notification of status firing can hold a resolved member of another tier, seen 2026-12-05)
first_firing_epoch() {
  local t
  t=$(vl "_time:>$3 status:=firing commonLabels.alertname:=$1 commonLabels.service_instance_id:=$PRIMARY_SID alerts:~\"firing[^{}]*.[^{}]*severity.{1,6}$2\" | sort by (_time) | limit 1 | fields _time" | jq -r '._time // empty' | head -n1)
  [ -n "$t" ] && date -u -d "$t" +%s
}
# series_peak SELECTOR START END: highest value of the series in the window, or "none"
series_peak() { series_max "$1" "$2" "$3" | jq -r 'if . == null then "none" else .max end'; }

# the pre-flight common to both scenarios, called from lab_precondition after the adapter's
long_preflight() {
  local s
  s=$(ora_sql "$PRIMARY_SID" <<<"SELECT open_mode FROM v\$containers WHERE name = '$PDB';" | tr -d '\r') || { PRE_ERR="cannot read $PDB of $PRIMARY_SID"; return 1; }
  [ "$s" = 'READ WRITE' ] || { PRE_ERR="$PDB on $PRIMARY_SID is '$s', not READ WRITE"; return 1; }
  CON=$(pdb_con_id)
  [[ $CON =~ ^[0-9]+$ ]] || { PRE_ERR="cannot read the CON_ID of $PDB"; return 1; }
  s=$(unit_load)
  [ -n "$s" ] || { PRE_ERR="cannot read the state of the unit $UNIT on $PRIMARY_HOST (ssh or systemctl failed)"; return 1; }
  [ "$s" = not-found ] || { PRE_ERR="the unit $UNIT already exists on $PRIMARY_HOST (load state $s; stop it first)"; return 1; }
  [ "$(owner_count)" = 0 ] || { PRE_ERR="the user $OWNER already exists in $PDB: not ours, not touched"; return 1; }
  [ "$(module_sessions)" = 0 ] || { PRE_ERR="a session with MODULE $MODULE already exists"; return 1; }
  for s in oracledb.transaction.oldest_age oracledb.call.oldest_active_age; do
    [ "$(vm_query "count(last_over_time($s{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}[2m]))")" = 1 ] 2>/dev/null || { PRE_ERR="the receiver reports no $s for $PDB of $PRIMARY_SID (mise run lab:oracle:collector)"; return 1; }
  done
  # a transaction or call that is not ours (an automated maintenance job in an open scheduler window, a manual session) usually ends within minutes: wait for it before refusing, never touch it
  txn_quiet || [[ $TXN_N =~ ^[0-9]+$ ]] || { PRE_ERR="cannot count the transactions of $PDB in V\$TRANSACTION (ssh or sqlplus failed): '$TXN_N'"; return 1; }
  wait_until 600 "no transaction of $PDB in V\$TRANSACTION" txn_quiet || { PRE_ERR="V\$TRANSACTION still holds a transaction of $PDB after 10 minutes (last count '$TXN_N', empty when the read failed; $(txn_holders)): not ours, not touched, the scenario needs a quiet container"; return 1; }
  wait_until 300 "newest oldest-transaction and oldest-active-call samples of $PDB at 0 in the receiver" age_quiet || { PRE_ERR="$AGE_SERIES of $PDB is not 0 before the run ($(txn_holders)): another session is open (not ours, not touched)"; return 1; }
  # a foreign session held through the waits above may have fired an alert since the shared pre-flight found Alertmanager clean: check it again
  wait_until "$SETTLE_TIMEOUT" "only Watchdog active in Alertmanager (after the waits for a quiet $PDB)" am_clean || { PRE_ERR="Alertmanager not clean after the waits for a quiet $PDB: $(am_active | tr '\n' ' ')"; return 1; }
  # the lab limits the scenario is written for (inventory.yml): the series are recorded by the lab's vmalert
  for s in transaction_age active_call_age; do
    [ "$(vm_query "obenhub.oracledb.$s.limit{severity=\"warning\"}")" = "$LIM_WARN" ] && [ "$(vm_query "obenhub.oracledb.$s.limit{severity=\"critical\"}")" = "$LIM_CRIT" ] 2>/dev/null \
      || { PRE_ERR="obenhub.oracledb.$s.limit is not $LIM_WARN / $LIM_CRIT in the lab's vmalert (inventory.yml not loaded: docker compose up --force-recreate vmalert)"; return 1; }
  done
}
