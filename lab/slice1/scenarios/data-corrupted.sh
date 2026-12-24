#!/usr/bin/env bash
# Scenario data-corrupted: damage one page of a scratch table on the primary and read it. The table (autovacuum off, frozen, so nothing dirties it) is written in the postgres database. The periodic backups are paused with one backup, whose checkpoint flushes the table (pause_backups), so that no backup reads the damaged file; the run then waits for headroom under PostgresCheckpointsRequested (checkpoint_headroom). 16 bytes in the tuple area of its block 0 are overwritten in the data file (page header and LSN untouched, so the page checksum no longer matches), the clean copy in shared buffers is evicted (pg_buffercache_evict_relation, PostgreSQL 19) and one select reads the table: it must fail with SQLSTATE XX001 "invalid page", and pg_stat_database.checksum_failures of the database must rise. Expect PostgresDataCorruption for pg-primary, from both of its rules: the metric rule (rules.yml, checksum_failures) and the log rule (log-rules.yml, the jsonlog lines); after_detect checks each in its own vmalert. No server restart. The file is written only after it is shown to be the scratch table's own: the path is base/<oid of database postgres>/<filenode of the table>, a regular file of the table's size whose block 0 holds the table's marker; any other answer fails the run before a write.
# Revert drops the table (at commit PostgreSQL truncates the file of a dropped table to 0 bytes and removes it after the next checkpoint: mdunlinkfork, src/backend/storage/smgr/md.c at REL_19_0), drops the extension pg_buffercache (no other part of the lab uses it, so it is dropped always, also one a killed run left) and starts the periodic backups again if this run paused them. It leaves them stopped when the table could not be dropped: a backup would read the damaged file and flag itself (backup-checksum-error). The lab's precondition refuses the next run while the table exists, also after a killed run. The standby keeps its intact copy: the overwrite is not in the WAL.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresDataCorruption:pg-primary")
# 15 s collection, 15 s evaluation; the log rule every minute; and a margin
DETECT_TIMEOUT=300
# both rules look back 10 minutes, then Alertmanager has to deliver the resolution
RESOLVE_TIMEOUT=900
SETTLE_TIMEOUT=900
TABLE=data_corrupted
MARKER=obenhub-data-corrupted
OFFSET=4096   # byte inside block 0: the tuple area, past the 24-byte page header
PAUSE_STARTED=0

checksum_failures() { psql_p -c "SELECT checksum_failures FROM pg_stat_database WHERE datname = 'postgres'"; }
# own_file PATH: PATH (relative to the data directory) is the scratch table's first segment, and only that
own_file() {
  local want
  want=$(psql_p -c "SELECT 'base/' || d.oid || '/' || pg_relation_filenode('public.$TABLE') FROM pg_database d WHERE d.datname = 'postgres' AND current_database() = 'postgres'") || return 1
  [[ "$1" =~ ^base/[0-9]+/[0-9]+$ ]] && [ "$1" = "$want" ] || return 1
  # shellcheck disable=SC2016
  docker exec -u postgres "$PRIMARY" sh -c '
    f="$PGDATA/$1"
    [ -f "$f" ] && [ ! -L "$f" ] && [ "$(stat -c %s "$f")" = "$2" ] && head -c "$3" "$f" | grep -qa "$4"' \
    sh "$1" "$(psql_p -c "SELECT pg_relation_size('public.$TABLE')")" "$(psql_p -c "SHOW block_size")" "$MARKER"
}

inject() {
  local path before out evicted
  psql_p -c "DROP TABLE IF EXISTS public.$TABLE" >/dev/null || return 1
  [ "$(psql_p -c "SHOW data_checksums")" = on ] || { FAILS+=("data checksums are off on the primary"); return 1; }
  psql_p -c "CREATE EXTENSION IF NOT EXISTS pg_buffercache" >/dev/null || return 1
  psql_p >/dev/null <<EOF || { FAILS+=("creating table $TABLE failed"); return 1; }
CREATE TABLE public.$TABLE WITH (autovacuum_enabled = off) AS
  SELECT g AS id, '$MARKER' || repeat('x', 200) AS pad FROM generate_series(1, 200) g;
VACUUM (FREEZE) public.$TABLE;
EOF
  PAUSE_STARTED=1   # before the call: it can stop the service and then fail
  pause_backups || { FAILS+=("pausing the periodic backups (stop and one backup) failed"); return 1; }
  # nothing below writes to the table until the read, so its buffers stay clean for the eviction
  wait_until 600 "no requested checkpoint on the primary in the last 5 minutes" checkpoint_headroom || return 1
  before=$(checksum_failures) || return 1
  [ -n "$before" ] || { FAILS+=("no checksum_failures for database postgres"); return 1; }
  path=$(psql_p -c "SELECT pg_relation_filepath('public.$TABLE')") || return 1
  own_file "$path" || { FAILS+=("'$path' is not shown to be the file of $TABLE: nothing written"); return 1; }
  # shellcheck disable=SC2016
  docker exec -u postgres "$PRIMARY" sh -c 'printf "OBENHUB-CORRUPT!" | dd of="$PGDATA/$1" bs=1 seek="$2" conv=notrunc status=none' \
    sh "$path" "$OFFSET" || { FAILS+=("overwriting block 0 of $path failed"); return 1; }
  log "overwrote 16 bytes at block 0 offset $OFFSET of $path"
  # a dirty buffer would be written over the damage, a pinned one kept: neither is expected
  evicted=$(psql_p -F ' ' -c "SELECT buffers_flushed, buffers_skipped FROM pg_buffercache_evict_relation('public.$TABLE')") || return 1
  [ "$evicted" = "0 0" ] || { FAILS+=("evicting $TABLE: flushed and skipped '$evicted', expected '0 0'"); return 1; }
  if out=$(psql_p -v VERBOSITY=verbose -c "SELECT count(pad) FROM public.$TABLE" 2>&1); then
    FAILS+=("reading the damaged page succeeded: $out"); return 1
  fi
  grep -q 'XX001.*invalid page in block 0' <<<"$out" || { FAILS+=("unexpected error: $out"); return 1; }
  log "read failed as expected: $(head -n1 <<<"$out")"
  EXTRA_JSON=$(jq -n -c --arg file "$path" --argjson before "$before" --argjson after "$(checksum_failures)" \
    '{damaged_file: $file, checksum_failures_before: $before, checksum_failures_after: $after}') || return 1
  [ "$(checksum_failures)" -gt "$before" ] || { FAILS+=("checksum_failures did not rise from $before"); return 1; }
}
metric_rule_firing() { [ -n "$(vm_query 'last_over_time(ALERTS{alertname="PostgresDataCorruption",alertstate="firing","service.instance.id"="pg-primary"}[1m])')" ]; }
log_rule_firing() {
  curl -fsS "$VMALERT_LOGS/api/v1/alerts" \
    | jq -e '.data.alerts | any(.name == "PostgresDataCorruption" and .state == "firing" and .labels["service.instance.id"] == "pg-primary")' >/dev/null
}
after_detect() {
  wait_until 180 "the metric rule firing (vmalert)" metric_rule_firing || return 1
  wait_until 180 "the log rule firing (vmalert-logs)" log_rule_firing || return 1
}
revert() {
  local rc=0
  if psql_p -c "DROP TABLE IF EXISTS public.$TABLE" >/dev/null; then
    [ "$PAUSE_STARTED" = 0 ] || resume_backups || rc=1
  else
    echo "table $TABLE not dropped: a backup would read its damaged page. Drop it, then run docker compose -p $PROJECT start $BACKUP_SVC" >&2
    rc=1
  fi
  psql_p -c "DROP EXTENSION IF EXISTS pg_buffercache" >/dev/null || rc=1
  return "$rc"
}
run_scenario data-corrupted
