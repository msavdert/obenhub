#!/usr/bin/env bash
# Scenario fsfo-failover: the CDB19 primary on ora-au-lab is aborted (SHUTDOWN ABORT as sysdba, no clean shutdown). The pair has fast-start failover in zero-data-loss mode (MaxAvailability, threshold 30 s, Shutdown Primary TRUE, Auto-reinstate TRUE, observer on ora-dg-obs, active target cdb19_stby), so the observer is expected to fail over to CDB19_STBY about 30 s after the abort; the scenario waits for CDB19_STBY to report PRIMARY and records when. This is the one scenario that changes the roles of the pair: the revert (lab/oracle/scripts/restore-roles.sh, sourced here, also runnable by hand) brings it back.
# Expectation, derived from packs/oracledb-dg/rules.yml: the sql_query receivers read the role on every collection (15 s), so CDB19_STBY reports oracledb.database.primary 1 after 0 within the last 3 minutes and OraclePrimaryChanged (no hold, cluster level, so the instance part of the key is empty) fires for the cluster cdb19 once the promotion is collected. It covers both promotions: it fires at the failover and resolves 3 minutes later, mid-revert, and fires again when the switchback promotes CDB19 (the reinstated CDB19 reported 0 as a standby, then 1) unless the first one is still active. The reinstate itself (CDB19 mounted, still role PRIMARY, then a standby: 1 then 0) is a demotion and does not fire it; the rule's first version did (three firings in suite oracle-20261118T202631Z-37e22f2); so the record's seconds_to_resolve (from the revert to the first resolved notification after the alert's last firing since detection, lib-core.sh resolution_record) may be the end of the second firing, not of the first, and extra.oracle_primary_changed_notifications lists every notification.
# ALLOW, known consequences of a failed-over pair (not waited for; the run records which were delivered, extra.alerts_seen): OracleProtectionDegraded and OracleFastStartFailoverNotSynchronized for CDB19_STBY (a new primary with no synchronised standby until CDB19 is reinstated; holds 1 m and 2 m), and the same two rules for CDB19 after the switchback until the standby is synchronised again (OracleProtectionDegraded for CDB19 fired once in the fourth trial of 2026-11-15; OracleFastStartFailoverNotSynchronized for CDB19 is allowed because it has the same cause, it was not seen); OracleRedoGap for CDB19_STBY (the new primary's archive destination 2 to the reinstated CDB19 reads RESOLVABLE GAP until CDB19 has fetched the redo it missed while it was down). The CDB19 entries and OracleRedoGap come from failing runs only (trials 1, 3 and 4 of 2026-11-15 failed on these alerts before they were listed, trial 1 also on OracleMultiplePrimaries, which is now gated; the failed rows stay in runs.jsonl); the final trial's row is the evidence. OracleFastStartFailoverObserverMissing for CDB19 (allowed only after a reinstate by command or an archived log restore, decided in revert; the mounted old primary still reports role PRIMARY with fast-start failover enabled and no observer; it fires when the reinstate takes longer than its 2 m hold, as in the runs of 2026-11-16 where flashback needed archived logs restored by restore-roles.sh). OracleBackupStale is no longer in this list: it is per cluster and reads the newest backup of any database of the pair (packs/oracledb-backup/rules.yml), so the promoted CDB19_STBY, whose own controlfile does not know the backups of CDB19, does not raise it (it was delivered for CDB19_STBY in suite oracle-20261116T173608Z-8b89246 and in later runs while the rule read the new primary's own history; fsfo-failover passed without it in the trial of 2026-12-18 04:20 UTC, from a worktree, no suite yet, against the first per-cluster version of the rule: 28 h window, no reporting gate, OracleBackupMissing still per database, which was pending but not firing then; the final rules were trialled in planned-switchover only). OracleBackupFailed for CDB19_STBY, from the same cause (the new primary's own history): when the newest job in its own history failed, it reports that job once promoted (delivered in suite oracle-20261122T125816Z-4f6f8a9: its archived log job of 2026-11-21 04:45 UTC failed with ORA-16456 because a switchover started while it ran, during the live test of the oracledbreceiver role refresh). Not allowed, so each fails the run if delivered: OracleMultiplePrimaries and OracleNoPrimary (both read role PRIMARY together with oracledb.database.open 1, so the mounted old primary that reports role PRIMARY until the observer has reinstated it does not count; the role-only rule fired for it in the trials before the gate), OracleTargetAbsent for CDB19 (the heartbeat of the aborted instance is absent from the abort until the startup mount, extra.heartbeat_cdb19_abort_to_mount; the rule needs 2 minutes of absence plus a 1 minute hold, so it stays quiet as long as the mount comes early enough: the revert mounts at detection + the 30 s hold + about 15 s (about 150 s after the abort in the trials), which leaves a margin of about 30 s against the roughly 180 s the rule needs, so a detection slower than about 130 s would make the run fail on OracleTargetAbsent; assumption), the standby rules for CDB19 after its reinstatement and the lag rules. OracleInstanceRestarted for CDB19 and CDB19_STBY (added with ADR 0010 group 1: CDB19 is started after the abort, and the broker restarts instances in a switchover; not yet seen in a run, assumption). OracleDatafileNeedsRecovery and OracleDataFailureOpen for CDB19_STBY (ADR 0010 group 3: once promoted and open it is a primary for those queries; it may list the three PDB$SEED datafiles in V$RECOVER_FILE and the 14 old OPEN failures of 2026-11-30 as it did as a standby, the failures only if they are newer than its instance start; nothing of this was observed on a promoted database, so both are allowed as a precaution, assumption, and the evidence run shows whether they fire).
# Guard (refuse to start, nothing injected): the shared pre-flight (pair healthy, Alertmanager clean, receivers flowing); CDB19 PRIMARY open read write and CDB19_STBY PHYSICAL STANDBY; the primary's protection level equals its mode with status SYNCHRONIZED; the broker shows Protection Mode MaxAvailability, Fast-Start Failover Enabled in Zero Data Loss Mode, Threshold 30 seconds, Active Target cdb19_stby, Shutdown Primary TRUE and Auto-reinstate TRUE (all asserted, recorded in extra); flashback is on for CDB19 (reinstatement needs it); no rman-backup.sh process on either VM (an unreadable VM refuses too); no managed backup cron job (lab/oracle/scenarios/lib-backup.sh, same schedule on both VMs, the standby's lines would run a backup on a promoted CDB19_STBY) fires from RUN_WINDOW minutes before to BK_NEAR_AFTER minutes after now: like backup-stale the scenario waits for that window to pass instead of failing a whole suite, at most (RUN_WINDOW + BK_NEAR_AFTER + 1) minutes, which covers the whole window, and refuses after that; the safety net unit is not already present. The next due time is recorded.
# Revert (restore_roles in lab/oracle/scripts/restore-roles.sh, from the shared exit trap, so also after a failed inject or Ctrl-C): startup mount of CDB19, wait for the observer to reinstate it as a physical standby and run "reinstate database cdb19" from the new primary when that did not happen within 180 s, "switchover to cdb19" from CDB19_STBY (retried until the broker accepts it), enable fast-start failover again if it is disabled (verified, retried for up to 300 s, the run fails if it stays disabled), then wait until the pair is healthy again (broker SUCCESS, fast-start failover enabled, observer present, apply running, lag at most 10 s), the protection level equals the mode with status SYNCHRONIZED and the active target is cdb19_stby. Every step's epoch is recorded in extra.
# Safety net outside this shell (SIGKILL, out-of-memory kill or a lost session skip the exit trap and would leave CDB19 down and the roles swapped): before the abort the scenario arms a transient user timer, systemd-run --user --unit=obenhub-fsfo-restore --on-active=NET_DELAY, that runs lab/oracle/scripts/restore-roles.sh from the box's user systemd (which takes the lab lock like any run, so it cannot start in the middle of a suite of this lab), and stops obenhub-fsfo-restore.timer after a revert that returned 0; a revert that failed leaves it armed. extra.safety_net says whether it was armed and cancelled. Limits: it needs the user systemd manager of this box (Linger=yes for the invoking user is recorded in extra, not changed here) and it does not survive a reboot of the box, which drops the transient timer; a run that is still holding the lock at the deadline makes the net refuse (exit 3) and do nothing.
# Role evidence (the known gap of the oracledbreceiver, record lab/oracle/results/role-staleness-2026-11-13/README.md): extra.role_after_failover and extra.role_after_switchback hold what the sql_query pack (oracledb.database.primary with its role label, read again on every collection) and the oracledb receiver (oracle.db.role and oracle.db.open_mode on its series of CDB19, read once at the Collector's start) report, and the age of the receiver's newest sample. The Collectors are not restarted during the fault. After the switchback the receiver's labels are compared with v$database of CDB19; when they differ, or the receiver emits nothing for 3 minutes, the Collector on ora-dg-obs is restarted (systemctl restart otelcol-contrib, which is what lab/oracle/scripts/collector.sh does on a change) and extra.collector_restarted says so, so that the lab is left as it started.
# Receivers that follow the primary (ADR 0008 amendment of 2026-12-20, role service OBENHUB_PRIMARY, deploy/oracle/primary-service.sql): sql_query/primary_account (15 s), primary_slow (5 min) and primary_backup (60 s) connect to the service, so after the failover they must report the new primary on their next collection with no Collector restart. One series of each, picked because a healthy primary always has it (oracledb.user.open, oracledb.instance.version, oracledb.backup.age: the recovery area is not used, it is read by the pinned per-host receivers and carries a server.address; backup.age needs the database's own RMAN history, which the lab's CDB19_STBY has, assumption for a database that never ran a job), selected with an empty server.address (the pipeline of these receivers knows no host, so it sets none), must have a sample with service.instance.id CDB19_STBY within its interval plus 60 s of the moment CDB19_STBY was seen open (3 collections are lost to ORA-12514 while the new primary is not open, so the bound counts from the open, not from the abort), and the same series of CDB19 within the same bound of the latest switchover command (RR_SWITCH_LAST_AT) after the switchback. The failover half is read from restore_roles at its rr_before_switchover hook, before the roles are moved back and before any Collector restart; the switchback half after restore_roles returned, before roles_settled and its restart logic. The times are in extra.follow_primary. Primary-only series that move from CDB19 to CDB19_STBY while it is the primary are evaluated by the rules like any other primary series (the backup rules aggregate by obenhub.cluster.name, so the move of the backup series does not make OracleBackupMissing fire for the promoted database; none of the rules keys a primary-only series to CDB19 by name); any alert they raise is unexpected unless ALLOW lists it.
# shellcheck disable=SC1091,SC2034,SC2016
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-backup.sh"
. "$(dirname "${BASH_SOURCE[0]}")/../scripts/restore-roles.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-roles.sh"

EXPECT=("OraclePrimaryChanged:")
ALLOW=("OracleBackupFailed:$STANDBY_SID" "OracleProtectionDegraded:$STANDBY_SID" "OracleProtectionDegraded:$PRIMARY_SID" "OracleFastStartFailoverNotSynchronized:$STANDBY_SID" "OracleFastStartFailoverNotSynchronized:$PRIMARY_SID" "OracleRedoGap:$STANDBY_SID" "OracleInstanceRestarted:$PRIMARY_SID" "OracleInstanceRestarted:$STANDBY_SID" "OracleDatafileNeedsRecovery:$STANDBY_SID" "OracleDataFailureOpen:$STANDBY_SID")
DETECT_TIMEOUT=360
DETECT_DEADLINE=360
HOLD_AFTER_DETECT=30
FAILOVER_WAIT=180
# OracleInstanceRestarted lasts 300 s after the last instance restart of the
# revert, plus collection and resolve delay: the default 300 s settle is too short
SETTLE_TIMEOUT=600
# longest run assumed when looking for a backup cron job near the run (minutes); the trial's own duration is in the record
RUN_WINDOW=25
BK_NEAR_BEFORE=$RUN_WINDOW
# wait for the whole window to pass (lib-backup.sh waits 25 minutes, less than the 40 minutes of the window)
BK_WAIT_CLEAR=$(((BK_NEAR_BEFORE + BK_NEAR_AFTER + 1) * 60))

# the receivers that follow the primary: NAME|METRIC|INTERVAL_S, one series each (see the header). The bound of a first
# sample is INTERVAL_S + FOLLOW_MARGIN from CDB19_STBY seen open after the failover, and + FOLLOW_SWITCH_S more from the
# switchover command after the switchback (the broker's switchover itself takes about 40 s; assumption for the margin)
FOLLOW_SERIES=("account|oracledb.user.open|15" "slow|oracledb.instance.version|300" "backup|oracledb.backup.age|60")
FOLLOW_MARGIN=60
FOLLOW_SWITCH_S=90
# longest wait of either half: the slowest interval, both margins and a poll step
FOLLOW_WAIT_MAX=$((300 + FOLLOW_MARGIN + FOLLOW_SWITCH_S + 10))
FOLLOW_FAILOVER=null FOLLOW_SWITCHBACK=null
ABORT_AT="" ABORT_DONE_AT="" FAILOVER_AT="" FAILOVER_OPEN_AT="" SWITCHED_BACK_AT=""
ROLE_FAILOVER=null OBS_LINES=null
# safety net (lib-roles.sh). NET_DELAY must exceed the longest the scenario can hold the lab lock, or the net would fire
# in the middle of the run, find the lock taken, exit 3 and never retry: the round in flight at the restore deadline,
# failover wait, detection deadline, hold, restore_roles bound, the waits after it, resolve, settle and 300 s margin;
# it comes to 7670 s, about 128 minutes
NET_UNIT=obenhub-fsfo-restore
NET_DELAY=$((RR_OVERRUN + FAILOVER_WAIT + DETECT_DEADLINE + HOLD_AFTER_DETECT + RESTORE_TIMEOUT + 2 * FOLLOW_WAIT_MAX + ROLES_SETTLED_MAX + RESOLVE_TIMEOUT + SETTLE_TIMEOUT + 300))

lab_precondition() { roles_preflight; }

inject() {
  local r t0
  arm_net || { FAILS+=("safety net not armed: $NET_NOTE"); return 1; }
  ABORT_AT=$(date +%s)
  ora_sql "$PRIMARY_SID" <<<'shutdown abort' >/dev/null || { FAILS+=("shutdown abort on $PRIMARY_SID failed"); return 1; }
  ABORT_DONE_AT=$(date +%s)
  log "$PRIMARY_SID aborted in $((ABORT_DONE_AT - ABORT_AT)) s; waiting for the failover (at most ${FAILOVER_WAIT}s)"
  t0=$ABORT_AT
  while [ $(($(date +%s) - t0)) -lt "$FAILOVER_WAIT" ]; do
    r=$(ora_sql "$STANDBY_SID" <<<"SELECT database_role || '|' || open_mode FROM v\$database;" 2>/dev/null) || r=""
    case $r in
      'PRIMARY|MOUNTED') [ -n "$FAILOVER_AT" ] || FAILOVER_AT=$(date +%s) ;;
      'PRIMARY|READ WRITE') [ -n "$FAILOVER_AT" ] || FAILOVER_AT=$(date +%s); FAILOVER_OPEN_AT=$(date +%s); break ;;
    esac
    sleep 2
  done
  [ -n "$FAILOVER_OPEN_AT" ] || { FAILS+=("$STANDBY_SID is not PRIMARY and open ${FAILOVER_WAIT}s after the abort (last read: '${r:-none}')"); return 1; }
  log "$STANDBY_SID PRIMARY: role at +$((FAILOVER_AT - ABORT_AT)) s, open at +$((FAILOVER_OPEN_AT - ABORT_AT)) s"
}

# follow_first METRIC DB SINCE: epoch of the first sample at or after SINCE of the series of DB that has no server.address (the
# receivers that follow the primary set none), empty when there is none yet
follow_first() {
  curl -fsS "$VM/api/v1/export" --data-urlencode "match[]=$1{service.instance.id=\"$2\",server.address=\"\"}" --data-urlencode "start=$3" --data-urlencode "end=$(date +%s)" \
    | jq -s -r --argjson a "$3" '[.[].timestamps[] | . / 1000 | select(. >= $a)] | (min // empty) | floor'
}
# follow_check LABEL DB SINCE FROM EXTRA_BOUND: wait until each series of FOLLOW_SERIES has a sample of DB at or after SINCE
# (at most until FROM + the longest bound + 10 s; data already in VictoriaMetrics counts at once), then fail the run for every
# one that has none or whose first sample is later than FROM + interval + FOLLOW_MARGIN + EXTRA_BOUND. Sets FOLLOW_RESULT
# (JSON: per receiver the first sample's epoch, its distance from FROM and the bound) and adds to FAILS.
follow_check() {
  local label=$1 db=$2 since=$3 from=$4 extra=$5 deadline e name metric iv t d b hint missing rows=""
  deadline=$((from + 300 + FOLLOW_MARGIN + extra + 10))
  while :; do
    missing=0
    for e in "${FOLLOW_SERIES[@]}"; do
      IFS='|' read -r name metric iv <<<"$e"
      [ -n "$(follow_first "$metric" "$db" "$since")" ] || missing=1
    done
    [ "$missing" = 0 ] && break
    [ "$(date +%s)" -lt "$deadline" ] || break
    sleep 5
  done
  for e in "${FOLLOW_SERIES[@]}"; do
    IFS='|' read -r name metric iv <<<"$e"
    t=$(follow_first "$metric" "$db" "$since") || t=""
    b=$((iv + FOLLOW_MARGIN + extra))
    if [ -z "$t" ]; then
      d=null hint=""
      [ "$metric" != oracledb.backup.age ] || hint=", or $db has no RMAN job history of its own (the metric needs one; check V\$RMAN_BACKUP_JOB_DETAILS on $db)"
      FAILS+=("$label: no $metric sample of $db (receiver $name, no server.address) within $b s of the reference time and none by the end of the wait: the receiver did not follow the primary${hint}")
    else
      d=$((t - from))
      [ "$d" -le "$b" ] || FAILS+=("$label: first $metric sample of $db (receiver $name) came $d s after the reference time, bound $b s")
    fi
    rows="$rows$name	${t:-}	$d	$b	$metric
"
  done
  FOLLOW_RESULT=$(printf '%s' "$rows" | jq -R -s -c --arg db "$db" 'split("\n") | map(select(length > 0) | split("\t") | {(.[0]): {metric: .[4], sample_epoch: (.[1] | tonumber? // null), seconds_from_reference: (.[2] | tonumber? // null), bound_s: (.[3] | tonumber)}}) | add | . + {database: $db}')
  log "$label: $FOLLOW_RESULT"
}
# restore_roles calls this once, while CDB19_STBY is still the primary and before the roles move back (restore-roles.sh): the
# receivers that follow the primary must already report CDB19_STBY, with no Collector restart so far
rr_before_switchover() {
  if [ -z "$FAILOVER_OPEN_AT" ]; then
    # a partial failover (the inject failed): the run already fails, there is no reference time
    FOLLOW_FAILOVER='{"skipped":"CDB19_STBY was not seen open after the abort; no reference time"}'
    log "follow-primary after the failover: skipped, no reference time"
    return 0
  fi
  follow_check "follow-primary after the failover" "$STANDBY_SID" "${FAILOVER_AT:-$ABORT_AT}" "$FAILOVER_OPEN_AT" 0
  FOLLOW_FAILOVER=$FOLLOW_RESULT
}

after_detect() {
  ROLE_FAILOVER=$(role_view) || ROLE_FAILOVER=null
  log "role view after the failover: $ROLE_FAILOVER"
}

revert() {
  local rc=0
  # nothing was aborted (the inject failed before): nothing to restore
  [ -n "$ABORT_AT" ] || { cancel_net; return 0; }
  restore_roles
  rc=$?
  SWITCHED_BACK_AT=$RR_RESTORED_AT
  # the mounted old primary reports role PRIMARY with fast-start failover enabled and no observer until it is
  # reinstated; the rule (2 m hold) fires only when the observer did not do that quickly. Allowed only when
  # restore_roles had to reinstate by command or restore archived logs; after an automatic reinstate it stays unexpected.
  if [ "$RR_REINSTATE_MANUAL" = yes ] || [ "${RR_ARCH_RESTORE_ROUNDS:-0}" -gt 0 ]; then ALLOW+=("OracleFastStartFailoverObserverMissing:$PRIMARY_SID"); fi
  if [ "$rc" -ne 0 ]; then
    FAILS+=("restore_roles: ${RR_LAST_ERR:-failed} (status $rc); run lab/oracle/scripts/restore-roles.sh")
    return 1
  fi
  # the receivers that follow the primary report CDB19 again, read before roles_settled can restart the Collector
  if [ -n "$RR_SWITCH_LAST_AT" ]; then
    # reference: the latest switchover command (the one that took effect), samples counted from the first
    follow_check "follow-primary after the switchback" "$PRIMARY_SID" "$RR_SWITCH_CMD_AT" "$RR_SWITCH_LAST_AT" "$FOLLOW_SWITCH_S"
    FOLLOW_SWITCHBACK=$FOLLOW_RESULT
  else
    FAILS+=("follow-primary after the switchback: no switchover command was issued by restore_roles")
  fi
  roles_settled || rc=1
  # the observer's own account of the failover and the reinstatement (root on the observer VM reads the log)
  OBS_LINES=$(rn "$OBSERVER_HOST" grep -E -i 'failover|reinstat|fsfo|lost|connected' /u01/app/oracle/dg/cdb19/observer.log 2>/dev/null | tail -n 14 | cut -c1-220 | jq -R . | jq -s -c .) || OBS_LINES=null
  if [ "$rc" = 0 ]; then
    cancel_net || { FAILS+=("safety net not cancelled: $NET_NOTE"); rc=1; }
  else
    log "revert failed: the safety net $NET_UNIT stays armed (restore-roles.sh at +${NET_DELAY}s)"
  fi
  return "$rc"
}

extra_checks() {
  local a=$ABORT_AT b=${RR_MOUNT_AT:-$ABORT_AT} seen hbp hbs notes err base
  [ -n "$a" ] || return 0
  hbp=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hbp=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "${HEALTHY_AT:-$b}" 15) || hbs=null
  seen=$(window_alerts "$T_START" "$T_END" | jq -R -s -c 'split("\n") | map(select(length > 0) | split("\t") | {alertname: .[0], instance: .[1], status: .[2], count: (.[3] | tonumber)})') || seen=null
  notes=$(vl "_time:>$T_START status:* commonLabels.alertname:=OraclePrimaryChanged | sort by (_time) | fields _time, status" | jq -c '[._time, .status]' | jq -s -c .) || notes=null
  err=$(collector_errors "$a" "${HEALTHY_AT:-$(date +%s)}") || err=null
  base=$(jq -n -c --argjson a "${a:-null}" --arg fover "${FAILOVER_AT:-}" --arg fopen "${FAILOVER_OPEN_AT:-}" --arg ret "${ABORT_DONE_AT:-}" \
    --arg mount "${RR_MOUNT_AT:-}" --arg rseen "${RR_REINSTATE_SEEN_AT:-}" --arg rcmd "${RR_REINSTATE_CMD_AT:-}" --arg sby "${RR_STANDBY_AT:-}" \
    --arg sw "${RR_SWITCH_CMD_AT:-}" --arg swlast "${RR_SWITCH_LAST_AT:-}" --arg hook "${RR_HOOK_SECONDS:-}" --arg back "${SWITCHED_BACK_AT:-}" --arg ok "${HEALTHY_AT:-}" --arg vok "${VIEW_OK_AT:-}" \
    'def n: if . == "" then null else tonumber end;
     {abort_epoch: $a, abort_returned_epoch: ($ret | n), failover_role_epoch: ($fover | n), failover_open_epoch: ($fopen | n),
      abort_to_failover_s: (if $fover == "" then null else ($fover | tonumber) - $a end),
      abort_to_open_s: (if $fopen == "" then null else ($fopen | tonumber) - $a end),
      mount_epoch: ($mount | n), reinstate_seen_epoch: ($rseen | n), reinstate_command_epoch: ($rcmd | n), cdb19_standby_seen_epoch: ($sby | n),
      switchover_command_epoch: ($sw | n), switchover_last_command_epoch: ($swlast | n), restore_hook_seconds: ($hook | n), roles_restored_epoch: ($back | n), healthy_epoch: ($ok | n), sql_query_view_restored_epoch: ($vok | n)}')
  EXTRA_JSON=$(jq -n -c --argjson base "$base" --argjson hbp "${hbp:-null}" --argjson hbs "${hbs:-null}" --argjson seen "${seen:-null}" --argjson notes "${notes:-null}" \
    --argjson err "${err:-null}" --argjson rf "${ROLE_FAILOVER:-null}" --argjson rs "${ROLE_SWITCHBACK:-null}" --argjson rr "${ROLE_RESTART:-null}" --argjson obs "${OBS_LINES:-null}" \
    --arg fsfo "$FSFO_BEFORE" --arg sb "$STATE_BEFORE" --arg sa "$STATE_AFTER" --arg cron "$CRON_NEXT" \
    --argjson armed "$NET_ARMED" --argjson cancelled "$NET_CANCELLED" --arg narmed "$NET_ARMED_AT" --arg nnote "$NET_NOTE" --arg linger "$LINGER" --argjson ndelay "$NET_DELAY" \
    --argjson ff "${FOLLOW_FAILOVER:-null}" --argjson fs "${FOLLOW_SWITCHBACK:-null}" --argjson restarted "$COLLECTOR_RESTARTED" --arg reason "$COLLECTOR_RESTART_REASON" --arg manual "$RR_REINSTATE_MANUAL" --argjson arounds "${RR_ARCH_RESTORE_ROUNDS:-0}" --argjson afailed "${RR_ARCH_RESTORE_FAILED:-0}" --arg aseqs "${RR_ARCH_RESTORE_SEQS:-}" \
    '$base + {reinstated_by_command: ($manual == "yes"), archivelog_restore_rounds: $arounds, archivelog_restore_failed: $afailed, archivelog_restore_from: ($aseqs | split(" ") | map(select(length > 0))), fsfo_settings_before: $fsfo, instance_states_before: $sb, instance_states_after: $sa,
      next_backup_cron_in_min_at_start: ($cron | tonumber? // null),
      heartbeat_cdb19_abort_to_mount: $hbp, heartbeat_cdb19_stby_abort_to_healthy: $hbs,
      alerts_seen: $seen, oracle_primary_changed_notifications: $notes, collector_log: $err,
      follow_primary: {after_failover: $ff, after_switchback: $fs}, role_after_failover: $rf, role_after_switchback: $rs, collector_restarted: $restarted, collector_restart_reason: $reason, role_after_collector_restart: $rr,
      observer_log_tail: $obs,
      safety_net: {unit: "obenhub-fsfo-restore", delay_s: $ndelay, armed: $armed, armed_epoch: ($narmed | tonumber? // null), cancelled: $cancelled, note: $nnote, linger: $linger}}')
  log "extra: $EXTRA_JSON"
}
run_scenario fsfo-failover
