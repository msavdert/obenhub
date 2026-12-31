#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016,SC2034
# Scenario restore-validation-failed: one RMAN restore validation of the CDB19 primary on ora-au-lab fails, then the
# managed validation succeeds (ADR 0008 decision 8).
#
# Fault: as the oracle user, under the lock the managed backup script uses (/home/oracle/rman-logs/.CDB19.lock):
#     restore database until time 'sysdate-3000' validate;
# A point in time 3000 days back is before the database's RESETLOGS, so RMAN ends with RMAN-20207 and leaves a
# FAILED row of OPERATION 'RESTORE VALIDATE', OBJECT_TYPE 'DB FULL' in V$RMAN_STATUS. Seen on CDB26 (26ai) and
# on CDB19 (19.33, suite oracle-20261231T105954Z-d98d232) on 2026-12-31; the scenario requires the row and the
# code and fails without them. Why this fault: it reads nothing and changes nothing (RESTORE ... VALIDATE writes
# no file, 19c Backup and Recovery Reference, RESTORE); no backup, file, parameter or cron line is touched. The
# only footprint is the row in the control file and one log file in /home/oracle/rman-logs.
#
# Expectation (packs/oracledb-backup/rules.yml): oracledb.backup.restore_validation.failed is 1 and
# OracleRestoreValidationFailed (for: 2m) fires for CDB19. Revert: the managed validation, the cron command of
# lab/oracle/scripts/rman.sh (rman-backup.sh CDB19 validate), which reads the backups of the whole database and
# succeeds, so the newest finished validation is not failed and the alert resolves. By hand it took
# 262 s on CDB19 (2026-12-31); the run records its time (extra.validate_elapsed_s). The revert is idempotent and
# runs on every exit path. A run that was killed leaves the alert firing until the next validation: run
# "/home/oracle/scripts/rman-backup.sh CDB19 validate" as oracle there.
#
# Guard (those of backup-failed, lib-backup.sh): waits for the minutes around a managed cron job to pass, with 15
# minutes before a job instead of 8 because the revert reads the whole database's backups under the lock (an
# archived log job that finds the lock held skips); refuses when the managed script is missing or does not know
# "validate" (mise run lab:oracle:rman), when there is no restore validation on record or the newest one did not
# complete, when the receiver does not report restore_validation.failed 0, or when the database's RESETLOGS is
# more than 3000 days back.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-backup.sh"

EXPECT=("OracleRestoreValidationFailed:$PRIMARY_SID")
ALLOW=()
DETECT_TIMEOUT=420
DETECT_DEADLINE=420
HOLD_AFTER_DETECT=30
RESOLVE_TIMEOUT=600
# headroom before a managed cron job (lib-backup.sh), and the longest wait for it: the window is 30 minutes
BK_NEAR_BEFORE=15
BK_WAIT_CLEAR=3000
# bound of one managed validation over ssh, seconds
VALIDATE_TIMEOUT=3600

UNTIL_DAYS=3000
TRIED="" START_AT="" FAILED_AT="" RESTORED_AT=""
VAL_BEFORE="" VAL_FAILED="" VAL_AFTER="" VAL_ELAPSED=""
RMAN_RC="" RMAN_CODES=null FAIL_LOG="" REVERT_RUNS=0
SERIES_AT_ALERT=null

# one failing RMAN run under the lock of the managed script; exit 75 when the lock is held
read -r -d '' FAIL_RUN <<'FAIL_EOF'
exec 9>"$LOGDIR/.$ORACLE_SID.lock"
flock -n 9 || { echo "lock held"; exit 75; }
cd "$LOGDIR" || exit 1
rman target / log="$LOGFILE" <<RMAN_EOF
restore database until time 'sysdate-$DAYS' validate;
RMAN_EOF
echo "rman rc=$?"
FAIL_EOF

# the newest finished restore validation of the database, as the pack reads it
# (packs/oracledb-backup/queries.yaml): "<status>|<seconds since it started>|<seconds it ran>", empty when none
last_validation() {
  ora_sql "$PRIMARY_SID" <<<"SELECT status || '|' || ROUND((SYSDATE - start_time) * 86400) || '|' || ROUND((end_time - start_time) * 86400) FROM (SELECT status, start_time, end_time FROM v\$rman_status WHERE row_type = 'COMMAND' AND operation = 'RESTORE VALIDATE' AND object_type = 'DB FULL' AND status NOT LIKE 'RUNNING%' ORDER BY start_time DESC, recid DESC) WHERE ROWNUM = 1;" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep . || true
}
val_status() { local v; v=$(last_validation) || return 1; echo "${v%%|*}"; }
val_good() { case $(val_status) in COMPLETED | 'COMPLETED WITH WARNINGS') true ;; *) false ;; esac; }
val_failed() { case $(val_status) in FAILED* | 'COMPLETED WITH ERRORS') true ;; *) false ;; esac; }
# val_since EPOCH: the newest finished validation started at or after EPOCH
val_since() {
  local v s; v=$(last_validation) || return 1
  s=$(cut -d'|' -f2 <<<"$v")
  [[ $s =~ ^[0-9]+$ ]] && [ "$s" -le "$(($(date +%s) - $1))" ]
}
val_series() { vm_query "max(last_over_time(oracledb.backup.restore_validation.failed{service.instance.id=\"$PRIMARY_SID\"}[2m]))"; }
# run_validate: the managed script, "validate" kind, as cron runs it (it takes
# the same lock; when another run holds it, it logs a skip and exits 0)
run_validate() {
  ( REMOTE_TIMEOUT=$VALIDATE_TIMEOUT; ora_sh "$PRIMARY_SID" "$BK_SCRIPT $PRIMARY_SID validate" </dev/null )
}

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  local old
  base_pre || return 1
  wait_cron_clear || { PRE_ERR=${PRE_ERR:-"a managed backup cron job still fires near now on $PRIMARY_HOST after ${BK_WAIT_CLEAR}s"}; return 1; }
  bk_script_present || { PRE_ERR="$BK_SCRIPT is missing or not executable on $PRIMARY_HOST (lab:oracle:rman)"; return 1; }
  rn "$PRIMARY_HOST" grep -q '^  validate)' "$BK_SCRIPT" || { PRE_ERR="$BK_SCRIPT on $PRIMARY_HOST has no validate kind (lab:oracle:rman)"; return 1; }
  cron_clear || { PRE_ERR="a managed backup cron job fires near now on $PRIMARY_HOST (it would hold the lock)"; return 1; }
  old=$(ora_sql "$PRIMARY_SID" <<<"SELECT CASE WHEN resetlogs_time > SYSDATE - $UNTIL_DAYS THEN 'yes' ELSE 'no' END FROM v\$database;" | tr -d '[:space:]')
  [ "$old" = yes ] || { PRE_ERR="the RESETLOGS of $PRIMARY_SID is not within the last $UNTIL_DAYS days ('$old'): the fault would not fail"; return 1; }
  VAL_BEFORE=$(last_validation)
  val_good || { PRE_ERR="the newest restore validation of $PRIMARY_SID is '${VAL_BEFORE:-none on record}', not completed (run $BK_SCRIPT $PRIMARY_SID validate as oracle once)"; return 1; }
  [ "$(val_series)" = 0 ] \
    || { PRE_ERR="the receiver does not report oracledb.backup.restore_validation.failed=0 for $PRIMARY_SID (packs/oracledb-backup/queries.yaml deployed? lab:oracle:collector)"; return 1; }
  log "newest restore validation (status|seconds ago|seconds run): $VAL_BEFORE"
}

inject() {
  local out ts
  TRIED=1
  START_AT=$(date +%s)
  ts=$(date -u +%Y%m%dT%H%M%S)
  FAIL_LOG="$BK_LOGDIR/${PRIMARY_SID}-validate-obenhub-restore-validation-failed-$ts.log"
  out=$( REMOTE_TIMEOUT=300 ora_sh "$PRIMARY_SID" "LOGDIR=$BK_LOGDIR LOGFILE=$FAIL_LOG DAYS=$UNTIL_DAYS bash -c $(printf '%q' "$FAIL_RUN")" </dev/null 2>&1 ) || true
  RMAN_RC=$(grep -E -o 'rman rc=[0-9]+' <<<"$out" | tail -n1 | cut -d= -f2)
  FAILED_AT=$(date +%s)
  log "failing validation returned: rc '${RMAN_RC:-none}'"
  [ -n "$RMAN_RC" ] || { FAILS+=("the failing RMAN run did not report a status: $(tail -n 3 <<<"$out" | tr '\n' '|')"); return 1; }
  [ "$RMAN_RC" != 0 ] || { FAILS+=("the restore validation before RESETLOGS returned 0"); return 1; }
  RMAN_CODES=$(rn "$PRIMARY_HOST" grep -E -o 'RMAN-[0-9]+|ORA-[0-9]+' "$FAIL_LOG" | sort | uniq -c \
    | sed -E 's/^ *([0-9]+) (.*)$/\1\t\2/' | jq -R -s -c 'split("\n") | map(select(length > 0) | split("\t") | {(.[1]): (.[0] | tonumber)}) | add // {}') || RMAN_CODES=null
  log "error codes in the RMAN log: $RMAN_CODES"
  jq -e 'has("RMAN-20207")' <<<"$RMAN_CODES" >/dev/null 2>&1 || { FAILS+=("the failing run did not end with RMAN-20207 (codes $RMAN_CODES): another fault than the intended one"); return 1; }
  # the row is filled when the command ends; allow a few seconds
  wait_until 60 "the failed validation in V\$RMAN_STATUS" val_failed || true
  VAL_FAILED=$(last_validation)
  log "newest restore validation now: '$VAL_FAILED'"
  val_failed || { FAILS+=("the failed RMAN run is not the newest restore validation as FAILED or COMPLETED WITH ERRORS: '$VAL_FAILED'"); return 1; }
  return 0
}

after_detect() {
  local f
  f=$(val_series)
  SERIES_AT_ALERT=${f:-null}
  log "oracledb.backup.restore_validation.failed at the alert: ${f:-none}"
  [ "$f" = 1 ] || { FAILS+=("the receiver reports oracledb.backup.restore_validation.failed '${f:-none}' after the alert, not 1"); return 1; }
}

revert() {
  local i rs
  [ -n "$TRIED" ] || return 0
  rs=$(date +%s)
  for i in 1 2 3; do
    REVERT_RUNS=$i
    run_validate >/dev/null 2>&1 || log "managed restore validation returned an error (attempt $i)"
    RESTORED_AT=$(date +%s)
    # a run that found the lock held logs a skip and exits 0: look at the row,
    # not the status. A validation that ran and failed is not run again: it is
    # a finding about the backups.
    if wait_until 30 "a restore validation finished since the revert began" val_since "$rs"; then break; fi
    [ "$i" = 3 ] || { log "no validation since the revert run $i, retrying in 60 s"; sleep 60; }
  done
  VAL_AFTER=$(last_validation)
  VAL_ELAPSED=$(cut -d'|' -f3 <<<"$VAL_AFTER")
  log "after the revert: newest restore validation '$VAL_AFTER', revert runs $REVERT_RUNS"
  if ! val_since "$rs" || ! val_good; then FAILS+=("no restore validation completed since the revert began, the newest is '$VAL_AFTER'"); return 1; fi
}

extra_checks() {
  [ -n "$START_AT" ] || return 0
  EXTRA_JSON=$(jq -n -c --argjson a "$START_AT" --argjson f "${FAILED_AT:-null}" --argjson r "${RESTORED_AT:-null}" \
    --argjson codes "${RMAN_CODES:-null}" --argjson sa "${SERIES_AT_ALERT:-null}" --arg el "$VAL_ELAPSED" \
    --arg rc "$RMAN_RC" --arg log "$FAIL_LOG" --arg v0 "$VAL_BEFORE" --arg v1 "$VAL_FAILED" --arg v2 "$VAL_AFTER" --argjson runs "$REVERT_RUNS" \
    '{fault: "RMAN restore database until time before RESETLOGS, validate", rman_log: $log, rman_exit_status: ($rc | tonumber? // null),
      error_codes_in_rman_log: $codes, start_epoch: $a, failed_epoch: $f, revert_validation_done_epoch: $r, validate_elapsed_s: ($el | tonumber? // null),
      newest_restore_validation: {before: $v0, after_fault: $v1, after_revert: $v2}, failed_series_at_alert: $sa, revert_runs: $runs}')
  log "extra: $EXTRA_JSON"
}

run_scenario restore-validation-failed
