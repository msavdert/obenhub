# shellcheck shell=bash disable=SC2034,SC2016
# Shared by the account scenarios (account-expiring, account-locked,
# account-lock-transition, locked-account-login, user-session-limit; source after lib.sh): a
# lab-only profile and an application user in PDB19 of the CDB19 primary, and
# their idempotent removal. Neither name starts with OBENHUB_ or C##, so the
# user is an application account to packs/oracledb-dg/queries-primary.yaml
# (oracledb.application_user.open), not a project monitoring account.
#
# The password of the lab user is random per run (openssl rand), reaches
# sqlplus on stdin only (ora_sql reads the script from stdin through ssh), is
# kept in a shell variable and is never printed, logged or written to a file or
# the result. user-session-limit is the one scenario that logs in with it (from
# the observer VM, the connect line on stdin). SQL*Plus output of a statement
# that carries it is held in memory only and reduced to its ORA-nnnnn codes
# (acct_codes), because an error would echo the line.

PDB=PDB19

# acct_prepare PROFILE USER: pre-flight shared by these scenarios (call from
# lab_precondition after the base one); sets PRE_ERR and fails when not ready
acct_prepare() {
  local prof=$1 usr=$2 n
  [ "$(in_pdb <<<'SELECT open_mode FROM v$pdbs WHERE name = SYS_CONTEXT('"'"'USERENV'"'"', '"'"'CON_NAME'"'"');' | tr -d '[:space:]')" = READWRITE ] || { PRE_ERR="$PDB is not READ WRITE on $PRIMARY_SID"; return 1; }
  n=$(in_pdb <<<"SELECT (SELECT COUNT(*) FROM dba_users WHERE username = '$usr') || ' ' || (SELECT COUNT(DISTINCT profile) FROM dba_profiles WHERE profile = '$prof') FROM dual;" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')
  [ "$n" = '0 0' ] || { PRE_ERR="user $usr or profile $prof already exists in $PDB (users, profiles: $n); drop them first"; return 1; }
  # the deployed Collector config reads the account queries for PDB19 (the
  # application-user series; the expiry series of PDB19 can be empty when no
  # application account there has an EXPIRY_DATE, so it is not required)
  [ "$(vm_query "count(last_over_time(oracledb.application_user.open{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}[1m]))")" -ge 1 ] 2>/dev/null || { PRE_ERR="VictoriaMetrics holds no oracledb.application_user.open for $PDB (queries-primary.yaml deployed? mise run lab:oracle:collector)"; return 1; }
  # nothing else is already inside the 7 day window or closed: the run could not tell it from ours
  n=$(vm_query "count(last_over_time(oracledb.user.expiry_remaining{service.instance.id=\"$PRIMARY_SID\"}[1m]) < 604800 and last_over_time(oracledb.user.expiry_remaining{service.instance.id=\"$PRIMARY_SID\"}[1m]) > 0)")
  [ -z "$n" ] || [ "$n" = 0 ] || { PRE_ERR="$n account(s) already expire within 7 days"; return 1; }
  n=$(vm_query "count(last_over_time(oracledb.application_user.open{service.instance.id=\"$PRIMARY_SID\"}[1m]) == 0)")
  [ -z "$n" ] || [ "$n" = 0 ] || { PRE_ERR="$n application account(s) are already not open"; return 1; }
  return 0
}

# acct_codes COMMAND...: runs COMMAND with this stdin, keeps its output in
# memory only and prints just the ORA-nnnnn codes in it to stderr (the
# statements can hold a password; the output is never printed whole); the
# exit status is COMMAND's
acct_codes() {
  local out rc codes
  out=$("$@")
  rc=$?
  codes=$(grep -oE 'ORA-[0-9]{5}' <<<"$out" | sort -u | tr '\n' ' ') || true
  [ -z "$codes" ] || echo "${FUNCNAME[1]:-acct_codes}: sqlplus reported ${codes% }" >&2
  return "$rc"
}

# acct_create PROFILE LIMITS USER: CREATE PROFILE ... LIMIT <LIMITS> and CREATE
# USER with a random password in PDB19
acct_create() {
  local prof=$1 limits=$2 usr=$3 pw
  pw=$(openssl rand -hex 15) || return 1
  acct_codes in_pdb <<SQL
CREATE PROFILE $prof LIMIT $limits;
CREATE USER $usr IDENTIFIED BY "$pw" PROFILE $prof;
SQL
}

# acct_drop PROFILE USER: drop what exists, nothing when it does not; the user
# first (DROP PROFILE fails while a user has it)
acct_drop() {
  acct_codes in_pdb <<SQL
DECLARE n NUMBER;
BEGIN
  SELECT COUNT(*) INTO n FROM dba_users WHERE username = '$2';
  IF n > 0 THEN EXECUTE IMMEDIATE 'DROP USER $2 CASCADE'; END IF;
  SELECT COUNT(DISTINCT profile) INTO n FROM dba_profiles WHERE profile = '$1';
  IF n > 0 THEN EXECUTE IMMEDIATE 'DROP PROFILE $1'; END IF;
END;
/
SQL
}

# acct_gone PROFILE USER: succeeds when neither exists in PDB19
acct_gone() {
  [ "$(in_pdb <<<"SELECT (SELECT COUNT(*) FROM dba_users WHERE username = '$2') + (SELECT COUNT(DISTINCT profile) FROM dba_profiles WHERE profile = '$1') FROM dual;" | tr -d '[:space:]')" = 0 ]
}

# acct_row USER: "STATUS|EXPIRY_DATE (ISO, empty if none)|seconds to expiry (empty if none)|LOCK_DATE (ISO)"
acct_row() {
  in_pdb <<<"SELECT account_status || '|' || TO_CHAR(expiry_date, 'YYYY-MM-DD\"T\"HH24:MI:SS') || '|' || ROUND((expiry_date - SYSDATE) * 86400) || '|' || TO_CHAR(lock_date, 'YYYY-MM-DD\"T\"HH24:MI:SS') FROM dba_users WHERE username = '$1';" | tr -d '[:space:]'
}

# The functions below are for the scenarios that also need the VM-side net and
# may have open sessions of the lab user (account-lock-transition,
# locked-account-login, user-session-limit).

# The net: a transient timer on the primary's VM that, as the oracle OS user,
# kills the sessions of the lab user and drops user and profile after SECONDS,
# whatever happens to this shell. Its exit code starts at 2 and is cleared only
# when both are gone; 4 means the switch to the PDB failed. The host is the one
# that is primary at the start: after a role change it has to be done by hand.
read -r -d '' ACCT_NET_SCRIPT <<'NET_EOF'
export PATH="$ORACLE_HOME/bin:$PATH"
sqlplus -s -L '/ as sysdba' <<SQL
variable rc number
exec :rc := 2
whenever sqlerror exit 4
alter session set container=$PDB;
whenever sqlerror continue
DECLARE n NUMBER;
BEGIN
  FOR k IN 1 .. 15 LOOP
    FOR x IN (SELECT sid, serial# FROM v\$session WHERE username = '$USR') LOOP
      BEGIN EXECUTE IMMEDIATE 'ALTER SYSTEM KILL SESSION ''' || x.sid || ',' || x.serial# || ''' IMMEDIATE'; EXCEPTION WHEN OTHERS THEN NULL; END;
    END LOOP;
    BEGIN
      SELECT COUNT(*) INTO n FROM dba_users WHERE username = '$USR';
      IF n > 0 THEN EXECUTE IMMEDIATE 'DROP USER $USR CASCADE'; END IF;
      SELECT COUNT(DISTINCT profile) INTO n FROM dba_profiles WHERE profile = '$PROF';
      IF n > 0 THEN EXECUTE IMMEDIATE 'DROP PROFILE $PROF'; END IF;
      :rc := 0;
      EXIT;
    EXCEPTION WHEN OTHERS THEN DBMS_SESSION.SLEEP(2);
    END;
  END LOOP;
END;
/
exit :rc
SQL
NET_EOF

# acct_net_state NAME: "<timer> <service>" load states of the net unit
acct_net_state() { rn "$PRIMARY_HOST" systemctl show -p LoadState --value "$1.timer" "$1.service" | tr -s '\n' ' ' | sed 's/ *$//'; }

# acct_net_arm NAME SECONDS PROFILE USER: fails when a unit of that name is
# already loaded or cannot be started
acct_net_arm() {
  local name=$1 after=$2 prof=$3 usr=$4 oh
  [ "$(acct_net_state "$name")" = "not-found not-found" ] || return 1
  oh=$(rn "$PRIMARY_HOST" awk -F: -v s="$PRIMARY_SID" '$1==s {print $2}' /etc/oratab) && [ -n "$oh" ] || return 1
  rn "$PRIMARY_HOST" systemd-run --unit="$name" --collect --quiet --on-active="$after" --uid=oracle \
    --setenv=ORACLE_SID="$PRIMARY_SID" --setenv=ORACLE_HOME="$oh" --setenv=PATH="/usr/bin:/bin" --setenv=PDB="$PDB" \
    --setenv=PROF="$prof" --setenv=USR="$usr" bash -c "$ACCT_NET_SCRIPT"
}

# acct_net_stop NAME: stop the unit; succeeds when nothing of it is loaded
acct_net_stop() {
  rn "$PRIMARY_HOST" systemctl stop "$1.timer" "$1.service" >/dev/null 2>&1
  rn "$PRIMARY_HOST" systemctl reset-failed "$1.timer" "$1.service" >/dev/null 2>&1
  [ "$(acct_net_state "$1")" = "not-found not-found" ]
}

# acct_drop_killing PROFILE USER: acct_drop, after killing the user's sessions
# (DROP USER fails while one is connected)
acct_drop_killing() {
  acct_codes in_pdb <<SQL
DECLARE n NUMBER;
BEGIN
  FOR k IN 1 .. 15 LOOP
    FOR x IN (SELECT sid, serial# FROM v\$session WHERE username = '$2') LOOP
      BEGIN EXECUTE IMMEDIATE 'ALTER SYSTEM KILL SESSION ''' || x.sid || ',' || x.serial# || ''' IMMEDIATE'; EXCEPTION WHEN OTHERS THEN NULL; END;
    END LOOP;
    SELECT COUNT(*) INTO n FROM v\$session WHERE username = '$2' AND status <> 'KILLED';
    EXIT WHEN n = 0;
    DBMS_SESSION.SLEEP(2);
  END LOOP;
END;
/
SQL
  acct_drop "$1" "$2"
}

# acct_revert NAME PROFILE USER: the revert of those scenarios: drop (three
# attempts), check both gone, stop the net only when they are
acct_revert() {
  local name=$1 prof=$2 usr=$3
  retry acct_drop_killing "$prof" "$usr" || { FAILS+=("dropping $usr and $prof failed three times: they may be left in $PDB (DROP USER $usr CASCADE; DROP PROFILE $prof;); the net timer $name is left armed"); return 1; }
  wait_until 60 "lab user and profile gone" acct_gone "$prof" "$usr" || { FAILS+=("$usr or $prof still exists in $PDB after the drop; the net timer $name is left armed"); return 1; }
  retry acct_net_stop "$name" || { FAILS+=("stopping the net timer $name failed three times"); return 1; }
  log "user and profile dropped, net stopped"
}
