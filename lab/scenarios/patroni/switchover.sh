#!/usr/bin/env bash
# Scenario switchover: planned switchover to a replica (patronictl switchover). Expect PatroniFailoverHappened and nothing else. The extra fields record what the signals show, to answer whether a planned switchover can be told from a failover (compare with leader-killed).
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PatroniFailoverHappened:")
# Optional client writer (F9): when the lab's lib.sh declares the writer_hook_* functions
# (pgha), the scenario also records client_writes and fails on a missing acknowledged row
# (a planned switchover shuts the old leader down cleanly after the candidate caught up:
# assumption, the run checks it). Without them (stage 3) nothing changes.
OLD="" NEW="" TL0="" T0="" FAULT=""
inject() {
  OLD=$(leader_name) && [ -n "$OLD" ] || return 1
  NEW=$(first_replica) && [ -n "$NEW" ] || return 1
  # the old leader starts again as a replica
  ALLOW=("PostgresRestarted:$OLD")
  TL0=$(timeline)
  if declare -F writer_hook_start >/dev/null; then writer_hook_start "$OLD" || return 1; fi
  log "switchover $OLD -> $NEW on timeline $TL0"
  FAULT=$(date +%s.%N)
  T0=$(date +%s)
  ptl switchover "$CLUSTER" --leader "$OLD" --candidate "$NEW" --force >/dev/null
}
after_detect() {
  wait_until 120 "cluster healthy after the switchover" cluster_healthy || { FAILS+=("cluster not healthy after the switchover"); return 1; }
  local tl1 gap minrun new
  tl1=$(timeline)
  gap=$(primary_gap_seconds "$T0")
  minrun=$(vm_query "min_over_time(min(patroni_postgres_running)[$(($(date +%s) - T0 + 15))s:15s])")
  new=$(leader_name)
  EXTRA_JSON=$(jq -n -c --arg old "$OLD" --arg new "$new" --argjson tl0 "${TL0:-0}" --argjson tl1 "${tl1:-0}" \
    --argjson gap "${gap:-0}" --arg minrun "${minrun:-}" \
    '{old_leader: $old, new_leader: $new, timeline_before: $tl0, timeline_after: $tl1, seconds_without_primary: $gap, min_postgres_running: $minrun}')
  if declare -F writer_hook_finish >/dev/null; then
    writer_hook_finish "$new" "$FAULT" "$OLD" strict
    EXTRA_JSON=$(jq -c --argjson cw "${CW_JSON:-null}" --argjson acked "$WR_ACKED" --argjson missing "$WR_MISSING" --arg mids "$WR_MISS_IDS" \
      '. + {writer_acked: $acked, writer_missing: $missing, writer_missing_ids_first_200: (if $mids == "" then null else $mids end), client_writes: $cw}' <<<"$EXTRA_JSON")
  fi
}
# nothing to undo: roles move, the cluster is healthy; the writer hook removes the writer and its table
revert() {
  local rc=0
  wait_until 120 "cluster healthy" cluster_healthy || rc=1
  if declare -F writer_hook_cleanup >/dev/null; then writer_hook_cleanup || rc=1; fi
  return "$rc"
}
run_scenario switchover
