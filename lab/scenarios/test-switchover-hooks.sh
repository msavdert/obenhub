#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034
# Test of the optional writer hooks of lab/scenarios/patroni/switchover.sh
# (roadmap F9) with a stubbed lab adapter: without the writer_hook_* functions
# (stage 3) the scenario records exactly the fields it always did and calls
# nothing extra; with them (pgha) they run in order and add client_writes.
# No docker, no lab. Part of `mise run lab:write-accounting-test`.
set -u
src="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work=$(mktemp -d)
trap 'rm -rf "${work:?}"' EXIT
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1" >&2; fail=1; }

cp "$src/patroni/switchover.sh" "$work/switchover.sh"
# the stub adapter: the helpers the scenario uses, and a run_scenario that runs its three phases
cat >"$work/lib.sh" <<'LIB'
CLUSTER=stub
FAILS=()
CALLS=""
log() { :; }
leader_name() { echo n2; }
first_replica() { echo n2; }
timeline() { echo 3; }
ptl() { CALLS="$CALLS ptl"; }
wait_until() { return 0; }
cluster_healthy() { return 0; }
primary_gap_seconds() { echo 1.5; }
vm_query() { echo 1; }
run_scenario() {
  inject || echo "inject failed"
  after_detect
  revert; echo "revert=$?"
  echo "CALLS=$CALLS"
  echo "FAILS=${FAILS[*]:-}"
  echo "EXTRA=$EXTRA_JSON"
}
LIB
out=$(bash "$work/switchover.sh" 2>&1)
want='{"old_leader":"n2","new_leader":"n2","timeline_before":3,"timeline_after":3,"seconds_without_primary":1.5,"min_postgres_running":"1"}'
if grep -qxF "EXTRA=$want" <<<"$out"; then ok "without hooks the record is the one stage 3 always had"; else bad "without hooks: $out"; fi
if grep -qx "CALLS= ptl" <<<"$out"; then ok "without hooks only the switchover is called"; else bad "without hooks calls: $out"; fi
if grep -qx "FAILS=" <<<"$out" && grep -qx "revert=0" <<<"$out"; then ok "without hooks nothing fails"; else bad "without hooks status: $out"; fi
# with hooks
cat >>"$work/lib.sh" <<'LIB'
WR_ACKED=10 WR_MISSING=2 WR_MISS_IDS="7,8"
CW_JSON='{"methods_agree":true}'
writer_hook_start() { CALLS="$CALLS start($1)"; }
writer_hook_finish() { echo "FAULT_EPOCH=$2"; CALLS="$CALLS finish($1,$3,$4)"; [ "$4" != strict ] || FAILS+=("$WR_MISSING of $WR_ACKED missing"); }
writer_hook_cleanup() { CALLS="$CALLS cleanup"; return 0; }
LIB
before=$(date +%s.%N)
out=$(bash "$work/switchover.sh" 2>&1)
fault=$(sed -n 's/^FAULT_EPOCH=//p' <<<"$out")
if [[ $fault =~ ^[0-9]+\.[0-9]+$ ]] && awk -v a="$before" -v f="$fault" -v b="$(date +%s.%N)" 'BEGIN { exit !(a <= f && f <= b) }'; then ok "with hooks: finish gets the epoch of the fault"; else bad "with hooks: fault epoch '$fault', run started at $before"; fi
if grep -qx "CALLS= start(n2) ptl finish(n2,n2,strict) cleanup" <<<"$out"; then ok "with hooks: start, switchover, finish (strict), cleanup"; else bad "with hooks calls: $out"; fi
extra=$(sed -n 's/^EXTRA=//p' <<<"$out")
if jq -e '.client_writes.methods_agree == true and .writer_acked == 10 and .writer_missing == 2 and .writer_missing_ids_first_200 == "7,8" and .old_leader == "n2" and .seconds_without_primary == 1.5' <<<"$extra" >/dev/null; then ok "with hooks the record keeps its fields and adds the writer's"; else bad "with hooks record: $extra"; fi
if grep -qx "FAILS=2 of 10 missing" <<<"$out"; then ok "with hooks a missing row fails the run"; else bad "with hooks failure: $out"; fi
# a failing start stops the scenario before the switchover
sed -i 's/^writer_hook_start() {.*/writer_hook_start() { CALLS="$CALLS start"; return 1; }/' "$work/lib.sh"
out=$(bash "$work/switchover.sh" 2>&1)
if grep -q "inject failed" <<<"$out" && ! grep -q "ptl" <<<"$out"; then ok "a failed writer start means no switchover"; else bad "failed start: $out"; fi
if grep -qx "FAULT_EPOCH=" <<<"$out"; then ok "and no fault epoch"; else bad "failed start fault epoch: $out"; fi
exit "$fail"
