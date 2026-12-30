#!/usr/bin/env bash
# Scenario filesystem-full: the root filesystem of the leader, which holds PostgreSQL's data directory, WAL and server log and etcd's data directory, has no block left for anyone but root, until Patroni hands the cluster to another node (at most DECIDE_SECONDS), while the client writer and the lab's load run.
# The fault: a transient systemd unit on the leader (obenhub-fsfull, as root) allocates the Avail of df in one file, FILL, and then every 0.5 s whatever became available again (PostgreSQL recycles WAL, journald drops old journal files), up to TOPUP_MAX more. Sized from Avail, it leaves the blocks ext4 reserves for root (about 1.3 GB here) alone, so sshd, journald and the revert keep working; inject refuses when the filesystem is not ext4, when that reserve is under MIN_RESERVE, or when the data directory is on another filesystem, and the unit stops growing the file when less than MIN_RESERVE is free for root. The unit removes the file when it ends (ExecStopPost) and ends by itself after RuntimeMaxSec (longer than DECIDE_SECONDS plus DETECT_TIMEOUT), so a run that dies without its trap does not leave the disk full. FILL is the path filesystem-filling.sh uses and clears; both scenarios remove it on every node at inject start.
# Two courses were seen in five trials on 2026-12-17 (PostgreSQL 18, Patroni 4.1.5, the same load). In all of them statements that extend a table fail at once (SQLSTATE 53100) and PostgreSQL crashes within about a minute; the log line with the reason was lost. PostgreSQL's log is on the full filesystem, so lines of the fault can be missing from it. Which course follows is not under the scenario's control, probably it depends on whether a few blocks are free when PostgreSQL recovers (assumption):
# - Key kept with PostgreSQL down (two trials; course labels below: full-1 ended before a decision, full-5 handed-over with KEPT_MAX 306 s): PostgreSQL does not come back while Patroni keeps the leader key ("PostgreSQL is still starting up, N seconds until timeout") for primary_start_timeout, 300 s by default, and hands over only then (patroni/ha.py of 4.1.5, "Demoting self because primary startup is taking too long"). In the first trial the recovery succeeded and connections were taken again, until the checkpointer PANICked on pg_logical/replorigin_checkpoint.tmp, and then in every end-of-recovery checkpoint (that run ended the fault after 183 s without writes); in the second the victim was listed as starting for 306 s, then another node led, 396 s after the fault.
# - Key removed at once (three trials, another leader 35 to 68 s after the fault): the recovery fails on the full filesystem, the restart cannot write postmaster.pid, and Patroni removes the leader key at once.
# DECIDE_SECONDS covers the first one: a crash loop starts at the latest with the next checkpoint (checkpoint_timeout 300 s) and lasts primary_start_timeout.
# The course follows the outcome of the wait first: handed-over when another node leads (outcome failover); otherwise (outcome same-leader, DECIDE_SECONDS without a handover) leader-kept when the victim was listed by patronictl list as Leader with a State other than running for KEPT_SECONDS in a row (KEPT_MAX, consecutive answered polls; a poll without an answer starts the count again), else leader-kept-flapping. KEPT_SECONDS (120) is PatroniPrimaryNotRunning's hold (60 s) plus room for the 15 s scrape, the 15 s evaluation and the 5 s poll.
# Writer: lib.sh (as leader-killed.sh); client_writes is the F9 accounting. Same leader at the end and no other node ever writable: its commits were fsynced locally, so a missing acknowledged row FAILS the run. Another leader: replication is asynchronous, missing rows are recorded only.
# Asserted besides the alerts: a client write failed during the fault (otherwise the fault did not reach PostgreSQL); never two writable nodes; no other node reboots; after the file is gone the cluster is healthy and client writes are acknowledged again within 600 s without any other action. If not, the run fails and revert starts the units that are not active.
# Recorded in extra: the outcome and the changes of the member states during the fault, state of the node before the fault, at the revert and after it, boot ids, poller summary, PostgreSQL's log lines of the fault (from the node's log file, which is on the full filesystem, so lines are missing from it; and how many of them VictoriaLogs has), Patroni's messages, how long Patroni reported the victim as primary while its PostgreSQL was not running, how long the node's host metrics were missing.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

FILL=/var/tmp/obenhub-fill
PROBE=/var/tmp/obenhub-fsprobe
UNIT=obenhub-fsfull
MIN_RESERVE=$((512 * 1024 * 1024))
TOPUP_MAX=$((3 * 1024 * 1024 * 1024))
DECIDE_SECONDS=900
KEPT_SECONDS=120
DATA_DIR=/var/lib/postgresql
UNITS=(patroni etcd otelcol-contrib obenhub-load)
WTABLE=obenhub_fault.filesystem_full_writes

# EXPECT is set in inject() from what Patroni does (trials full-1 to full-5 of 2026-12-17, alerts read from vmalert's ALERTS series):
# - always HostFilesystemSpaceLow:<victim> and HostFilesystemNearlyFull:<victim>, and EtcdMemberAbsent:<victim> (fired in all five trials): etcd is on the same filesystem and exits when a write to its database needs a block.
# - PatroniPrimaryNotRunning:<victim> when KEPT_MAX reached KEPT_SECONDS, in any course: the victim held the leader key while its PostgreSQL was down (full-5: 306 s, then the handover). Otherwise allowed only: it may fire before a failover or between the flaps.
# - handed-over: PatroniFailoverHappened.
# Allowed, not expected, because they follow from how long each server survives:
# - PostgresTargetAbsent:<victim> (full-1, full-4, full-5): PostgreSQL accepts no connection while it crashes and recovers.
# - PostgresStandbyNotStreaming:<each other node> (full-1, full-5): the replicas have no WAL sender then.
# - PostgresServerPanic:<victim>: the crash can be a PANIC with 53100 (6 PANIC lines in VictoriaLogs from the runs of
#   2026-12-17, read 2026-12-24), when the line reaches the log.
# - with another leader (as in network-partition.sh): PostgresPhysicalSlotInactive:<new leader> (full-4, full-5), the slot it keeps for the victim, and PostgresStandbyNotStreaming and PatroniReplicaNotEligible (full-2 to full-5) for the victim until it has rejoined.
# - leader-kept, leader-kept-flapping (the victim was seen down, never for KEPT_SECONDS in a row) and leader-kept-up
#   (never seen down): PatroniFailoverHappened and the same consequences with any other node as the new leader, since a handover can still happen before the revert removes the file.
EXPECT=()
ALLOW=()
# HostUnitFailed (allowed below) is active for about 10 minutes after etcd's last restart
SETTLE_TIMEOUT=900
VICTIM="" OLD="" TL0="" FAULT_T="" FAULT_EPOCH="" STARTED="" FINALIZED="" OUTCOME="" COURSE="" DECIDED_S=null
BEFORE_JSON=null TRACE_JSON="[]" EXTRA_JSON=null
declare -A BOOT0=()

# The program of the unit, run on the node: FILE CAP_BYTES MIN_FREE_FOR_ROOT_BYTES
# shellcheck disable=SC2016
FILL_LOOP='f=$1 cap=$2 min=$3 d=${1%/*}
while :; do
  read -r avail free bs < <(stat -f -c "%a %f %S" "$d")
  size=$(stat -c %s "$f" 2>/dev/null || echo 0)
  want=$((avail * bs))
  if [ "$want" -gt 0 ] && [ $((size + want)) -le "$cap" ] && [ $((free * bs - want)) -ge "$min" ]; then
    fallocate -o "$size" -l "$want" "$f"
  fi
  sleep 0.5
done'

# fs_facts NODE: available, free including root's reserve, fill file size, all in bytes
# shellcheck disable=SC2016
fs_facts() { rn "$1" sh -c 'set -- $(stat -f -c "%a %f %S" /var/tmp) $(stat -c %s "$1" 2>/dev/null || echo 0); echo $(($1 * $3)) $(($2 * $3)) $4' sh "$FILL"; }
# fill_remove NODE: stop the unit, remove its file; status 0 only when the unit is not active and the files are gone
fill_remove() { rn "$1" sh -c "systemctl stop $UNIT obenhub-fsgrow 2>/dev/null; systemctl reset-failed $UNIT 2>/dev/null; rm -f $FILL $PROBE; ! systemctl is-active --quiet $UNIT && ! test -e $FILL"; }
# full_for_postgres NODE: the user postgres cannot write 1 MiB; an ssh failure is not "full"
full_for_postgres() { [ "$(rn "$1" -u postgres sh -c "if head -c 1048576 /dev/zero >$PROBE 2>/dev/null; then echo space; else echo full; fi; rm -f $PROBE")" = full ]; }
# client_error_seen: an attempt that started after the fault failed
client_error_seen() { awk -v f="$FAULT_EPOCH" '$1 > f && $4 == "err" { e = 1 } END { exit !e }' "$WR_DIR/attempts"; }
# client_ack_since EPOCH: a write acknowledged after EPOCH
client_ack_since() { awk -v f="$1" '$1 > f { e = 1 } END { exit !e }' "$WR_DIR/acked"; }

# node_state NODE: what runs on the node, JSON. NRestarts counts systemd's automatic restarts.
node_state() {
  local u f j="{}" leader tl pm facts mj
  for u in "${UNITS[@]}"; do
    f=$(rn "$1" systemctl show -p ActiveState -p NRestarts "$u" 2>/dev/null) || f=""
    j=$(jq -c --arg u "$u" --arg a "$(sed -n 's/^ActiveState=//p' <<<"$f")" --arg n "$(sed -n 's/^NRestarts=//p' <<<"$f")" '. + {($u): {state: $a, restarts: ($n|tonumber? // null)}}' <<<"$j")
  done
  pm=$(psql_n "$1" -c "SELECT pg_postmaster_start_time() AT TIME ZONE 'UTC' || ' in_recovery=' || pg_is_in_recovery()" 2>/dev/null) || pm=""
  leader=$(leader_name 2>/dev/null) || leader=""
  tl=$(timeline 2>/dev/null) || tl=""
  facts=$(fs_facts "$1" 2>/dev/null) || facts=""
  # jq exits 0 on empty input and prints nothing: an empty answer becomes null here, not an invalid --argjson
  mj=$(members 2>/dev/null | jq -c 'map({(.Member): (.Role + " " + .State)}) | add' 2>/dev/null) || mj=""
  [ -n "$mj" ] || mj=null
  jq -n -c --arg t "$(now_ts)" --arg l "$leader" --arg tl "$tl" --arg pm "$pm" --argjson u "$j" --arg f "$facts" --argjson m "$mj" \
    --argjson e "$(etcd_status 2>/dev/null | wc -l)" '
    def nz: if . == "" then null else . end;
    ($f / " " | map(tonumber? // null)) as $fs
    | {time: $t, leader: ($l|nz), timeline: ($tl|tonumber? // null), members: $m, etcd_members_answering: $e, postmaster: ($pm|nz), units: $u, available_bytes: $fs[0], free_for_root_bytes: $fs[1], fill_bytes: $fs[2]}'
}

inject() {
  local n b src fstype avail free _
  for n in "${NODES[@]}"; do fill_remove "$n" || { log "refusing: cannot clear a leftover $UNIT unit or $FILL on $n"; return 1; }; done
  VICTIM=$(leader_name)
  [ -n "$VICTIM" ] || return 1
  OLD=$VICTIM
  TL0=$(timeline)
  fstype=$(rn "$VICTIM" findmnt -no FSTYPE -T /var/tmp)
  [ "$fstype" = ext4 ] || { log "refusing: /var/tmp on $VICTIM is on '$fstype', not ext4"; return 1; }
  src=$(rn "$VICTIM" findmnt -no SOURCE -T /var/tmp)
  [ -n "$src" ] && [ "$src" = "$(rn "$VICTIM" findmnt -no SOURCE -T "$DATA_DIR")" ] || { log "refusing: $DATA_DIR and /var/tmp on $VICTIM are not on one filesystem ('$src')"; return 1; }
  read -r avail free _ < <(fs_facts "$VICTIM")
  [[ ${avail:-} =~ ^[0-9]+$ && ${free:-} =~ ^[0-9]+$ ]] || return 1
  [ $((free - avail)) -ge "$MIN_RESERVE" ] || { log "refusing: only $((free - avail)) bytes of / on $VICTIM are reserved for root, need $MIN_RESERVE"; return 1; }
  for n in "${NODES[@]}"; do b=$(boot_id_retry "$n") && BOOT0[$n]=$b || return 1; done
  BEFORE_JSON=$(node_state "$VICTIM") || return 1
  start_poll
  writer_hook_start "$VICTIM" || return 1
  log "filling / of leader $VICTIM (timeline $TL0): $avail bytes available, $((free - avail)) reserved for root stay free"
  FAULT_T=$(now_ts)
  FAULT_EPOCH=$(date +%s.%N)
  POLL_AFTER=$FAULT_EPOCH
  STARTED=1
  # without --expand-environment=no systemd replaces the ${...} of the program itself
  rn "$VICTIM" systemd-run --quiet --expand-environment=no --unit="$UNIT" -p RuntimeMaxSec=2400 -p "ExecStopPost=/usr/bin/rm -f $FILL" \
    bash -c "$FILL_LOOP" fill "$FILL" "$((avail + TOPUP_MAX))" "$MIN_RESERVE" || return 1
  wait_until 60 "no space left for postgres on $VICTIM" full_for_postgres "$VICTIM" || return 1
  log "no space left for postgres on $VICTIM"
  wait_until "$((DECIDE_SECONDS + 60))" "another leader, or ${DECIDE_SECONDS}s of the fault" decided || { FAILS+=("the cluster's reaction could not be read"); return 1; }
  if [ "$OUTCOME" != failover ] && [ $((ANSWERED * 3)) -lt "$POLLS" ]; then
    FAILS+=("patronictl answered $ANSWERED of $POLLS polls during the fault: the cluster's reaction could not be read"); return 1
  fi
  DECIDED_S=$(awk -v a="$FAULT_EPOCH" -v b="$(date +%s.%N)" 'BEGIN{printf "%.1f", b - a}')
  client_error_seen || { FAILS+=("no client write failed during the fault: it did not reach PostgreSQL"); return 1; }
  EXPECT=("HostFilesystemSpaceLow:$VICTIM" "HostFilesystemNearlyFull:$VICTIM" "EtcdMemberAbsent:$VICTIM")
  # HostUnitFailed: etcd exits on the full filesystem and systemd starts it again every 5 s (etcd.service
  # Restart=on-failure), so its restarts pass 3. Delivered in the one run recorded since the rule exists
  # (suite pgha-20261230T032403Z-d4086b4); allowed, not expected, until more runs show that it fires each time
  ALLOW=("PostgresTargetAbsent:$VICTIM" "PostgresServerPanic:$VICTIM" "PostgresRestarted:$VICTIM" "HostUnitFailed:$VICTIM")
  for n in "${NODES[@]}"; do [ "$n" = "$VICTIM" ] || ALLOW+=("PostgresStandbyNotStreaming:$n"); done
  local kept=0
  awk -v l="$KEPT_MAX" -v k="$KEPT_SECONDS" 'BEGIN{exit !(l >= k)}' && kept=1
  if [ "$OUTCOME" = failover ]; then
    COURSE="handed-over"
    EXPECT+=("PatroniFailoverHappened:")
    # the slot of the stopped victim retains WAL on the new leader; its runway falls below an hour when the outage is long
    # enough for the rule to evaluate the promoted node (5 minutes and for: 2m; run of 2026-12-27, 54 minutes left)
    ALLOW+=("PostgresPhysicalSlotInactive:$LEADER_NOW" "PostgresReplicationSlotNearLoss:$LEADER_NOW"
      "PostgresStandbyNotStreaming:$VICTIM" "PatroniReplicaNotEligible:$VICTIM")
  elif [ "$kept" = 1 ]; then
    COURSE="leader-kept"
  elif [ "$SEEN_DOWN" = 1 ]; then
    COURSE="leader-kept-flapping"
  else
    COURSE="leader-kept-up"
  fi
  if [ "$kept" = 1 ]; then EXPECT+=("PatroniPrimaryNotRunning:$VICTIM"); else ALLOW+=("PatroniPrimaryNotRunning:$VICTIM"); fi
  if [ "$OUTCOME" != failover ]; then
    # a handover can still happen before the revert removes the file
    ALLOW+=("PatroniFailoverHappened:" "PostgresStandbyNotStreaming:$VICTIM" "PatroniReplicaNotEligible:$VICTIM")
    for n in "${NODES[@]}"; do [ "$n" = "$VICTIM" ] || ALLOW+=("PostgresPhysicalSlotInactive:$n" "PostgresReplicationSlotNearLoss:$n"); done
  fi
  log "member states: $TRACE_JSON"
  log "outcome after ${DECIDED_S}s: $OUTCOME (leader ${LEADER_NOW:-none}), course $COURSE (victim leader with PostgreSQL not running for ${KEPT_MAX}s at most); expecting ${EXPECT[*]}"
}

# decided: for wait_until, runs in this shell. Adds every change of the member states to TRACE_JSON and sets OUTCOME:
# failover (another leader, and the client's writes acknowledged since it was first seen) or same-leader (DECIDE_SECONDS passed).
# Also measures KEPT_MAX, the longest time the victim was listed as Leader with a State other than running
# in consecutive answered polls (every 5 s); a poll without an answer resets that count. POLLS and ANSWERED count
# the polls: without another leader, fewer than a third answered fails the run. SEEN_DOWN is 1 once the victim was
# listed as Leader in a State other than running.
LEADER_NOW="" LEADER_SINCE="" LAST_STATE="" KEPT_START="" KEPT_MAX=0 POLLS=0 ANSWERED=0 SEEN_DOWN=0
decided() {
  local m st now
  now=$(date +%s.%N)
  POLLS=$((POLLS + 1))
  if m=$(members) && [ -n "$m" ]; then
    ANSWERED=$((ANSWERED + 1))
    if [ "$(jq -r --arg v "$VICTIM" '.[] | select(.Member == $v) | .Role + " " + .State' <<<"$m")" = "Leader running" ] \
      || ! jq -e --arg v "$VICTIM" 'any(.[]; .Member == $v and .Role == "Leader")' <<<"$m" >/dev/null; then
      KEPT_START=""
    else
      KEPT_START=${KEPT_START:-$now}
      SEEN_DOWN=1
      KEPT_MAX=$(awk -v a="$KEPT_START" -v b="$now" -v m="$KEPT_MAX" 'BEGIN{d = b - a; printf "%.1f", (d > m ? d : m)}')
    fi
    st=$(jq -r 'sort_by(.Member) | map(.Member + " " + .Role + " " + .State) | join(", ")' <<<"$m")
    if [ "$st" != "$LAST_STATE" ]; then
      LAST_STATE=$st
      TRACE_JSON=$(jq -c --arg a "$FAULT_EPOCH" --arg b "$now" --arg s "$st" '. + [{seconds: ((($b|tonumber) - ($a|tonumber)) * 10 | round / 10), members: $s}]' <<<"$TRACE_JSON")
    fi
    m=$(jq -r '[.[] | select(.Role == "Leader")] | if length == 1 then .[0].Member else empty end' <<<"$m")
    [ "$m" = "$LEADER_NOW" ] || { LEADER_NOW=$m; LEADER_SINCE=$now; }
    if [ -n "$LEADER_NOW" ] && [ "$LEADER_NOW" != "$VICTIM" ] && client_ack_since "$LEADER_SINCE"; then OUTCOME=failover; return 0; fi
  else
    # an unanswered read: the time it covers is not counted as kept
    KEPT_START=""
  fi
  if awk -v a="$FAULT_EPOCH" -v b="$now" -v m="$DECIDE_SECONDS" 'BEGIN{exit !(b - a >= m)}'; then OUTCOME=same-leader; return 0; fi
  return 1
}

# pg_log_lines: the victim's PostgreSQL log from the fault on, JSON lines as the server wrote them; a line
# the full disk cut short is skipped by the readers below
pg_log_lines() { rn "$VICTIM" sh -c "cat \$(find /var/log/postgresql -name 'postgresql-*.json' -mmin -60)" | jq -R -c --arg t "${FAULT_T:0:10} ${FAULT_T:11:12}" 'fromjson? | select(.timestamp[0:23] >= $t)'; }
# cluster_back: healthy, every unit of the victim active, and the client's writes acknowledged since the file was removed
# (one call per unit: is-active with several succeeds when one of them is active)
units_active() { local u; for u in "${UNITS[@]}"; do rn "$VICTIM" systemctl is-active --quiet "$u" || return 1; done; }
cluster_back() { cluster_healthy && etcd_healthy && units_active && client_ack_since "$1"; }

# finalize: the evidence, once, after the fault is gone
finalize() {
  [ -z "$FINALIZED" ] || return 0
  FINALIZED=1
  local nl summary=null dual n b reb=null othreb=false tl1 gap=null pglog=null pgfirst=null vls=null pat=null patall metgap=null blind=null after=null strict="" end
  stop_poll
  if [ -n "$POLL_DIR" ]; then
    summary=$(poll_summary) && [ -n "$summary" ] || summary=null
    rm -rf "${POLL_DIR:?}"; POLL_DIR=""
  fi
  nl=$(leader_name 2>/dev/null) || nl=""
  tl1=$(timeline 2>/dev/null) || tl1=""
  [ -n "$STARTED" ] || { stop_writer; return 0; }
  end=$(now_ts)
  dual=$(jq -r '.dual_samples // empty' <<<"$summary")
  if [ -z "$dual" ]; then FAILS+=("poller produced no samples"); elif [ "$dual" != 0 ]; then FAILS+=("two nodes writable at once in $dual samples: dual primary"); fi
  for n in "${NODES[@]}"; do
    b=$(boot_id_retry "$n") || { FAILS+=("boot id unreadable on $n"); continue; }
    if [ "$b" = "${BOOT0[$n]}" ]; then [ "$n" != "$VICTIM" ] || reb=false
    elif [ "$n" = "$VICTIM" ]; then reb=true
    else othreb=true; FAILS+=("$n rebooted"); fi
  done
  # no other node was ever writable: the same leader's own fsynced commits
  [ "$nl" != "$OLD" ] || [ "$(jq -r '.new_leader' <<<"$summary")" != null ] || strict=strict
  writer_hook_finish "$nl" "$FAULT_EPOCH" "$OLD" "$strict"
  after=$(node_state "$VICTIM") || after=null
  # the server log of the fault: messages grouped (numbers replaced), and the count per severity
  pglog=$(pg_log_lines | jq -s -c '
    [.[] | select((.error_severity | IN("WARNING", "ERROR", "FATAL", "PANIC")) or (.message | test("No space left|terminated by signal|reinitializing|not properly shut down|redo (starts|done)|ready to accept|shut down|promote request|recovery complete|new timeline")))]
    | group_by([.error_severity, .state_code, (.message | gsub("[0-9A-F]{8,}|[0-9]+"; "N"))])
    | map({severity: .[0].error_severity, state_code: .[0].state_code, backend: .[0].backend_type, message: .[0].message[0:200], count: length, first: .[0].timestamp, last: .[-1].timestamp}) | sort_by(.first) | .[0:40]') || pglog=null
  pgfirst=$(pg_log_lines | jq -s -c 'map(.error_severity) | group_by(.) | map({(.[0]): length}) | add // {}') || pgfirst=null
  vls=$(vl "service.instance.id:=$VICTIM service.name:=postgresql _time:>$FAULT_T _time:<=$end | stats by (error_severity) count() n" | jq -s -c 'map({(.error_severity // "" | if . == "" then "unparsed" else . end): (.n|tonumber)}) | add // {}') || vls=null
  # Patroni's own messages (no tracebacks), grouped, numbers replaced
  patall=$(rn "$VICTIM" journalctl -u patroni --since "@${FAULT_EPOCH%.*}" --no-pager -o cat 2>/dev/null) || patall=""
  pat=$(jq -R -s -c '[split("\n")[] | capture("^(?<t>[0-9-]+ [0-9:,]+) (?<l>INFO|WARNING|ERROR|CRITICAL): (?<m>.*)") | select(.m | test("^no action|^Lock owner") | not)]
    | group_by([.l, (.m | gsub("[0-9]+"; "N"))]) | map({level: .[0].l, message: .[0].m[0:160], count: length, first: .[0].t, last: .[-1].t}) | sort_by(.first) | .[0:40]' <<<"$patall") || pat=null
  # 15 s steps in which Patroni reported the victim as primary and its PostgreSQL as not running
  blind=$(curl -fsS "$VM/api/v1/query_range" --data-urlencode "query=patroni_primary{service.instance.id=\"$VICTIM\"} == 1 and patroni_postgres_running == 0" \
    --data-urlencode "start=${FAULT_EPOCH%.*}" --data-urlencode "end=$(date +%s)" --data-urlencode step=15 | jq '[.data.result[]?.values[]] | length * 15') || blind=null
  # host metrics are collected every 15 s: the longest distance between two samples of the victim's
  metgap=$(curl -fsS "$VM/api/v1/query" --data-urlencode "query=system.uptime{service.instance.id=\"$VICTIM\"}[$(($(date +%s) - ${FAULT_EPOCH%.*} + 60))s]" \
    | jq '[.data.result[0].values[][0]] | [.[1:], .[:-1]] | transpose | map(.[0] - .[1]) | max') || metgap=null
  gap=$(primary_gap_seconds "${FAULT_EPOCH%.*}" 2>/dev/null) || gap=null
  EXTRA_JSON=$(jq -n -c --arg v "$VICTIM" --arg nl "$nl" --argjson tl0 "${TL0:-0}" --argjson tl1 "${tl1:-0}" --arg ft "$FAULT_T" \
    --argjson before "$BEFORE_JSON" --argjson trace "$TRACE_JSON" --arg out "$OUTCOME" --arg course "$COURSE" --argjson kept "${KEPT_MAX:-0}" --argjson dec "$DECIDED_S" --argjson atrev "${ATREVERT_JSON:-null}" --argjson after "$after" --argjson rec "${RECOVERY_S:-null}" \
    --argjson poll "$summary" --argjson acked "$WR_ACKED" --argjson missing "${WR_MISSING:-null}" --arg mids "$WR_MISS_IDS" --argjson wgap "${WR_GAP:-null}" --argjson cw "${CW_JSON:-null}" \
    --argjson pglog "${pglog:-null}" --argjson sev "${pgfirst:-null}" --argjson vls "${vls:-null}" --argjson pat "${pat:-null}" --argjson metgap "${metgap:-null}" --argjson gap "${gap:-null}" --argjson blind "${blind:-null}" --argjson reb "$reb" --argjson othreb "$othreb" '
    def nz: if . == "" then null else . end;
    {victim: $v, outcome: ($out|nz), course: ($course|nz), leader_not_running_seconds_max: $kept, seconds_to_outcome: $dec, new_leader: ($nl|nz), timeline_before: $tl0, timeline_after: $tl1, fault_start: $ft,
     member_states: $trace, state_before: $before, state_at_revert: $atrev, state_after: $after,
     seconds_file_removed_to_healthy_and_writing: $rec,
     poll_samples: $poll.samples, samples_with_two_writable: $poll.dual_samples, poll_nodes: $poll.nodes,
     seconds_without_writable_primary_poller: (if $poll.old_last_writable_before_that != null and $poll.resumed_first_writable != null then ($poll.resumed_first_writable - $poll.old_last_writable_before_that) else null end),
     primary_gap_seconds: $gap, seconds_without_writable_primary_writer: $wgap,
     writer_acked: $acked, writer_missing: $missing, writer_missing_ids_first_200: ($mids|nz), client_writes: $cw,
     postgresql_log_groups: $pglog, postgresql_log_file_lines: $sev, postgresql_victorialogs_lines: $vls, patroni_messages: $pat, seconds_patroni_primary_with_postgres_not_running: $blind,
     host_metrics_longest_gap_seconds: $metgap, victim_rebooted: $reb, other_nodes_rebooted: $othreb}') || FAILS+=("the evidence could not be built")
  log "extra: $EXTRA_JSON"
}

revert() {
  local rc=0 t
  [ -n "$VICTIM" ] || return 0
  [ -z "$STARTED" ] || { ATREVERT_JSON=$(node_state "$VICTIM") && log "at revert: $ATREVERT_JSON"; } || ATREVERT_JSON=null
  wait_until 180 "unit stopped and file removed on $VICTIM" fill_remove "$VICTIM" || rc=1
  t=$(date +%s.%N)
  if [ -z "$STARTED" ] || [ -z "$WR_PID" ]; then
    wait_until 300 "cluster healthy" cluster_healthy || rc=1
  elif wait_until 600 "cluster healthy and client writes acknowledged again" cluster_back "$t"; then
    RECOVERY_S=$(awk -v a="$t" -v b="$(date +%s.%N)" 'BEGIN{printf "%.1f", b - a}')
    log "healthy and writing ${RECOVERY_S}s after the file was removed"
  else
    FAILS+=("the cluster did not return to healthy with client writes within 600 s of the file's removal: $(node_state "$VICTIM")")
    rn "$VICTIM" systemctl reset-failed "${UNITS[@]}"
    rn "$VICTIM" systemctl start "${UNITS[@]}" || rc=1
    wait_until 300 "cluster healthy after starting the units of $VICTIM" cluster_healthy || rc=1
  fi
  finalize
  writer_hook_cleanup || rc=1
  return "$rc"
}
run_scenario filesystem-full
