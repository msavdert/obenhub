#!/usr/bin/env bash
# Scenario redo-gap: the standby CDB19_STBY lacks one archived log that the primary CDB19 cannot send. Redo transport is switched off through the broker (TRANSPORT-OFF, as in transport-cut), the primary switches logs until one that was filled after the stop has left the online groups, that ONE archived log is renamed in its own directory on the primary VM (the recorded name plus .obenhub-gap, nothing is deleted), and transport is switched on again. Data Guard then fetches the missed logs by itself, all but the renamed one.
# Expectation, derived from packs/oracledb-dg/rules.yml: V$ARCHIVE_GAP on the standby names the sequence (oracledb.dataguard.missing_log.count above 0, read every 15 s) and destination 2 of the primary leaves GAP_STATUS NO GAP (it read UNRESOLVABLE GAP in the trial of 2026-12-17), so OracleRedoGap (hold 1m) fires for both databases; while the standby lacks redo the protection level stays below the mode and fast-start failover is not synchronized, so OracleProtectionDegraded (1m) and OracleFastStartFailoverNotSynchronized (2m) fire for CDB19. Transport is off for about 20 s only, too short for OracleRedoDestinationInvalid and OracleStandbyDataStale (both transport-cut's), which fail the run. inject() waits for the V$ARCHIVE_GAP row that covers the renamed sequence before the alerts are waited for; when no row appears, the run fails and says where the standby has the sequence from.
# ALLOW: see the list below, each with its reason.
# What is renamed, and what never is: the candidate is read from V$ARCHIVED_LOG (local destination 1, status A, not deleted, current incarnation, the second sequence after TRANSPORT-OFF) and used only when its name lies in the recovery area, ends in .arc and carries that sequence, is no member of V$LOGFILE (online and standby logs) or V$DATAFILE, the sequence is in no online group any more (V$LOG; Data Guard could otherwise read it there), the standby has no row for it, and the path is a regular file with nothing at the new name. The rename runs as the oracle user with mv -n, and the inode and size are compared before and after, also in the revert.
# Guard: the shared pre-flight, SYNCHRONIZED, no RMAN process running and no managed backup due within the run (lib-backup.sh): rman-backup.sh arch backs up every log not backed up yet, then runs crosscheck archivelog all and delete noprompt expired archivelog all (lab/oracle/files/rman-backup.sh), which would fail on the renamed log or drop its record (Oracle behaviour, not run in the lab). The net unit does not exist.
# Revert: from the shared exit trap, idempotent, also after a failed inject: rename back (nothing to do when the name is there already; with both names present nothing is touched and the run fails), catalog the log again if its record is gone, TRANSPORT-ON, wait until V$ARCHIVE_GAP is empty, then for the healthy SYNCHRONIZED pair. When the gap is not closed by itself within GAP_SELF s, transport is stopped and started once to make the primary look again (extra.gap_closed_by).
# Safety net: a transient timer on the primary VM (obenhub-redo-gap-net, NET_AFTER s after the start, before the next managed backup can run) that renames the log back and sets TRANSPORT-ON when this shell cannot; it does not survive a reboot of the VM.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-backup.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-roles.sh"

EXPECT=("OracleRedoGap:$STANDBY_SID" "OracleRedoGap:$PRIMARY_SID" "OracleProtectionDegraded:$PRIMARY_SID" "OracleFastStartFailoverNotSynchronized:$PRIMARY_SID")
# OracleStandbyLag for CDB19_STBY: apply stops at the missing log; the lab limit of 60 s for 2 m is passed about 4 minutes after the stop, near the revert.
ALLOW=("OracleStandbyLag:$STANDBY_SID")
DETECT_DEADLINE=700
HOLD_AFTER_DETECT=60
GAP_WAIT=300
GAP_SELF=420
NET=obenhub-redo-gap-net
NET_AFTER=1500
# a managed backup must not run before the net has put the log back
RUN_WINDOW=35
BK_NEAR_BEFORE=$RUN_WINDOW
BK_WAIT_CLEAR=$(((BK_NEAR_BEFORE + BK_NEAR_AFTER + 1) * 60))

OFF_AT="" ON_AT="" HID_AT="" GAP_AT="" REVERT_AT="" BACK_AT="" CLOSED_AT=""
SEQ="" LOGF="" HIDDEN="" FSTAT="" NET_TRIED="" CLOSED_BY="" FRA="" MARK_P="" MARK_S="" GAP_ROW="" DEST_GAP=""

restored() { healthy_pair && sync_ok; }
num() { tr -d '[:space:]'; }
current_seq() { ora_sql "$PRIMARY_SID" <<<"SELECT sequence# FROM v\$log WHERE status = 'CURRENT';" | num; }
seq_online() { ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) FROM v\$log WHERE sequence# = $1;" | num; }
gap_rows() { ora_sql "$STANDBY_SID" <<<"SELECT low_sequence# || '-' || high_sequence# FROM v\$archive_gap;" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'; }
gap_count() { ora_sql "$STANDBY_SID" <<<'SELECT COUNT(*) FROM v$archive_gap;' | num; }
gap_covers() { [ "$(ora_sql "$STANDBY_SID" <<<"SELECT COUNT(*) FROM v\$archive_gap WHERE $SEQ BETWEEN low_sequence# AND high_sequence#;" | num)" -ge 1 ] 2>/dev/null; }
gap_closed() { [ "$(gap_count)" = 0 ] && [ "$(stby_has "$SEQ")" -ge 1 ] 2>/dev/null; }
stby_has() { ora_sql "$STANDBY_SID" <<<"SELECT COUNT(*) FROM v\$archived_log WHERE sequence# = $1 AND resetlogs_change# = (SELECT resetlogs_change# FROM v\$database);" | num; }
# how the standby got the sequence: registrar, creator, fal, applied
stby_row() { ora_sql "$STANDBY_SID" <<<"SELECT registrar || '/' || creator || '/fal ' || fal || '/applied ' || applied FROM v\$archived_log WHERE sequence# = $1 AND resetlogs_change# = (SELECT resetlogs_change# FROM v\$database);" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'; }
dest_state() { ora_sql "$PRIMARY_SID" <<<"SELECT status || '|' || NVL(gap_status, 'NONE') || '|' || error FROM v\$archive_dest_status WHERE dest_id = 2;" | tr -d '\r' | sed 's/^ *//; s/ *$//'; }
# the local archived log of the sequence, and how often a name is an online or standby log member or a datafile
arch_name() { ora_sql "$PRIMARY_SID" <<<"SELECT name FROM v\$archived_log WHERE dest_id = 1 AND sequence# = $1 AND status = 'A' AND deleted = 'NO' AND standby_dest = 'NO' AND resetlogs_change# = (SELECT resetlogs_change# FROM v\$database);" | num; }
name_in_use() { ora_sql "$PRIMARY_SID" <<<"SELECT (SELECT COUNT(*) FROM v\$logfile WHERE member = '$1') + (SELECT COUNT(*) FROM v\$datafile WHERE name = '$1') FROM dual;" | num; }
arch_known() { ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) FROM v\$archived_log WHERE name = '$LOGF' AND deleted = 'NO' AND status = 'A';" | num; }

# name_ok NAME SEQ AREA: an archived log of that sequence inside the recovery area, nothing that needs quoting
name_ok() {
  [[ $2 =~ ^[0-9]+$ && $3 =~ ^/[A-Za-z0-9_/-]+$ ]] || return 1
  [[ $1 == "$3"/*/archivelog/* && $1 =~ ^/[A-Za-z0-9_/-]+\.arc$ && ${1##*/} =~ ^o1_mf_1_${2}_[A-Za-z0-9_]+\.arc$ ]]
}
# HIDE FILE HIDDEN, SHOW FILE HIDDEN: run as oracle on the primary VM; both print "inode size" of the file they leave.
# SHOW is the revert: 0 also when the file is already back; 4 both names exist, 5 neither does.
HIDE='[ -f "$1" ] && [ ! -L "$1" ] && [ ! -e "$2" ] && [ ! -L "$2" ] || exit 3; mv -n -T -- "$1" "$2" || exit 1; [ ! -e "$1" ] && stat -c "%i %s" -- "$2"'
SHOW='if [ -e "$2" ]; then [ ! -e "$1" ] || { echo "both $1 and $2 exist" >&2; exit 4; }; mv -n -T -- "$2" "$1" || exit 1; fi; [ -f "$1" ] || { echo "$1 is missing" >&2; exit 5; }; [ ! -e "$2" ] && stat -c "%i %s" -- "$1"'
on_primary() { rn "$PRIMARY_HOST" runuser -u oracle -- sh -c "$@"; }

# the net, as oracle on the primary VM: the same SHOW, then transport on
NET_SCRIPT='sh -c "$SHOW" _ "$LOGF" "$HIDDEN"; export PATH="$ORACLE_HOME/bin:$PATH"; dgmgrl -silent / "edit database $ORACLE_SID set state='\''TRANSPORT-ON'\''"'
net_state() { rn "$PRIMARY_HOST" systemctl show -p LoadState --value "$NET.timer" "$NET.service" | tr -s '\n' ' ' | sed 's/ *$//'; }
# net_start HIDDEN_NAME: arm the net for the name the log is about to get
net_start() {
  local oh
  oh=$(rn "$PRIMARY_HOST" awk -F: -v s="$PRIMARY_SID" '$1==s {print $2}' /etc/oratab) && [ -n "$oh" ] || return 1
  rn "$PRIMARY_HOST" systemd-run --unit="$NET" --collect --quiet --on-active="$NET_AFTER" --uid=oracle \
    --setenv=ORACLE_SID="$PRIMARY_SID" --setenv=ORACLE_HOME="$oh" --setenv=PATH=/usr/bin:/bin --setenv=SHOW="$SHOW" --setenv=LOGF="$LOGF" --setenv=HIDDEN="$1" \
    bash -c "$NET_SCRIPT"
}
net_stop() {
  rn "$PRIMARY_HOST" systemctl stop "$NET.timer" "$NET.service" >/dev/null 2>&1
  rn "$PRIMARY_HOST" systemctl reset-failed "$NET.timer" "$NET.service" >/dev/null 2>&1
  [ "$(net_state)" = "not-found not-found" ]
}

alert_log_path() { ora_sql "$1" <<<"SELECT value || '/alert_$1.log' FROM v\$diag_info WHERE name = 'Diag Trace';" | num; }
alert_mark() { ora_sh "$1" "wc -l < $(alert_log_path "$1")" </dev/null | num; }
# what the instance says about the gap since the mark (last 12 lines)
alert_lines() { [ -z "$2" ] || ora_sh "$1" "tail -n +$(($2 + 1)) $(alert_log_path "$1") | grep -E 'gap|GAP|FAL\[|ORA-[0-9]+|sequence $SEQ|_1_${SEQ}_|-$SEQ ' | tail -n 12 | cut -c1-220" </dev/null | jq -R . | jq -s -c .; }

transport() { dg "$PRIMARY_SID" "edit database $PRIMARY_SID set state='TRANSPORT-$1'"; }

lab_precondition() {
  local h rc s
  wait_cron_clear || { PRE_ERR=${PRE_ERR:-"a managed backup cron job fires within ${BK_NEAR_BEFORE} minutes before to ${BK_NEAR_AFTER} after now (VM clock) after ${BK_WAIT_CLEAR}s of waiting"}; return 1; }
  wait_until "$SETTLE_TIMEOUT" "only Watchdog active in Alertmanager" am_clean || { PRE_ERR="Alertmanager not clean after the backup window: $(am_active | tr '\n' ' ')"; return 1; }
  base_pre || return 1
  sync_ok || { PRE_ERR="the pair is not SYNCHRONIZED"; return 1; }
  for h in "$PRIMARY_HOST" "$STANDBY_HOST"; do
    rman_running "$h"; rc=$?
    [ "$rc" = 1 ] || { PRE_ERR="an RMAN process (rman or rman-backup.sh) runs on $h (or the host cannot be read: status $rc)"; return 1; }
  done
  [ "$(gap_count)" = 0 ] || { PRE_ERR="V\$ARCHIVE_GAP on $STANDBY_SID is not empty: $(gap_rows)"; return 1; }
  FRA=$(ora_sql "$PRIMARY_SID" <<<'SELECT name FROM v$recovery_file_dest;' | num)
  [[ $FRA =~ ^/[A-Za-z0-9_/-]+$ ]] || { PRE_ERR="cannot read the recovery area of $PRIMARY_SID: '$FRA'"; return 1; }
  s=$(rn "$PRIMARY_HOST" find "$FRA" -name '*.obenhub-gap') || { PRE_ERR="cannot search $FRA on $PRIMARY_HOST"; return 1; }
  [ -z "$s" ] || { PRE_ERR="a renamed log of an earlier run is left on $PRIMARY_HOST: $s (rename it back)"; return 1; }
  s=$(net_state); [ "$s" = "not-found not-found" ] || { PRE_ERR="the unit $NET exists on $PRIMARY_HOST (load states '$s')"; return 1; }
}

inject() {
  local first i s
  MARK_P=$(alert_mark "$PRIMARY_SID"); MARK_S=$(alert_mark "$STANDBY_SID")
  OFF_AT=$(date +%s)
  transport OFF || { FAILS+=("TRANSPORT-OFF failed"); return 1; }
  first=$(current_seq); [[ $first =~ ^[0-9]+$ ]] || { FAILS+=("cannot read the current sequence of $PRIMARY_SID"); return 1; }
  # the log that was current at the stop is partly on the standby already: take the next one, filled wholly after it
  SEQ=$((first + 1))
  for i in 1 2 3 4 5 6 7 8; do
    log_switch || { FAILS+=("log switch $i failed"); return 1; }
    checkpoint || { FAILS+=("checkpoint after log switch $i failed"); return 1; }
    s=$(seq_online "$SEQ")
    [ "$i" -ge 3 ] && [ "$s" = 0 ] && break
  done
  [ "$s" = 0 ] || { FAILS+=("sequence $SEQ is still in an online group after $i switches"); return 1; }
  LOGF=$(arch_name "$SEQ")
  name_ok "$LOGF" "$SEQ" "$FRA" || { FAILS+=("the archived log of sequence $SEQ has an unexpected name: '$LOGF'; nothing renamed"); return 1; }
  [ "$(name_in_use "$LOGF")" = 0 ] || { FAILS+=("$LOGF is a log member or a datafile: nothing renamed"); return 1; }
  [ "$(stby_has "$SEQ")" = 0 ] || { FAILS+=("$STANDBY_SID already has sequence $SEQ ($(stby_row "$SEQ")): nothing renamed"); return 1; }
  FSTAT=$(rn "$PRIMARY_HOST" stat -c '%i %s' "$LOGF") && [[ $FSTAT =~ ^[0-9]+\ [0-9]+$ ]] || { FAILS+=("cannot read inode and size of $LOGF: nothing renamed"); return 1; }
  NET_TRIED=1
  net_start "$LOGF.obenhub-gap" || { FAILS+=("systemd-run of the net timer $NET failed: nothing renamed"); return 1; }
  # from here on the revert has a file to look for
  HIDDEN="$LOGF.obenhub-gap"
  HID_AT=$(date +%s)
  s=$(on_primary "$HIDE" _ "$LOGF" "$HIDDEN") || { FAILS+=("renaming $LOGF failed"); return 1; }
  [ "$s" = "$FSTAT" ] || { FAILS+=("the renamed file is not the one read before ('$s' / '$FSTAT')"); return 1; }
  transport ON || { FAILS+=("TRANSPORT-ON failed"); return 1; }
  ON_AT=$(date +%s)
  log "sequences $first to $((first + i)): $SEQ renamed ($LOGF), transport off for $((ON_AT - OFF_AT)) s"
  if ! wait_until "$GAP_WAIT" "V\$ARCHIVE_GAP on $STANDBY_SID covers sequence $SEQ" gap_covers; then
    FAILS+=("no gap for sequence $SEQ in V\$ARCHIVE_GAP ${GAP_WAIT}s after TRANSPORT-ON (rows: '$(gap_rows)'; the standby's rows for the sequence: '$(stby_row "$SEQ")'; destination 2: $(dest_state))")
    return 1
  fi
  GAP_AT=$(date +%s); GAP_ROW=$(gap_rows)
  log "V\$ARCHIVE_GAP on $STANDBY_SID: $GAP_ROW, $((GAP_AT - ON_AT)) s after TRANSPORT-ON; destination 2 of $PRIMARY_SID: $(dest_state)"
}

after_detect() { DEST_GAP=$(dest_state); log "destination 2 of $PRIMARY_SID: $DEST_GAP; gap $(gap_rows)"; }

revert() {
  local rc=0 s=""
  [ -n "$OFF_AT" ] || return 0
  REVERT_AT=$(date +%s)
  if [ -n "$HIDDEN" ]; then
    s=$(retry on_primary "$SHOW" _ "$LOGF" "$HIDDEN") || { FAILS+=("the log could not be renamed back: on $PRIMARY_HOST, as oracle: mv -n $HIDDEN $LOGF"); rc=1; }
    [ "$s" = "$FSTAT" ] || { FAILS+=("$LOGF is not the file it was (inode and size '$s', before '$FSTAT')"); rc=1; }
    BACK_AT=$(date +%s)
    if [ "$rc" = 0 ] && [ "$(arch_known)" = 0 ]; then
      log "$PRIMARY_SID has no record of $LOGF any more: catalog it"
      ora_sh "$PRIMARY_SID" "rman target / <<< \"catalog archivelog '$LOGF';\"" </dev/null >/dev/null || { FAILS+=("RMAN catalog of $LOGF failed"); rc=1; }
    fi
  fi
  retry transport ON || { FAILS+=("TRANSPORT-ON failed three times: $PRIMARY_SID may be left in TRANSPORT-OFF"); rc=1; }
  if [ -n "$GAP_AT" ]; then
    if wait_until "$GAP_SELF" "gap closed without help" gap_closed; then
      CLOSED_BY=itself
    else
      CLOSED_BY="transport off and on"
      log "gap still open ($(gap_rows)): transport off and on"
      retry transport OFF; retry transport ON || { FAILS+=("TRANSPORT-ON failed three times: $PRIMARY_SID may be left in TRANSPORT-OFF"); rc=1; }
      wait_until 300 "gap closed" gap_closed || { FAILS+=("gap still open on $STANDBY_SID: $(gap_rows)"); CLOSED_BY=""; rc=1; }
    fi
    [ -z "$CLOSED_BY" ] || { CLOSED_AT=$(date +%s); log "gap closed by ${CLOSED_BY} $((CLOSED_AT - REVERT_AT)) s after the revert began"; }
  fi
  wait_until 900 "pair healthy, protection level restored, fast-start failover SYNCHRONIZED" restored || { FAILS+=("pair not healthy and SYNCHRONIZED 900 s after the revert"); rc=1; }
  checkpoint_redo
  if [ -n "$NET_TRIED" ]; then
    if [ "$rc" = 0 ]; then retry net_stop || { FAILS+=("stopping the net timer $NET on $PRIMARY_HOST failed three times"); rc=1; }
    else FAILS+=("the net timer $NET on $PRIMARY_HOST is left armed (it renames the log back and sets TRANSPORT-ON)"); fi
  fi
  return "$rc"
}

extra_checks() {
  local seen lp ls
  [ -n "$OFF_AT" ] || return 0
  seen=$(alert_log "$T_START" "$T_END") || seen=null
  lp=$(alert_lines "$PRIMARY_SID" "$MARK_P") || lp=null
  ls=$(alert_lines "$STANDBY_SID" "$MARK_S") || ls=null
  EXTRA_JSON=$(jq -n -c --argjson off "$OFF_AT" --arg on "$ON_AT" --arg hid "$HID_AT" --arg gap "$GAP_AT" --arg rv "$REVERT_AT" --arg back "$BACK_AT" --arg closed "$CLOSED_AT" \
    --arg seq "$SEQ" --arg row "$GAP_ROW" --arg dest "$DEST_GAP" --arg by "$CLOSED_BY" --arg how "$(stby_row "$SEQ")" --arg file "${LOGF##*/}" \
    --argjson seen "${seen:-null}" --argjson lp "${lp:-null}" --argjson ls "${ls:-null}" \
    'def since(b): if . == "" or b == "" then null else tonumber - (b | tonumber) end;
     {transport_off_epoch: $off, transport_off_s: ($on | since($off | tostring)), sequence: ($seq | tonumber? // null), archived_log: $file, renamed_s: ($back | since($hid)),
      archive_gap: $row, gap_after_transport_on_s: ($gap | since($on)), destination_2: $dest,
      gap_closed_after_revert_s: ($closed | since($rv)), gap_closed_by: $by, standby_row_after: $how,
      alerts_seen: $seen, alert_log_primary: $lp, alert_log_standby: $ls}')
  log "extra: $EXTRA_JSON"
}
run_scenario redo-gap
