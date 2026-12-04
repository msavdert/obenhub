# shellcheck shell=bash disable=SC2034,SC2016
# Shared by account-expiring.sh and account-locked.sh (source after lib.sh): a
# lab-only profile and an application user in PDB19 of the CDB19 primary, and
# their idempotent removal. Neither name starts with OBENHUB_ or C##, so the
# user is an application account to packs/oracledb-dg/queries-primary.yaml
# (oracledb.application_user.open), not a project monitoring account.
#
# The password of the lab user is random per run (openssl rand), reaches
# sqlplus on stdin only (ora_sql reads the script from stdin through ssh), is
# kept in a shell variable and is never printed, logged or written to a file or
# the result. No login with it is ever made. SQL*Plus output of a statement
# that carries it is held in memory only and reduced to its ORA-nnnnn codes
# (acct_codes), because an error would echo the line.

PDB=PDB19

# acct_prepare PROFILE USER: pre-flight shared by both scenarios (call from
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
