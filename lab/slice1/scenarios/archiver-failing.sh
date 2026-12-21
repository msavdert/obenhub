#!/usr/bin/env bash
# Scenario archiver-failing: remove all access to the repository directory that holds the archived WAL (chmod 000, so pgBackRest's archive-push, the archive_command of the primary, fails) and switch WAL segments until more than 8 wait for the archiver; expect PostgresArchivingFailing (pg_stat_archiver: last failure newer than last success) and PostgresArchiveBacklog (.ready files in pg_wal/archive_status) for pg-primary. The same fault makes `pgbackrest info` report an error for the stanza (status 99, seen 2026-11-13), so PgBackRestStanzaError may fire (it did in the smoke run of 2026-11-13); whether it does depends on how long the fault is held, so it is allowed, not expected. PgBackRestBackupStale cannot fire in a normal run: a backup is taken at the start and the age stays far below the limit. The periodic backups are paused for the run (after one synchronous backup); the revert restores the mode and resumes them (resume_backups takes a backup first when the last one is older than the interval); the archiver retries about once a minute and drains the backlog, which resolves both alerts.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresArchivingFailing:pg-primary" "PostgresArchiveBacklog:pg-primary")
ALLOW=("PgBackRestStanzaError:pgbackrest")
FAILING_SQL="SELECT (last_failed_time > coalesce(last_archived_time, '-infinity'))::int FROM pg_stat_archiver"
inject() {
  local i
  # no periodic backup (and checkpoint) while the fault is held; one backup is taken first
  pause_backups || return 1
  docker exec -u root "$PRIMARY" chmod 000 "$PGBR_WAL_DIR" || return 1
  # pg_switch_wal does nothing unless WAL was written since the last switch
  for i in $(seq 1 12); do
    psql_p -c "SELECT pg_logical_emit_message(true, 'obenhub', 'archiver-failing')" -c "SELECT pg_switch_wal()" >/dev/null || return 1
  done
  # the archiver tries again about once a minute; wait for its failure to show
  for i in $(seq 1 24); do
    [ "$(psql_p -c "$FAILING_SQL")" = 1 ] && break
    sleep 5
  done
  log "pg_stat_archiver: $(psql_p -F ' ' -c "SELECT failed_count, last_failed_wal FROM pg_stat_archiver")"
  [ "$(psql_p -c "$FAILING_SQL")" = 1 ] || return 1
  [ "$(psql_p -c "SELECT count(*) FROM pg_ls_archive_statusdir() WHERE name LIKE '%.ready'")" -gt 8 ]
}
revert() {
  local rc=0
  docker exec -u root "$PRIMARY" chmod 750 "$PGBR_WAL_DIR" || rc=1
  resume_backups || rc=1
  return "$rc"
}
# the reason of the failure must be readable where the alert's reader looks: pgBackRest's own error in VictoriaLogs
extra_checks() {
  local n
  n=$(vl_count "_time:>$T_INJECT service.instance.id:=pg-primary backend_type:=archive_command error_severity:=ERROR \"Permission denied\"") || n=0
  extra_set archive_command_errors "$n"
  [ "$n" -ge 1 ] || FAILS+=("no archive_command error in VictoriaLogs")
}
run_scenario archiver-failing
