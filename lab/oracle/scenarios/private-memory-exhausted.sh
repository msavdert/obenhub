#!/usr/bin/env bash
# Scenario private-memory-exhausted: ORA-04036 in the alert log of the CDB19 primary, induced by one session of PDB19 (a lab user, not SYS: SYS and background processes are exempt from PGA_AGGREGATE_LIMIT except job queue processes, Database Reference 19c, as in docs/runbooks/oracledb-dg.md) that fills a PL/SQL collection until the INSTANCE pga_aggregate_limit (2 GB, read, never changed) ends its call. LAB_PGA_OWNER (created and dropped here) is IDENTIFIED BY a random password made in this shell, sent on the stdin of sqlplus only (never a command line, file or log).
# Why the instance limit and not a PDB limit (investigation 2026-12-06 of suite oracle-20261206T131600Z, which failed at all four PDB steps): a PDB-level limit (ALTER SYSTEM SET pga_aggregate_limit=<n> SCOPE=MEMORY inside PDB19, "Modifiable in a PDB: Yes", Database Reference 19c) is enforced, but the victim then gets ORA-04036 on the client only: the session waits in "acknowledge over PGA limit" (about 1 s per step, 8 MB per second more PGA), is then interrupted, and its trace says "Not creating incident for ORA-04036 error as application usage of PGA is at or above threshold" and, on the next line, "97% of process PGA usage is in application categories" (quoted from the trace): no incident and NO alert log entry, so the log rule never sees it. Only a breach of the instance limit by the allocating process writes the entry with an incident (trace: "Instance is using 2069 MB of PGA and instance limit is 2048 MB"). The passing runs of 2026-12-05 and 2026-12-06T04:52Z with a PDB limit of 1536M: one of them (incident 44159) is traced as an instance limit breach, the PDB at 1426 of 1536 MB; the other is inferred to be the same from its equal size: 1100 steps are about 1.27 MB of PGA each (1390 MB in 1083 steps, trace of incident 41269), so one session reached 1.4 GB on top of 650 MB, the instance limit, not the PDB's.
# Size: ALLOC_STEPS is computed from what was read (instance limit minus total PGA allocated, in 1 MB data steps of about 1.27 MB PGA each, so the session passes the limit by about 0.27 x the headroom), and re-read before every attempt; the pre-flight refuses a limit that is 0 (none), above 4 GB, a host with less than twice the span in MemAvailable, a PDB19 that sets its own pga_aggregate_limit (the breach would take the PDB path, which writes no alert log entry) and any other process above 200 MB of PGA (SYS and background processes are exempt except job queue processes; the Reference says calls of the top untunable-memory consumers are terminated first, so another large consumer could be the victim). After the allocation the call holds for HOLD_S seconds as a safeguard, not shown necessary: in the failed suite the calls at 1536M and 1024M ended MISS without a hold, and why the throttled call finished before _pga_limit_time_until_killed (15 s, hidden parameter, read, description only) is not explained (unverified). ORA-04036 ends the call without running the PL/SQL exception handler, so the scenario reads the error from the output of sqlplus and takes the alert log entry as the proof, whatever the client saw; if the entry is missing the attempt is repeated once.
# No parameter is changed. The pre-flight reads pga_aggregate_limit of PDB19 and of the instance, and the revert proves both are unchanged.
# Expectation: OraclePrivateMemoryExhausted (warning, label code 4036) for CDB19 from log-rules.yml. OracleDiagIncidentNew is ALLOWED: ORA-04036 writes an incident (incident=44158 in the entry), which that alert reports; no other alert is expected; the call is short (the allocation about 10 s, then the kill) so OracleLongActiveCall (lab 60 s) does not fire unless the hold is long.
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
ALLOC_STEPS=0
HOLD_S=30
ATTEMPTS=2
MAX_LIMIT_MB=4096
BIG_MB=200
OWNER=LAB_PGA_OWNER
LAB_PW=""
TRIAL_CAP=600

PARAM_ORIG="" ROOT_ORIG="" START_AT="" STOP_AT="" LAG_BEFORE="" LAG_DURING="" LAG_AFTER=""
STEP_HIT="" STEPS_JSON="[]" PGA_BEFORE="" PGA_AFTER="" LIMIT_MB="" USED_MB=""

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
  IF n > 0 THEN
    -- a session that ended or was already marked between the SELECT and the kill raises an error here: ignored, the wait below decides
    FOR s IN (SELECT sid, serial# FROM v\$session WHERE username = '$OWNER' AND status <> 'KILLED') LOOP
      BEGIN
        EXECUTE IMMEDIATE 'ALTER SYSTEM KILL SESSION ''' || s.sid || ',' || s.serial# || ''' IMMEDIATE';
      EXCEPTION WHEN OTHERS THEN NULL;
      END;
    END LOOP;
    FOR i IN 1 .. 10 LOOP
      SELECT COUNT(*) INTO n FROM v\$session WHERE username = '$OWNER';
      EXIT WHEN n = 0;
      DBMS_SESSION.SLEEP(2);
    END LOOP;
  END IF;
  SELECT COUNT(*) INTO n FROM dba_users WHERE username = '$OWNER';
  IF n > 0 THEN EXECUTE IMMEDIATE 'DROP USER $OWNER CASCADE'; END IF;
END;
/
SQL
}
# one allocation call: prints HIT <code> <mb> when ORA-04036 or ORA-04030 ended it (the error reaches the client; the PL/SQL handler does not run for ORA-04036, trial 2026-12-06), MISS <mb> when the allocation and the HOLD_S seconds after it passed without error, MISS error when sqlplus printed neither
alloc() {
  local out
  out=$(owner_sql <<SQL | tr -d '\r'
DECLARE
  TYPE t IS TABLE OF VARCHAR2(32767) INDEX BY PLS_INTEGER;
  a t;
  mb NUMBER := 0;
BEGIN
  FOR i IN 1 .. $ALLOC_STEPS LOOP
    FOR j IN 1 .. 32 LOOP
      a(a.COUNT + 1) := RPAD('x', 32767, 'x');
    END LOOP;
    mb := i;
  END LOOP;
  FOR k IN 1 .. $HOLD_S LOOP DBMS_SESSION.SLEEP(1); END LOOP;
  DBMS_OUTPUT.PUT_LINE('MISS ' || mb);
EXCEPTION WHEN OTHERS THEN
  IF SQLCODE IN (-4036, -4030) THEN DBMS_OUTPUT.PUT_LINE('HIT ' || SQLCODE || ' ' || mb); ELSE DBMS_OUTPUT.PUT_LINE('MISS ' || SQLCODE || ' ' || mb); END IF;
END;
/
SQL
)
  if grep -qE '^(HIT|MISS)' <<<"$out"; then grep -E '^(HIT|MISS)' <<<"$out" | head -n1
  elif grep -qE 'ORA-0?(4036|4030)' <<<"$out"; then echo "HIT $(grep -oE 'ORA-0?(4036|4030)' <<<"$out" | head -n1 | tr -dc 0-9 | sed 's/^0*//') (returned to the client)"
  else echo "MISS error"; fi
}

# big_consumer: "<MB> <pid> <pname>" of the largest foreground or job queue process by PGA_ALLOC_MEM (v$process, root, read 2026-12-06 as the other reads)
big_consumer() {
  ora_sql "$PRIMARY_SID" <<<"SELECT * FROM (SELECT ROUND(pga_alloc_mem/1048576) || ' ' || pid || ' ' || NVL(pname, 'fg') FROM v\$process WHERE background IS NULL OR pname LIKE 'J%' ORDER BY pga_alloc_mem DESC) WHERE ROWNUM = 1;" | tr -d '\r' | sed 's/^ *//; s/ *$//'
}
# pga_headroom: reads the instance's limit and total PGA allocated and sizes ALLOC_STEPS so that the session passes the limit (about 1.27 MB of PGA per step); refuses a limit of 0 (none: nothing would end the session), one above MAX_LIMIT_MB, a host without twice the span in MemAvailable, a total that is already at the limit and another process above BIG_MB (it could be the victim); called before every attempt
pga_headroom() {
  local avail big
  big=$(big_consumer)
  [[ $big =~ ^[0-9]+\ [0-9]+\ .+$ ]] || { PRE_ERR="cannot read the largest PGA consumer of v\$process ('$big')"; return 1; }
  [ "${big%% *}" -lt "$BIG_MB" ] || { PRE_ERR="another process holds ${big%% *} MB of PGA (pid/pname: ${big#* }), above $BIG_MB MB: it could be terminated instead of the lab session"; return 1; }
  local used lim
  # read into locals first: USED_MB and LIMIT_MB go into the JSON of the row and must stay numeric
  used=$(ora_sql "$PRIMARY_SID" <<<"SELECT ROUND(value/1048576) FROM v\$pgastat WHERE name = 'total PGA allocated';" | tr -d '[:space:]')
  lim=$(ora_sql "$PRIMARY_SID" <<<"SELECT ROUND(value/1048576) FROM v\$system_parameter WHERE con_id = 0 AND name = 'pga_aggregate_limit';" | tr -d '[:space:]')
  [[ $used =~ ^[0-9]+$ && $lim =~ ^[0-9]+$ && $lim -gt 0 ]] || { PRE_ERR="cannot read total PGA allocated ('$used' MB) or a non-zero instance pga_aggregate_limit ('$lim' MB)"; return 1; }
  USED_MB=$used LIMIT_MB=$lim
  [ "$LIMIT_MB" -le "$MAX_LIMIT_MB" ] || { PRE_ERR="the instance pga_aggregate_limit ($LIMIT_MB MB) is above $MAX_LIMIT_MB MB: the session would need too much memory"; return 1; }
  [ "$USED_MB" -lt $((LIMIT_MB * 8 / 10)) ] || { PRE_ERR="total PGA allocated $USED_MB MB is already at 80% of the instance pga_aggregate_limit ($LIMIT_MB MB): other sessions, not this one, would be the top consumers"; return 1; }
  ALLOC_STEPS=$((LIMIT_MB - USED_MB))
  avail=$(rn "$PRIMARY_HOST" awk '/^MemAvailable:/ {print int($2/1024)}' /proc/meminfo | tr -d '[:space:]')
  [[ $avail =~ ^[0-9]+$ && $avail -ge $((ALLOC_STEPS * 2)) ]] || { PRE_ERR="MemAvailable on $PRIMARY_HOST is '$avail' MB, less than twice the span of ${ALLOC_STEPS} MB"; return 1; }
}

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  base_pre || return 1
  memory_preflight || return 1
  case $PARAM_ORIG in
    'unset|TRUE' | *'|TRUE') ;;
    *) PRE_ERR="$PDB sets its own $PARAM (${PARAM_ORIG%%|*}): the breach would take the PDB path, which writes no alert log entry"; return 1 ;;
  esac
  pga_headroom || return 1
  [ "$(owner_count)" = 0 ] || { PRE_ERR="the user $OWNER already exists in $PDB: not ours, not touched"; return 1; }
  log "$PARAM of $PDB is '$PARAM_ORIG', of the instance '$ROOT_ORIG' (read, not changed); total PGA $USED_MB MB of $LIMIT_MB MB; ALLOC_STEPS $ALLOC_STEPS, hold ${HOLD_S}s"
}

inject() {
  local n res t0 now step_iso entry
  START_AT=$(date +%s)
  LAG_BEFORE=$(lag_pair)
  PGA_BEFORE=$(pga_row)
  t0=$START_AT
  LAB_PW="Aa1$(openssl rand -hex 12)"
  in_pdb >/dev/null <<SQL || { FAILS+=("creating $OWNER failed"); return 1; }
CREATE USER $OWNER IDENTIFIED BY "$LAB_PW" PROFILE DEFAULT;
GRANT CREATE SESSION TO $OWNER;
SQL
  for n in $(seq 1 "$ATTEMPTS"); do
    now=$(date +%s)
    [ $((now - t0)) -lt "$TRIAL_CAP" ] || { FAILS+=("no ORA-04036 within ${TRIAL_CAP}s"); return 1; }
    step_iso=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    pga_headroom || { FAILS+=("attempt $n not started: $PRE_ERR"); return 1; }
    res=$(alloc) || res="MISS error"
    # the entry is written by the victim at the kill and shipped by the Collector within seconds; a kill without incident writes none.
    # Success is the entry, whatever the client saw: wait for it after an error (HIT or an unexpected one), look once after a completed hold
    entry=false
    case $res in
      HIT* | "MISS error" | "MISS -"*) wait_until 60 "ORA-04036 in the alert log" entry_since "$step_iso" && entry=true ;;
      *) entry_since "$step_iso" && entry=true ;;
    esac
    log "attempt $n: client saw '$res'; alert log entry $entry; used ${USED_MB} MB, $ALLOC_STEPS steps; total PGA $(pga_row)"
    STEPS_JSON=$(jq -c --argjson n "$n" --arg r "$res" --argjson e "$entry" --argjson u "$USED_MB" --argjson a "$ALLOC_STEPS" '. + [{attempt: $n, client: $r, alert_log_entry: $e, used_mb: $u, alloc_steps: $a}]' <<<"$STEPS_JSON")
    $entry && { STEP_HIT=$n; return 0; }
  done
  FAILS+=("no ORA-04036 entry in the alert log after $ATTEMPTS attempts")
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
  param_back || { FAILS+=("$PARAM of $PDB is not '$PARAM_ORIG' after the run (it is not changed here)"); rc=1; }
  [ "$(root_param_row)" = "$ROOT_ORIG" ] || { FAILS+=("$PARAM of the instance changed during the run"); rc=1; }
  PGA_AFTER=$(pga_row)
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the revert"); rc=1; }
  LAG_AFTER=$(lag_pair)
  return "$rc"
}
extra_checks() {
  [ -n "$START_AT" ] && [ -n "$STOP_AT" ] || return 0
  EXTRA_JSON=$(jq -n -c --argjson s0 "$START_AT" --argjson b "$STOP_AT" --arg pdb "$PDB" --arg orig "$PARAM_ORIG" --arg hit "$STEP_HIT" --argjson steps "$STEPS_JSON" --argjson lim "${LIMIT_MB:-0}" --argjson used "${USED_MB:-0}" --argjson alloc "$ALLOC_STEPS" \
    --arg p0 "$PGA_BEFORE" --arg p1 "$PGA_AFTER" --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" \
    '{pdb: $pdb, start_epoch: $s0, stop_epoch: $b, pga_aggregate_limit_original: $orig, instance_limit_mb: $lim, pga_before_mb: $used, alloc_steps: $alloc, hit_attempt: $hit, attempts: $steps,
      total_pga: {before: $p0, after_revert: $p1}, lag_transport_apply_s: {before: $l0, during: $l1, after: $l2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario private-memory-exhausted
