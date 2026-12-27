#!/usr/bin/env bash
# Scenario database-renamed: a client logs in to its own database on pg-primary over the network as the app role once a second; then the database is renamed (ALTER DATABASE ... RENAME) and the client keeps the old name. Every login passes authentication and ends with FATAL, SQLSTATE 3D000 (database does not exist). Expect PostgresFatalErrors for pg-primary (packs/postgresql/log-rules.yml: more than 5 FATAL lines in 5 minutes with a SQLSTATE that no other alert explains; vmalert-logs evaluates it every minute against VictoriaLogs). after_detect counts the 3D000 lines of the database in VictoriaLogs and requires the DDL line of the rename there (log_statement=ddl): the diagnosis event reads it as a change.
# Revert: give the database its name back, see the client log in again, stop it and drop the database; the alert resolves once 5 minutes hold 5 such lines or fewer (about 5 minutes after the revert).
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresFatalErrors:pg-primary")
DB="invoices_$(date -u +%m%d%H%M%S)"
CLIENT=obenhub-invoices-client # argument of the client's processes in the primary container
CLIENT_PID=""
# the loop ends on its own, so a harness killed before revert does not leave it running
CLIENT_LIFETIME=$((DETECT_TIMEOUT + HOLD_AFTER_DETECT + 300))

# the password is read from stdin, not argv
start_client() {
  printf '%s\n' "$APP_PASSWORD" | docker exec -i "$PRIMARY" sh -c '
    IFS= read -r PGPASSWORD; export PGPASSWORD PGCONNECT_TIMEOUT=5
    exec timeout "$1" sh -c "while :; do psql -h pg-primary -U app -d \"\$1\" -X -At -c \"SELECT 1\"; sleep 1; done" "$2" "$3"' \
    sh "$CLIENT_LIFETIME" "$CLIENT" "$DB" >/dev/null 2>&1 &
  CLIENT_PID=$!
}
client_gone() { ! docker exec "$PRIMARY" pgrep -f "$CLIENT" >/dev/null; }
stop_client() {
  docker exec "$PRIMARY" pkill -f "$CLIENT" 2>/dev/null
  [ -z "$CLIENT_PID" ] || kill "$CLIENT_PID" 2>/dev/null
  wait_until 30 "client gone" client_gone
}
has_db() { [ "$(psql_quiet -c "SELECT count(*) FROM pg_database WHERE datname = '$1'")" = 1 ]; }
sessions() { psql_quiet -c "SELECT sessions FROM pg_stat_database WHERE datname = '$DB'"; }
# more than $1 logins to the database since its statistics began
logged_in() { local n; n=$(sessions) && [ -n "$n" ] && [ "$n" -gt "$1" ]; }
# fails while another session is connected to the database: the caller retries
rename_db() { psql_p -c "ALTER DATABASE $1 RENAME TO $2" >/dev/null; }
missing_lines() { vl "_time:>$T_INJECT service.name:=postgresql service.instance.id:=pg-primary error_severity:=FATAL state_code:=3D000 dbname:=$DB | stats count() n" | jq -r '.n // 0'; }

# also the leftovers of a killed run
drop_databases() {
  local db dbs rc=0
  dbs=$(psql_quiet -c "SELECT datname FROM pg_database WHERE datname ~ '^invoices_[0-9]{10}(_old)?\$'") || return 1
  for db in $dbs; do psql_quiet -c "DROP DATABASE IF EXISTS $db WITH (FORCE)" >/dev/null || rc=1; done
  return "$rc"
}
inject() {
  { stop_client && drop_databases; } || { FAILS+=("cannot remove the leftovers of an earlier run"); return 1; }
  psql_quiet -c "CREATE DATABASE $DB" >/dev/null || { FAILS+=("cannot create database $DB"); return 1; }
  start_client
  wait_until 60 "the client logs in to $DB" logged_in 5 || { FAILS+=("the client did not log in to $DB before the rename"); return 1; }
  wait_until 60 "database $DB renamed" rename_db "$DB" "${DB}_old" || { FAILS+=("cannot rename database $DB"); return 1; }
  log "database $DB is now ${DB}_old; its client logs in once a second with the old name, for at most ${CLIENT_LIFETIME}s"
}
# logs ($1 LOG) and errors ($1 ERROR) of the rename statement; an attempt that fails while the client is connected
# has both
rename_lines() {
  local field="_msg:=\"statement: ALTER DATABASE $DB RENAME TO ${DB}_old\""
  [ "$1" = LOG ] || field="statement:=\"ALTER DATABASE $DB RENAME TO ${DB}_old\""
  vl "_time:>$T_INJECT service.instance.id:=pg-primary error_severity:=$1 $field | stats count() n" | jq -r '.n // 0'
}
after_detect() {
  local n logged errors
  n=$(missing_lines) || n=""
  log "3D000 lines for $DB in VictoriaLogs since the injection: ${n:-unreadable}"
  [ -n "$n" ] && [ "$n" -gt 5 ] 2>/dev/null || { FAILS+=("VictoriaLogs holds ${n:-no} FATAL 3D000 lines for $DB, more than 5 expected"); return 1; }
  logged=$(rename_lines LOG) || logged=""
  errors=$(rename_lines ERROR) || errors=""
  log "DDL lines of the rename in VictoriaLogs: ${logged:-unreadable} logged, ${errors:-unreadable} failed"
  [ -n "$logged" ] && [ -n "$errors" ] && [ "$logged" -gt "$errors" ] 2>/dev/null || { FAILS+=("VictoriaLogs holds no DDL line of a rename that did not fail (${logged:-?} logged, ${errors:-?} failed)"); return 1; }
  EXTRA_JSON=$(jq -n -c --argjson n "$n" --argjson l "$logged" --argjson e "$errors" '{missing_database_lines_at_detect: $n, rename_ddl_lines: $l, rename_ddl_errors: $e}')
}
revert() {
  local rc=0 before
  if has_db "${DB}_old"; then
    if wait_until 60 "database $DB has its name back" rename_db "${DB}_old" "$DB"; then
      before=$(sessions)
      wait_until 60 "the client logs in to $DB again" logged_in "$((${before:-0} + 2))" || { FAILS+=("the client did not log in after the database got its name back"); rc=1; }
    else
      rc=1
    fi
  fi
  stop_client || rc=1
  drop_databases || rc=1
  return "$rc"
}
run_scenario database-renamed
