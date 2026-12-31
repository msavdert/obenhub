# shellcheck shell=bash disable=SC2016,SC2034
# Shared by archiver-stuck.sh and recovery-area-full.sh (source after lib.sh; do
# not run it): both lower DB_RECOVERY_FILE_DEST_SIZE of the CDB19 primary with
# ALTER SYSTEM ... SCOPE=MEMORY (never the SPFILE, so an instance restart returns
# the original value) and put it back. Here: the reads of the recovery area, the
# archiver and destination 1, the guards before the change and the restore.
#
# The caller sets TARGET (the limit in force during the fault) and keeps its own
# revert(); these functions append to FAILS and set RESTORED_AT, MANUAL_ARCH,
# SWITCH_AFTER, FRA_AFTER, FB_AFTER, FBON_AFTER, ALERT_CODES_AFTER, GAP_AFTER
# and LAG_AFTER.

TRIED="" RESTORED_AT="" TARGET="" ORIG_LIMIT="" USED0="" RECL0="" FB0=""
FRA_BEFORE="" FRA_AFTER="" FB_BEFORE="" FB_AFTER="" FBON_BEFORE="" FBON_AFTER=""
ALERT_LINES0="" ALERT_CODES=null ALERT_CODES_AFTER=null
MANUAL_ARCH=false SWITCH_AFTER=""
LAG_BEFORE="" LAG_AFTER="" GAP_AFTER=""

ARCH_WAIT=90
MIN_TARGET=1073741824
MB=1048576
ALERT_LOG=/u01/app/oracle/diag/rdbms/cdb19/CDB19/trace/alert_CDB19.log

# fra_snap: "limit used reclaimable files" of V$RECOVERY_FILE_DEST, empty when no recovery area
fra_snap() { ora_sql "$PRIMARY_SID" <<<'SELECT space_limit || CHR(32) || space_used || CHR(32) || space_reclaimable || CHR(32) || number_of_files FROM v$recovery_file_dest;' | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'; }
# fb_snap: "files bytes" of the flashback logs
fb_snap() { ora_sql "$PRIMARY_SID" <<<'SELECT COUNT(*) || CHR(32) || NVL(SUM(bytes), 0) FROM v$flashback_database_logfile;' | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'; }
flashback_on() { ora_sql "$PRIMARY_SID" <<<'SELECT flashback_on FROM v$database;' | tr -d '[:space:]'; }
# limit_now: the in-memory value of DB_RECOVERY_FILE_DEST_SIZE
limit_now() { ora_sql "$PRIMARY_SID" <<<"SELECT value FROM v\$parameter WHERE name = 'db_recovery_file_dest_size';" | tr -d '[:space:]'; }
set_limit() { ora_sql "$PRIMARY_SID" >/dev/null <<<"ALTER SYSTEM SET db_recovery_file_dest_size = $1 SCOPE=MEMORY;"; }
restore_limit() { set_limit "$ORIG_LIMIT"; }
limit_restored() { [ "$(limit_now)" = "$ORIG_LIMIT" ]; }
# dest1: "status error" of the local archive destination (error text spaces as underscores, - when none)
dest1() {
  ora_sql "$PRIMARY_SID" <<<"SELECT status || ' ' || NVL(REPLACE(SUBSTR(error, 1, 120), ' ', '_'), '-') FROM v\$archive_dest WHERE dest_id = 1;" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'
}
dest1_valid() { [ "$(dest1)" = 'VALID -' ]; }
# unarchived: online groups that are not current and not archived
unarchived() { ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) FROM v\$log WHERE archived = 'NO' AND status <> 'CURRENT';" | tr -d '[:space:]'; }
arch_resumed() { dest1_valid && [ "$(unarchived)" = 0 ]; }
# alert log lines of this run: the alert log was ALERT_LINES0 lines long before the injection
alert_codes() {
  rn "$PRIMARY_HOST" tail -n "+$((ALERT_LINES0 + 1))" "$ALERT_LOG" | grep -E -o 'ORA-(19809|19804|19815|00257|16038|00270)' | sort | uniq -c \
    | sed -E 's/^ *([0-9]+) (.*)$/\1\t\2/' | jq -R -s -c 'split("\n") | map(select(length > 0) | split("\t") | {(.[1]): (.[0] | tonumber)}) | add // {}'
}
# dest1_series INSTANCE: the receiver's oracledb.archive_dest.valid series of destination 1 in the last minute, "<status>=<value>" per series
dest1_series() {
  curl -fsS "$VM/api/v1/query" --data-urlencode "query=last_over_time(oracledb.archive_dest.valid{service.instance.id=\"$1\",oracledb.archive_dest.id=\"1\"}[1m])" \
    | jq -r '[.data.result[] | "\(.metric["oracledb.archive_dest.status"])=\(.value[1])"] | sort | join(",")'
}
# vm_ra NAME INSTANCE: last value of the recovery area series in the last 2 minutes (the receiver of packs/oracledb-backup/queries.yaml collects every 60 s, read from the sample times of 2026-11-15)
vm_ra() { vm_query "max(last_over_time(oracledb.recovery_area.$1{service.instance.id=\"$2\"}[2m]))"; }

# fra_pre_state: the database side of the pre-flight, all read-only (sets
# PRE_ERR); reads ORIG_LIMIT, FRA_BEFORE, USED0, RECL0, FB_BEFORE, FB0 and
# FBON_BEFORE
fra_pre_state() {
  local s v f
  sync_ok || { PRE_ERR="the pair is not SYNCHRONIZED (protection level and fast-start failover status)"; return 1; }
  f=$(dg "$PRIMARY_SID" 'show fast_start failover') || { PRE_ERR="cannot read fast-start failover from the broker"; return 1; }
  grep -q -E '^ *Stuck Archiver +NO *$' <<<"$f" || { PRE_ERR="the fast-start failover health condition Stuck Archiver is not NO (a stuck archiver could fail the primary over): $(grep -E 'Stuck Archiver' <<<"$f" | tr -s ' ')"; return 1; }
  grep -q '(none)' < <(grep -A1 'Oracle Error Conditions' <<<"$f") || { PRE_ERR="fast-start failover has Oracle error conditions configured"; return 1; }
  s=$(dest1) || { PRE_ERR="cannot read V\$ARCHIVE_DEST of $PRIMARY_SID"; return 1; }
  [ "$s" = 'VALID -' ] || { PRE_ERR="local archive destination 1 of $PRIMARY_SID is '$s', not VALID"; return 1; }
  s=$(unarchived) || { PRE_ERR="cannot read V\$LOG of $PRIMARY_SID"; return 1; }
  [ "$s" = 0 ] || { PRE_ERR="$s online groups of $PRIMARY_SID wait for archiving"; return 1; }
  ORIG_LIMIT=$(limit_now)
  [[ $ORIG_LIMIT =~ ^[0-9]+$ ]] || { PRE_ERR="DB_RECOVERY_FILE_DEST_SIZE of $PRIMARY_SID is not a number: '$ORIG_LIMIT'"; return 1; }
  FRA_BEFORE=$(fra_snap)
  read -r v USED0 RECL0 _ <<<"$FRA_BEFORE"
  { [[ $v =~ ^[0-9]+$ ]] && [[ $USED0 =~ ^[0-9]+$ ]] && [[ $RECL0 =~ ^[0-9]+$ ]]; } || { PRE_ERR="no readable recovery area on $PRIMARY_SID: '$FRA_BEFORE'"; return 1; }
  [ "$v" = "$ORIG_LIMIT" ] || { PRE_ERR="V\$RECOVERY_FILE_DEST limit $v differs from DB_RECOVERY_FILE_DEST_SIZE $ORIG_LIMIT"; return 1; }
  FB_BEFORE=$(fb_snap)
  read -r _ f <<<"$FB_BEFORE"
  [[ $f =~ ^[0-9]+$ ]] || { PRE_ERR="cannot read the flashback logs: '$FB_BEFORE'"; return 1; }
  FBON_BEFORE=$(flashback_on)
  FB0=$f
}
# fra_pre_series: the Collector reports the limit the database reads and
# destination 1 of both databases as VALID (sets PRE_ERR)
fra_pre_series() {
  local v
  v=$(vm_ra limit "$PRIMARY_SID")
  [ "$v" = "$ORIG_LIMIT" ] || { PRE_ERR="the receiver reports oracledb.recovery_area.limit '${v:-none}' for $PRIMARY_SID, the database reads $ORIG_LIMIT (packs/oracledb-backup/queries.yaml deployed? lab:oracle:collector)"; return 1; }
  for v in "$PRIMARY_SID" "$STANDBY_SID"; do
    [ "$(dest1_series "$v")" = 'VALID=1' ] || { PRE_ERR="the receiver does not report oracledb.archive_dest.valid for destination 1 of $v as VALID=1 (got '$(dest1_series "$v")'; packs/oracledb-dg/queries.yaml deployed? lab:oracle:collector)"; return 1; }
  done
}

# arch_state: what resume_archiver says when the archiver does not resume (a caller may redefine it)
arch_state() { printf "destination 1 '%s', unarchived %s\n" "$(dest1)" "$(unarchived)"; }
# resume_archiver: with the limit restored, wait for ARCH to resume by itself, else ALTER SYSTEM ARCHIVE LOG ALL (recorded in MANUAL_ARCH)
resume_archiver() {
  limit_restored || { log "limit is not restored, archiver wait skipped"; return 1; }
  arch_resumed && return 0
  if ! wait_until "$ARCH_WAIT" "ARCH resumed (destination 1 VALID, no unarchived online group)" arch_resumed; then
    log "ARCH did not resume by itself in ${ARCH_WAIT}s ($(arch_state)): ALTER SYSTEM ARCHIVE LOG ALL"
    MANUAL_ARCH=true
    ora_sql "$PRIMARY_SID" <<<'ALTER SYSTEM ARCHIVE LOG ALL;' >/dev/null || true
    wait_until 120 "ARCH resumed after ARCHIVE LOG ALL" arch_resumed || { FAILS+=("ARCH did not resume: $(arch_state)"); return 1; }
  fi
}
# fra_restore: the first restore of the limit, three attempts
fra_restore() {
  local rc=0
  if retry restore_limit; then
    wait_until 60 "DB_RECOVERY_FILE_DEST_SIZE back to $ORIG_LIMIT" limit_restored || { FAILS+=("DB_RECOVERY_FILE_DEST_SIZE reads '$(limit_now)' 60 s after the restore, not $ORIG_LIMIT"); rc=1; }
    RESTORED_AT=$(date +%s)
    log "limit restored: $(limit_now)"
  else
    FAILS+=("restoring DB_RECOVERY_FILE_DEST_SIZE to $ORIG_LIMIT failed three times: the limit stays at $TARGET until the late re-check (SCOPE=MEMORY; the SPFILE still holds the original)")
    rc=1
  fi
  return "$rc"
}
# fra_restore_again: the restore of the late re-check
fra_restore_again() {
  local rc=0
  if retry restore_limit; then
    wait_until 60 "DB_RECOVERY_FILE_DEST_SIZE back to $ORIG_LIMIT (second restore)" limit_restored || { FAILS+=("limit still not $ORIG_LIMIT after the second restore"); rc=1; }
    [ -n "$RESTORED_AT" ] || RESTORED_AT=$(date +%s)
  else
    FAILS+=("the second restore of DB_RECOVERY_FILE_DEST_SIZE to $ORIG_LIMIT failed three times: the limit stays at $(limit_now)")
    rc=1
  fi
  return "$rc"
}
# fra_switch_after: a log switch must succeed again, but only once the limit is
# back: with the limit still lowered it would block (up to the remote timeout per
# attempt) before the late re-check retries the restore
fra_switch_after() {
  if ! limit_restored; then SWITCH_AFTER=skipped; FAILS+=("no log switch after the restore: the limit is not restored yet"); return 1
  elif retry log_switch; then SWITCH_AFTER=ok
  else SWITCH_AFTER=failed; FAILS+=("a log switch (ARCHIVE LOG CURRENT) failed three times after the restore"); return 1; fi
}
# fra_record_after: the recovery area after the revert; flashback must be as before
fra_record_after() {
  FRA_AFTER=$(fra_snap); FB_AFTER=$(fb_snap); FBON_AFTER=$(flashback_on)
  ALERT_CODES_AFTER=$(alert_codes) || ALERT_CODES_AFTER=null
  [ "$FBON_AFTER" = "$FBON_BEFORE" ] || { FAILS+=("FLASHBACK_ON of $PRIMARY_SID is '$FBON_AFTER' after the run, was '$FBON_BEFORE' (not changed back by this scenario)"); return 1; }
}
# fra_pair_after: the pair healthy again, no gap
fra_pair_after() {
  local rc=0
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the restore"); rc=1; }
  # the groups switched and archived above may still be ACTIVE (checkpoint_redo, lib.sh)
  checkpoint_redo
  GAP_AFTER=$(ora_sql "$STANDBY_SID" <<<'SELECT NVL(SUM(high_sequence# - low_sequence# + 1), 0) FROM v$archive_gap;' | tr -d '[:space:]') || GAP_AFTER=""
  LAG_AFTER=$(lag_pair)
  [ "$GAP_AFTER" = 0 ] || { FAILS+=("the standby reports a gap of '${GAP_AFTER:-unknown}' logs after the restore"); rc=1; }
  return "$rc"
}
