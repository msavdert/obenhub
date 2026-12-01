#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016,SC2034
# Adapter of the ADB lab (lab/adb/) for the shared fault scenario machinery in
# lab/scenarios/lib-core.sh (its header lists what an adapter provides). Source
# it from a scenario; do not run it. A scenario defines EXPECT, inject() and
# revert() and calls run_scenario.
#
# The database is an Oracle Autonomous Database reached over the internet, so
# SQL runs on this machine in SQLcl (lab/adb/sqlcl.sh) as ADMIN; there is no
# docker exec into a database. Everything the scenarios need comes from the
# environment of lab/adb/run.sh (target, connection, passwords, backend URLs and
# containers); started on its own the adapter stops. Sessions that must stay
# open are background SQLcl processes on this machine (bg_sql), killed by
# bg_kill in revert. No alert log reaches the backend (a managed service has no
# file to read), so there is no lab_final_checks and CRASH_RESTARTS is null.
#
# Every record carries target, db_version and sessions_limit in "extra", so a
# scenario must add to it with extra_set, never assign EXTRA_JSON.
#
# Needs: sql (SQLcl), docker, curl, jq, a lab started by lab/adb/run.sh.

SC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(cd "$SC_DIR/.." && pwd)"
REPO_DIR="$(cd "$LAB_DIR/../.." && pwd)"
: "${ADB_LAB_TARGET:?run this through lab/adb/run.sh (it starts the backend and the Collector)}"
# run.sh's own lock file: this lab shares no container, database or port with the other labs (README)
: "${SUITE_LOCK_FILE:?run this through lab/adb/run.sh (it sets the lock file of this lab)}"
TARGET=$ADB_LAB_TARGET
# not results/runs.jsonl: scripts/check-evidence.sh discovers labs by that name (README of the lab)
RESULTS="$LAB_DIR/results/$TARGET.jsonl"
: "${VL:?}" "${AM:?}" "${VM:?}" "${VMALERT:?}" "${VMALERT_C:?}" "${AM_C:?}"
: "${ADB_LAB_HOST:?}" "${ADB_LAB_PORT:?}" "${ADB_LAB_SERVICE:?}" "${ADB_LAB_ADMIN_PW:?}" "${ADB_LAB_MON_PW:?}" "${ADB_LAB_ACC_PW:?}"
PROJECT=${ADB_LAB_PROJECT:?}
COMPOSE_DIR=${ADB_LAB_COMPOSE_DIR:?}
INSTANCE=${ADB_LAB_INSTANCE_ID:?}

# Same files, same order as the containers read them: inventory.yml (the
# generated one of run.sh: it expects this target, not the example's), then
# packs/*/rules.yml (the container sorts the glob in the C locale), then
# alertmanager.yml (deploy/compose/compose.yaml).
_lc_collate=${LC_COLLATE-}
LC_COLLATE=C
CONFIG_FILES=("$COMPOSE_DIR/inventory.yml" "$REPO_DIR"/packs/*/rules.yml "$REPO_DIR/deploy/compose/alertmanager.yml")
LC_COLLATE=$_lc_collate
unset _lc_collate
VMALERT_LOADED_CAT='cat /etc/vmalert/inventory.yml /etc/obenhub/packs/*/rules.yml'
# the record carries crash_restarts: null (no alert log to read)
CRASH_RESTARTS=null

# shellcheck source=lab/scenarios/lib-core.sh
. "$SC_DIR/../../scenarios/lib-core.sh"

extra_set target "$(jq -n -c --arg t "$TARGET" '$t')"
extra_set db_version "$(jq -n -c --arg v "${ADB_LAB_DB_VERSION:-unknown}" '$v')"
extra_set sessions_limit "${ADB_LAB_SESSIONS_LIMIT:-null}"

# sql_admin: SQL on stdin as ADMIN (lab/adb/sqlcl.sh: password on stdin only, output filtered)
sql_admin() { "$LAB_DIR/sqlcl.sh" ADMIN; }
# sql_admin_1 SQL: the first line of the output of one statement, trimmed
sql_admin_1() { printf '%s\n' "$1" | sql_admin | head -n 1 | tr -d '\r' | sed 's/^ *//;s/ *$//'; }

# bg_sql SECONDS: stdin is the SQL of a background ADMIN session. It runs under setsid, so the pid of
# the setsid'ed bash is the id of its own SESSION, and every process of the chain (bash, timeout, the
# sql launcher, java) is in that session. The session ends when the SQL does (the scenario's SQL
# sleeps with dbms_session.sleep) or at SECONDS (timeout); bg_kill ends them all.
BG_PIDS=()
bg_sql() {
  local sql
  sql=$(cat)
  ADB_LAB_SQL_TIMEOUT=$1 setsid bash -c 'printf "%s\n" "$1" | "$2" ADMIN' _ "$sql" "$LAB_DIR/sqlcl.sh" >/dev/null 2>&1 &
  BG_PIDS+=("$!")
}
# bg_kill: TERM, then after two seconds KILL, to the sessions bg_sql started and to nothing else (GNU
# timeout moves itself into its own process group, so a signal to the group of the bash would miss it
# and everything below it; a session id is not changed by that). A pid that is not a number, or is
# this shell's own session, is skipped.
bg_kill() {
  local p own
  own=$(ps -o sid= -p $$ | tr -d ' ')
  for p in "${BG_PIDS[@]}"; do
    if [[ $p =~ ^[0-9]+$ ]] && [ "$p" != "$own" ] && [ "$p" -gt 1 ]; then pkill -TERM -s "$p" 2>/dev/null; fi
  done
  sleep 2
  for p in "${BG_PIDS[@]}"; do
    if [[ $p =~ ^[0-9]+$ ]] && [ "$p" != "$own" ] && [ "$p" -gt 1 ]; then pkill -KILL -s "$p" 2>/dev/null; fi
  done
  BG_PIDS=()
  return 0
}

# component versions recorded under "images": the backend's images and the database
component_versions() {
  { (cd "$COMPOSE_DIR" && docker compose -p "$PROJECT" config --images 2>/dev/null) | sort -u
    printf 'oracle %s (Autonomous Database, %s)\n' "${ADB_LAB_DB_VERSION:-unknown}" "$TARGET"
  } | jq -R . | jq -s -c .
}

collector_running() { [ -n "$(docker ps -q -f name="^$PROJECT-otelcol\$")" ]; }
# the Collector container runs (the database logins are run.sh's, a login costs about 20 s of JVM start)
lab_precondition() {
  collector_running || { PRE_ERR="the Collector container $PROJECT-otelcol is not running"; return 1; }
}

# create_scratch TABLE COLUMNS: creates ADMIN.TABLE in one atomic block that refuses (ORA-20001) when
# a table of that name exists: the run never touches what it did not create. Returns 0 when created,
# 2 when it existed (nothing to drop), 1 on any other failure (the table may exist: drop_scratch).
create_scratch() {
  local out
  out=$(sql_admin <<SQL
whenever sqlerror exit failure
DECLARE
  n NUMBER;
BEGIN
  SELECT COUNT(*) INTO n FROM all_tables WHERE owner = 'ADMIN' AND table_name = '$1';
  IF n > 0 THEN raise_application_error(-20001, 'ADMIN.$1 exists'); END IF;
  EXECUTE IMMEDIATE 'CREATE TABLE ADMIN.$1 ($2)';
END;
/
SQL
  ) && return 0
  case "$out" in *ORA-20001*) return 2 ;; esac
  printf '%s\n' "$out" | tail -n 3 >&2
  return 1
}
# kill_block: the PL/SQL that ends the database sessions of this lab (module obenhub-lab, set by the
# scenarios' background sessions) with ALTER SYSTEM KILL SESSION as ADMIN, one output line per session:
# "KILLED sid,serial#" or "KILLFAIL sid,serial#: <error>"
kill_block() {
  cat <<'PLSQL'
BEGIN
  FOR s IN (SELECT sid, serial# FROM v$session WHERE module = 'obenhub-lab') LOOP
    BEGIN
      EXECUTE IMMEDIATE 'ALTER SYSTEM KILL SESSION ''' || s.sid || ',' || s.serial# || ''' IMMEDIATE';
      dbms_output.put_line('KILLED ' || s.sid || ',' || s.serial#);
    EXCEPTION WHEN OTHERS THEN
      dbms_output.put_line('KILLFAIL ' || s.sid || ',' || s.serial# || ': ' || SQLERRM);
    END;
  END LOOP;
END;
/
PLSQL
}
# drop_scratch TABLE: ends the sessions of this lab (kill_block; its result is logged), then drops
# ADMIN.TABLE, retrying for a minute while the killed sessions roll back (ORA-00054). Idempotent;
# returns 0 when the table is gone.
drop_scratch() {
  local out
  out=$({ printf 'whenever sqlerror continue\nset serveroutput on\n'; kill_block
    cat <<SQL
BEGIN
  FOR i IN 1..12 LOOP
    BEGIN
      EXECUTE IMMEDIATE 'DROP TABLE ADMIN.$1 PURGE';
      dbms_output.put_line('DROPPED');
      RETURN;
    EXCEPTION WHEN OTHERS THEN
      IF SQLCODE = -942 THEN dbms_output.put_line('DROPPED'); RETURN; END IF;
      dbms_session.sleep(5);
    END;
  END LOOP;
  dbms_output.put_line('LEFT');
END;
/
SQL
  } | sql_admin)
  log "KILL SESSION of the lab's sessions: $(grep -E '^KILL' <<<"$out" | tr '\n' ';')"
  case "$out" in *DROPPED*) return 0 ;; esac
  printf '%s\n' "$out" | tail -n 3 >&2
  return 1
}
