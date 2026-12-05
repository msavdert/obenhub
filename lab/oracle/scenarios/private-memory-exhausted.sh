#!/usr/bin/env bash
# Scenario private-memory-exhausted: ORA-04036 in PDB19 of the CDB19 primary, induced only by a PDB-level PGA_AGGREGATE_LIMIT (ALTER SYSTEM SET pga_aggregate_limit=<n> SCOPE=MEMORY inside PDB19) and one session that fills a PL/SQL collection. The allocating session is a lab user, not SYS: the Database Reference says SYS processes are not subject to the limit. LAB_PGA_OWNER (created and dropped here) is IDENTIFIED BY a random password made in this shell, sent on the stdin of sqlplus only (never a command line, file or log).
# Why it cannot take the instance down (confirmed by the trial of 2026-12-05): the Database Reference 19c says of PGA_AGGREGATE_LIMIT "Modifiable in a PDB: Yes" and that a PDB value is the maximum PGA of that PDB; when a limit is exceeded the sessions that use the most untunable memory have their calls ended, and "SYS processes and background processes other than job queue processes will not be subjected" to that, so the victim is the lab session; the instance limit stays 2 GB (read 2026-12-05: total PGA allocated 658 MB, maximum ever 827 MB) and the session is capped here at ALLOC_MB; the pre-flight refuses unless total PGA allocated + ALLOC_MB is below 90% of the instance pga_aggregate_limit, so even a PDB limit that is not enforced cannot reach the instance limit. Revert: RESET (or SET back) of the PDB parameter as the pre-flight read it; the session ends with its call.
# What the parameter accepts is part of the trial: the 1536M step was accepted without a PDB pga_aggregate_target; the minimum a PDB accepts was not probed (a search snippet said at least twice the PDB's PGA_AGGREGATE_TARGET), so the ladder below starts high and each ALTER SYSTEM error is recorded as a result.
# Ladder: PDB19 pga_aggregate_limit values 1536M, 1024M, 768M, 512M; at each one the session allocates up to ALLOC_MB in 1 MB steps (PL/SQL collection of VARCHAR2(32767), about 32 KB per element, one call of a few seconds) and stops at the first ORA-04036 or ORA-04030. Abort on the first ORA-00600 / ORA-07445, on a parameter error that leaves no step, or after 20 minutes.
# The pre-flight (pga_headroom) fails closed: shortly after a memory-heavy scenario the instance's total PGA allocated can still be high (ASMM/PGA are released slowly), and a run that could approach the instance limit is refused instead of tried; wait and run again.
# Revert also drops LAB_PGA_OWNER (CASCADE, idempotent) once its session is gone.
# Trial 2026-12-05: the PDB limit is enforced (1536M, instance limit untouched), the session is ended, the alert log has ORA-04036 with an incident, OraclePrivateMemoryExhausted was delivered 101.6 s (111.7 s in the run with the committed ALLOC_MB 1100) after the injection (the first evaluation after the entry missed it, the Collector ships it a few seconds late), and OracleDiagIncidentNew fired with it.
# Expectation: OraclePrivateMemoryExhausted (warning, label code 4036) for CDB19 from log-rules.yml. OracleDiagIncidentNew is ALLOWED: ORA-04036 writes an incident (incident=38961 in the entry), which that alert reports; no other alert is expected; the call is short (a few seconds) so OracleLongActiveCall (lab 60 s) does not fire.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-memory.sh"

EXPECT=("OraclePrivateMemoryExhausted:$PRIMARY_SID")
# OracleDiagIncidentNew: ORA-04036 writes an incident (read 2026-12-05: incident=38961 in the alert log entry), warning, resolves after 15 minutes
ALLOW=("OracleDiagIncidentNew:$PRIMARY_SID")
RESOLVE_TIMEOUT=1200

PDB=PDB19
PARAM=pga_aggregate_limit
LADDER=(1536M 1024M 768M 512M)
ALLOC_MB=1100
OWNER=LAB_PGA_OWNER
LAB_PW=""
TRIAL_CAP=1200

PARAM_ORIG="" ROOT_ORIG="" START_AT="" STOP_AT="" LAG_BEFORE="" LAG_DURING="" LAG_AFTER=""
STEP_HIT="" STEPS_JSON="[]" PGA_BEFORE="" PGA_AFTER=""

entry_since() { [ "$(alert_log_hits '(4030|4036)' "$1")" -ge 1 ] 2>/dev/null; }
pga_row() { ora_sql "$PRIMARY_SID" <<<"SELECT ROUND(value/1048576) || ' MB' FROM v\$pgastat WHERE name = 'total PGA allocated';" | tr -d '\r' | sed 's/^ *//; s/ *$//'; }

# owner_sql: SQL from stdin as the lab user through the listener, from the primary VM; the connect line (with the password) is the first stdin line, nothing is echoed
owner_sql() {
  local oh
  oh=$(oracle_home_of) || return 1
  { printf 'whenever sqlerror continue\nset serveroutput on feedback off pagesize 0\nconnect "%s"/"%s"@%s\n' "$OWNER" "$LAB_PW" "$PRIMARY_HOST.$DOMAIN:$LISTENER_PORT/pdb19"; cat; printf '\nexit\n'; } \
    | timeout --foreground "$REMOTE_TIMEOUT" ssh "${SSH_OPTS[@]}" "$PRIMARY_HOST" "sudo -u oracle env ORACLE_HOME=$oh $oh/bin/sqlplus -s -L /nolog" 2>&1
}
oracle_home_of() { rn "$PRIMARY_HOST" awk -F: -v s="$PRIMARY_SID" '$1==s {print $2}' /etc/oratab; }
owner_count() { in_pdb <<<"SELECT COUNT(*) FROM dba_users WHERE username = '$OWNER';" | tr -d '[:space:]'; }
drop_owner() {
  in_pdb >/dev/null <<SQL
DECLARE n NUMBER;
BEGIN
  FOR i IN 1 .. 20 LOOP
    SELECT COUNT(*) INTO n FROM v\$session WHERE username = '$OWNER';
    EXIT WHEN n = 0;
    DBMS_SESSION.SLEEP(2);
  END LOOP;
  SELECT COUNT(*) INTO n FROM dba_users WHERE username = '$OWNER';
  IF n > 0 THEN EXECUTE IMMEDIATE 'DROP USER $OWNER CASCADE'; END IF;
END;
/
SQL
}
# one allocation call: prints HIT <code> <mb> when ORA-04036 or ORA-04030 stopped it, MISS <mb> when ALLOC_MB was reached
alloc() {
  owner_sql <<SQL | tr -d '\r' | grep -E '^(HIT|MISS)' | head -n1
DECLARE
  TYPE t IS TABLE OF VARCHAR2(32767) INDEX BY PLS_INTEGER;
  a t;
  mb NUMBER := 0;
BEGIN
  FOR i IN 1 .. $ALLOC_MB LOOP
    FOR j IN 1 .. 32 LOOP
      a(a.COUNT + 1) := RPAD('x', 32767, 'x');
    END LOOP;
    mb := i;
  END LOOP;
  DBMS_OUTPUT.PUT_LINE('MISS ' || mb);
EXCEPTION WHEN OTHERS THEN
  IF SQLCODE IN (-4036, -4030) THEN DBMS_OUTPUT.PUT_LINE('HIT ' || SQLCODE || ' ' || mb); ELSE DBMS_OUTPUT.PUT_LINE('MISS ' || SQLCODE || ' ' || mb); END IF;
END;
/
SQL
}

# pga_headroom: the instance's total PGA allocated plus ALLOC_MB must stay below 90% of the instance's pga_aggregate_limit (read, not assumed); a limit of 0 (none) is refused: the cap of this scenario would then be the only guard
pga_headroom() {
  local used limit
  used=$(ora_sql "$PRIMARY_SID" <<<"SELECT ROUND(value/1048576) FROM v\$pgastat WHERE name = 'total PGA allocated';" | tr -d '[:space:]')
  limit=$(ora_sql "$PRIMARY_SID" <<<"SELECT ROUND(value/1048576) FROM v\$system_parameter WHERE con_id = 0 AND name = 'pga_aggregate_limit';" | tr -d '[:space:]')
  [[ $used =~ ^[0-9]+$ && $limit =~ ^[0-9]+$ && $limit -gt 0 ]] || { PRE_ERR="cannot read total PGA allocated ('$used' MB) or a non-zero instance pga_aggregate_limit ('$limit' MB)"; return 1; }
  [ $((used + ALLOC_MB)) -lt $((limit * 9 / 10)) ] || { PRE_ERR="total PGA allocated $used MB + ALLOC_MB $ALLOC_MB MB is not below 90% of the instance pga_aggregate_limit ($limit MB): the instance could reach its own limit"; return 1; }
}

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  base_pre || return 1
  memory_preflight || return 1
  pga_headroom || return 1
  [ "$(owner_count)" = 0 ] || { PRE_ERR="the user $OWNER already exists in $PDB: not ours, not touched"; return 1; }
  log "$PARAM of $PDB is '$PARAM_ORIG', of the instance '$ROOT_ORIG'; total PGA $(pga_row)"
}

inject() {
  local v res t0 now step_iso
  START_AT=$(date +%s)
  LAG_BEFORE=$(lag_pair)
  PGA_BEFORE=$(pga_row)
  t0=$START_AT
  LAB_PW="Aa1$(openssl rand -hex 12)"
  in_pdb >/dev/null <<SQL || { FAILS+=("creating $OWNER failed"); return 1; }
CREATE USER $OWNER IDENTIFIED BY "$LAB_PW" PROFILE DEFAULT;
GRANT CREATE SESSION TO $OWNER;
SQL
  for v in "${LADDER[@]}"; do
    now=$(date +%s)
    [ $((now - t0)) -lt "$TRIAL_CAP" ] || { FAILS+=("no ORA-04036 within ${TRIAL_CAP}s"); return 1; }
    if ! set_pdb_param "$v"; then
      STEPS_JSON=$(jq -c --arg v "$v" '. + [{pga_aggregate_limit: $v, set: "refused"}]' <<<"$STEPS_JSON")
      continue
    fi
    step_iso=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    res=$(alloc) || res="MISS error"
    # ORA-04036 ends the session (trial 2026-12-05: no output, the exception handler never ran): the alert log entry, shipped by the Collector within seconds, is the proof
    case $res in HIT*) ;; *) if wait_until 60 "ORA-04036 in the alert log" entry_since "$step_iso"; then res="HIT session ended, ORA-04036 in the alert log"; fi ;; esac
    log "$PARAM=$v: $res; total PGA $(pga_row)"
    STEPS_JSON=$(jq -c --arg v "$v" --arg r "$res" '. + [{pga_aggregate_limit: $v, set: "accepted", alloc: $r}]' <<<"$STEPS_JSON")
    case $res in HIT*) STEP_HIT=$v; return 0 ;; esac
  done
  FAILS+=("ORA-04036 not reached with any accepted limit down to ${LADDER[-1]}")
  return 1
}
after_detect() {
  LAG_DURING=$(lag_pair)
  [ "$(alert_log_hits '(4030|4036)' "$(date -u -d "@$START_AT" +%Y-%m-%dT%H:%M:%SZ)")" -ge 1 ] 2>/dev/null || { FAILS+=("VictoriaLogs holds no ORA-04036 or ORA-04030 entry since the injection"); return 1; }
  [ "$(alert_log_hits '(0?0?600|0?7445)' "$(date -u -d "@$START_AT" +%Y-%m-%dT%H:%M:%SZ)")" = 0 ] || { FAILS+=("an ORA-00600 or ORA-07445 was written during the trial"); return 1; }
}
revert() {
  local rc=0
  [ -n "$START_AT" ] || return 0
  STOP_AT=$(date +%s)
  retry drop_owner || { FAILS+=("dropping $OWNER failed three times"); rc=1; }
  retry restore_param || { FAILS+=("restoring $PARAM of $PDB to '$PARAM_ORIG' failed three times"); rc=1; }
  wait_until 60 "$PARAM of $PDB back to '$PARAM_ORIG'" param_back || { FAILS+=("$PARAM of $PDB is not '$PARAM_ORIG' after the revert"); rc=1; }
  [ "$(root_param_row)" = "$ROOT_ORIG" ] || { FAILS+=("$PARAM of the instance changed during the run"); rc=1; }
  PGA_AFTER=$(pga_row)
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the revert"); rc=1; }
  LAG_AFTER=$(lag_pair)
  return "$rc"
}
extra_checks() {
  [ -n "$START_AT" ] && [ -n "$STOP_AT" ] || return 0
  EXTRA_JSON=$(jq -n -c --argjson s0 "$START_AT" --argjson b "$STOP_AT" --arg pdb "$PDB" --arg orig "$PARAM_ORIG" --arg hit "$STEP_HIT" --argjson steps "$STEPS_JSON" \
    --arg p0 "$PGA_BEFORE" --arg p1 "$PGA_AFTER" --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" \
    '{pdb: $pdb, start_epoch: $s0, stop_epoch: $b, pga_aggregate_limit_original: $orig, first_error_at: $hit, ladder: $steps,
      total_pga: {before: $p0, after_revert: $p1}, lag_transport_apply_s: {before: $l0, during: $l1, after: $l2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario private-memory-exhausted
