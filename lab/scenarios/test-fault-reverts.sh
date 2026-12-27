#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016,SC2329
# What three scenarios write on and remove from a lab node, with stubs; no docker, no lab, no root:
#   lab/pgha/scenarios/filesystem-full.sh     the fill loop (its bounds), the refusals, the revert
#   lab/pgha/scenarios/filesystem-growing.sh  the growth loop, the refusal, the revert
#   lab/slice1/scenarios/xmin-horizon-held.sh the refusals, the revert after a failed inject
# Each part then runs against mutated copies and must fail on every one; a mutation whose snippet
# is not found exactly once is an error. Run it with `mise run lab:fault-reverts-test`.
set -u
src="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work=$(mktemp -d)
trap 'rm -rf "${work:?}"' EXIT
FULL=$src/../pgha/scenarios/filesystem-full.sh
GROW=$src/../pgha/scenarios/filesystem-growing.sh
XMIN=$src/../slice1/scenarios/xmin-horizon-held.sh
fail=0 PART_FAIL=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; PART_FAIL=1; }
is() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2', want '$3'"; fi; }

# the fill loop against a fake filesystem of 1-byte blocks: $S/avail and $S/reserved, the file's size in $S/size
part_loop() { # FILESYSTEM_FULL
  local d
  d=$(mktemp -d -p "$work")
  mkdir "$d/bin"
  cat >"$d/bin/stat" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = -f ]; then [ "${*: -1}" = /var/tmp ] || exit 1; a=$(cat "$S/avail"); echo "$a $((a + $(cat "$S/reserved"))) 1"; else cat "$S/size" 2>/dev/null; fi
EOF
  cat >"$d/bin/fallocate" <<'EOF'
#!/usr/bin/env bash
[ "$1 $3 $5" = "-o -l /var/tmp/obenhub-fill" ] || exit 1
[ "$2" = "$(cat "$S/size" 2>/dev/null || echo 0)" ] || exit 1
echo $(($2 + $4)) >"$S/size"; echo $(($(cat "$S/avail") - $4)) >"$S/avail"
EOF
  # each pass of the loop takes the next line of $S/freed (blocks freed meanwhile); no line left ends the loop
  cat >"$d/bin/sleep" <<'EOF'
#!/usr/bin/env bash
n=$(head -n 1 "$S/freed"); sed -i 1d "$S/freed"
[ -n "$n" ] || { kill "$PPID"; exit; }
echo $(($(cat "$S/avail") + n)) >"$S/avail"
EOF
  chmod +x "$d/bin/"*
  sed -n "/^FILL_LOOP='/,/^done'/p" "$1" >"$d/loop.sh"
  # loop AVAIL RESERVED CAP MIN FREED...: prints "size avail" at the end
  loop() {
    rm -f "$d/size"; echo "$1" >"$d/avail"; echo "$2" >"$d/reserved"; local cap=$3 min=$4; shift 4; printf '%s\n' "$@" >"$d/freed"
    ( . "$d/loop.sh"; S=$d PATH=$d/bin:$PATH timeout 20 bash -c "$FILL_LOOP" fill /var/tmp/obenhub-fill "$cap" "$min" ) 2>/dev/null
    echo "$(cat "$d/size" 2>/dev/null || echo 0) $(cat "$d/avail")"
  }
  is "loop: it takes everything available and nothing of the reserve" "$(loop 1000 100 5000 50 0)" "1000 0"
  is "loop: it takes what becomes available again" "$(loop 1000 100 5000 50 30 7 0)" "1037 0"
  is "loop: it stops at the cap" "$(loop 1000 100 1040 50 30 30 0)" "1030 30"
  is "loop: it takes nothing when less than the minimum would stay free for root" "$(loop 1000 40 5000 50 0)" "0 1000"
}

part_grow() { # FILESYSTEM_GROWING
  local d out
  d=$(mktemp -d -p "$work")
  cat >"$d/lib.sh" <<'LIB'
NODES=(n1 n2) FAILS=()
log() { echo "LOG $*"; }
first_replica() { echo n2; }
wait_until() { return 0; }
cluster_healthy() { return 0; }
# rn NODE COMMAND...: df answers AVAIL and USED, systemd-run runs its program with stubs, the rest is recorded
rn() {
  local n=$1; shift
  case $1 in
    df) printf 'Avail Used\n%s %s\n' "$AVAIL" "$USED" ;;
    systemd-run)
      echo "RUN $n $*"
      while [ "$1" != bash ]; do shift; done
      local prog=$3; shift 4
      ( fallocate() { echo "FALLOCATE $2 $4 $5"; }; sleep() { [ "$1" != infinity ] || exit 0; }; eval "set -- \"\$@\"; $prog" ) | tail -n 1 ;;
    *) echo "RN $n $*" ;;
  esac
}
run_scenario() { inject && echo "INJECT=ok ${EXPECT[*]}" || echo INJECT=failed; revert; echo "REVERT=$?"; }
LIB
  cp "$1" "$d/grow.sh"
  run() { bash "$d/grow.sh" 2>&1; }
  out=$(AVAIL=25769803776 USED=6442450944 run)
  is "grow: the file ends below the cap of 80 % in use" "$(grep '^FALLOCATE' <<<"$out")" "FALLOCATE 19251855360 62914560 /var/tmp/obenhub-fill"
  is "grow: the alert is expected for the replica" "$(grep '^INJECT' <<<"$out")" "INJECT=ok HostFilesystemFillingUp:n2"
  is "grow: the unit cleans up after itself" "$(grep -c '^RUN n2 .*--expand-environment=no .*RuntimeMaxSec=3600 .*ExecStopPost=/usr/bin/rm -f /var/tmp/obenhub-fill' <<<"$out")" 1
  is "grow: every node is cleared first, the replica again at the end" "$(grep -c '^RN n[12] sh -c systemctl stop obenhub-fsgrow .*rm -f /var/tmp/obenhub-fill' <<<"$out")" 3
  is "grow: too little space is refused, and nothing is started" "$(AVAIL=17179869184 USED=15032385536 run | grep -c '^RUN\|^INJECT=ok')" 0
}

part_full() { # FILESYSTEM_FULL
  local d out
  d=$(mktemp -d -p "$work")
  # the same-leader outcome is decided at once, not after 900 s
  sed "s/^DECIDE_SECONDS=.*/DECIDE_SECONDS=\${DECIDE:-0}/; s/^KEPT_SECONDS=.*/KEPT_SECONDS=\${KEPT:-120}/" "$1" >"$d/full.sh"
  cat >"$d/lib.sh" <<'LIB'
NODES=(n1 n2 n3) FAILS=() CW_JSON=null WR_DIR="" WR_PID="" POLL_DIR="" VM=http://127.0.0.1:1
WR_ACKED=3 WR_MISSING=0 WR_MISS_IDS="" WR_GAP=0.2
log() { echo "LOG $*"; }
now_ts() { echo 2026-01-01T00:00:00.000Z; }
# the leader before the fault is n2, after it LEADER
leader_name() { if [ -e "$D/started" ]; then echo "${LEADER:-n2}"; else echo n2; fi; }
timeline() { echo 3; }
# the victim n2 in state VSTATE: the leader while LEADER is unset, a replica otherwise
# FLIP_AFTER=N: n2 leads for the first N calls, then n3; MFAIL=1: every other call fails;
# MEMPTY=1: every call answers nothing
members() {
  local c=0 l=${LEADER:-n2}
  [ -e "$D/polls" ] && c=$(cat "$D/polls")
  echo $((c + 1)) >"$D/polls"
  [ -z "${MEMPTY:-}" ] || return 0
  [ -z "${MFAIL:-}" ] || [ $((c % 2)) = 0 ] || return 1
  [ -z "${FLIP_AFTER:-}" ] || { if [ "$c" -lt "$FLIP_AFTER" ]; then l=n2; else l=n3; fi; }
  if [ "$l" = n2 ]; then echo "[{\"Member\":\"n2\",\"Role\":\"Leader\",\"State\":\"${VSTATE:-running}\"}]"
  else echo "[{\"Member\":\"$l\",\"Role\":\"Leader\",\"State\":\"running\"},{\"Member\":\"n2\",\"Role\":\"Replica\",\"State\":\"${VSTATE:-running}\"}]"; fi
}
etcd_status() { :; }
boot_id_retry() { echo boot; }
psql_n() { echo up; }
vl() { :; }
start_poll() { POLL_DIR=$(mktemp -d -p "$D"); }
stop_poll() { :; }
poll_summary() { echo "{\"samples\":3,\"dual_samples\":${DUAL:-0},\"new_leader\":null}"; }
primary_gap_seconds() { echo 0; }
writer_hook_start() { WR_DIR=$(mktemp -d -p "$D"); WR_PID=1; echo "9999999999 9999999999 1 ${ATTEMPT:-err}" >"$WR_DIR/attempts"; echo "9999999999 2" >"$WR_DIR/acked"; }
writer_hook_finish() { echo "ACCOUNT $1 $3 ${4:-}"; WR_PID=""; }
writer_hook_cleanup() { echo CLEANUP; }
stop_writer() { WR_PID=""; }
cluster_healthy() { return 0; }
etcd_healthy() { return 0; }
# polls up to 8 times, 0.5 s apart
wait_until() { shift 2; case $1 in cluster_back) echo "WAITED $*" | cut -d' ' -f1,2; return 0 ;; esac; local i; for i in 1 2 3 4 5 6 7 8; do "$@" && return 0; sleep 0.5; done; return 1; }
rn() {
  local n=$1; shift
  case "$*" in
    *FSTYPE*) echo "${FSTYPE:-ext4}" ;;
    *"SOURCE -T /var/tmp"*) echo /dev/a ;;
    *"SOURCE -T"*) echo "${DATA_SOURCE:-/dev/a}" ;;
    *'echo $(('*) echo "1000000000 ${FREE:-2000000000} 0" ;;
    *head*) echo "${PROBED:-full}" ;;
    systemd-run*) : >"$D/started"; echo "RUN $n $*" | tr '\n' ' '; echo ;;
    *'rm -f'*) echo "REMOVE $n $*" ;;
  esac
}
run_scenario() { if inject; then echo INJECT=ok; else echo INJECT=failed; fi; echo "EXPECT=${EXPECT[*]}"; echo "ALLOW=${ALLOW[*]}"; revert; echo "REVERT=$?"; printf 'F=%s\n' "${FAILS[@]}"; }
LIB
  run() { rm -f "$d/started" "$d/polls"; out=$(D=$d bash "$d/full.sh" 2>/dev/null); }
  starts() { grep -c '^RUN' <<<"$out"; }
  # what is removed after the last start (or after the refusal): the revert
  removed_after() { sed -n "/$1/,\$p" <<<"$out" | sed -n 's/^REMOVE \(n[0-9]\) .*/\1/p' | paste -sd' '; }
  local v
  for v in FSTYPE=xfs DATA_SOURCE=/dev/b FREE=1400000000; do
    export "${v?}"; run; unset "${v%%=*}"
    is "full: refuses with $v, nothing is started" "$(grep -E '^INJECT=' <<<"$out") $(starts)" "INJECT=failed 0"
  done
  run
  is "full: the fault runs once, on the leader only" "$(sed -n 's/^RUN \(n[0-9]\) .*/\1/p' <<<"$out")" n2
  is "full: the leftover file is removed on every node first" "$(sed '/^RUN/q' <<<"$out" | sed -n 's/^REMOVE \(n[0-9]\) .*/\1/p' | paste -sd' ')" "n1 n2 n3"
  if grep -q '^RUN .*--expand-environment=no .*-p RuntimeMaxSec=[0-9]* -p ExecStopPost=/usr/bin/rm -f /var/tmp/obenhub-fill bash -c ' <<<"$out"; then ok "full: the unit is bounded and removes the file when it ends"; else bad "full: unit options: $(grep '^RUN' <<<"$out")"; fi
  is "full: the cap is the available space plus the top-up bound, with the reserve's minimum" "$(sed -n 's/^RUN .* fill \(.*[0-9]\) *$/\1/p' <<<"$out")" "/var/tmp/obenhub-fill $((1000000000 + 3 * 1024 * 1024 * 1024)) $((512 * 1024 * 1024))"
  is "full: the alerts are expected for the leader" "$(sed -n 's/^EXPECT=//p' <<<"$out")" "HostFilesystemSpaceLow:n2 HostFilesystemNearlyFull:n2 EtcdMemberAbsent:n2"
  if grep -q '^ALLOW=.*PatroniPrimaryNotRunning:n2' <<<"$out"; then ok "full: a leader running PostgreSQL leaves PatroniPrimaryNotRunning allowed"; else bad "full: allow: $(grep '^ALLOW=' <<<"$out")"; fi
  is "full: the revert stops the unit and removes the file on the leader, then waits" "$(removed_after '^INJECT') $(grep -A99 '^INJECT' <<<"$out" | grep -E '^(REMOVE|WAITED)' | cut -d' ' -f1 | paste -sd' ')" "n2 REMOVE WAITED"
  is "full: missing rows are strict when the leader stayed" "$(sed -n 's/^ACCOUNT //p' <<<"$out")" "n2 n2 strict"
  if grep -q '^LOG outcome .*: same-leader' <<<"$out"; then ok "full: the outcome without another leader is same-leader"; else bad "full: outcome: $(grep '^LOG outcome' <<<"$out")"; fi
  DECIDE=900 LEADER=n3 run
  is "full: another leader with acknowledged writes is a failover, and its alert is expected" "$(sed -n 's/^EXPECT=//p' <<<"$out")" "HostFilesystemSpaceLow:n2 HostFilesystemNearlyFull:n2 EtcdMemberAbsent:n2 PatroniFailoverHappened:"
  if grep -q '^LOG outcome .* course handed-over ' <<<"$out" && grep -q '^ALLOW=.*PatroniPrimaryNotRunning:n2' <<<"$out"; then ok "full: that course is handed-over and only allows PatroniPrimaryNotRunning"; else bad "full: handed-over: $(grep -E '^(LOG outcome|ALLOW=)' <<<"$out")"; fi
  if grep -q '^ALLOW=.*PostgresPhysicalSlotInactive:n3 PostgresReplicationSlotNearLoss:n3 ' <<<"$out"; then ok "full: that course allows both slot alerts on the new leader"; else bad "full: handed-over slots: $(grep '^ALLOW=' <<<"$out")"; fi
  is "full: missing rows are only recorded then, the old leader is reverted" "$(sed -n 's/^ACCOUNT //p' <<<"$out") $(removed_after '^INJECT')" "n3 n2  n2"
  DECIDE=900 KEPT=1 VSTATE=starting FLIP_AFTER=5 run
  is "full: a failover after the leader was kept for KEPT_SECONDS expects both" "$(sed -n 's/^EXPECT=//p' <<<"$out")" "HostFilesystemSpaceLow:n2 HostFilesystemNearlyFull:n2 EtcdMemberAbsent:n2 PatroniFailoverHappened: PatroniPrimaryNotRunning:n2"
  if grep -q '^LOG outcome .*: failover .* course handed-over ' <<<"$out"; then ok "full: that course is handed-over"; else bad "full: course: $(grep '^LOG outcome' <<<"$out")"; fi
  DECIDE=2 KEPT=1 VSTATE=starting run
  is "full: the leader kept with PostgreSQL down for KEPT_SECONDS expects PatroniPrimaryNotRunning" "$(sed -n 's/^EXPECT=//p' <<<"$out")" "HostFilesystemSpaceLow:n2 HostFilesystemNearlyFull:n2 EtcdMemberAbsent:n2 PatroniPrimaryNotRunning:n2"
  if grep -q '^LOG outcome .* course leader-kept ' <<<"$out"; then ok "full: that course is leader-kept"; else bad "full: course: $(grep '^LOG outcome' <<<"$out")"; fi
  if grep -q '^ALLOW=.*PatroniFailoverHappened: .*PostgresPhysicalSlotInactive:n1 PostgresReplicationSlotNearLoss:n1 PostgresPhysicalSlotInactive:n3 PostgresReplicationSlotNearLoss:n3' <<<"$out" && grep -q '^ALLOW=.*PostgresStandbyNotStreaming:n2 PatroniReplicaNotEligible:n2' <<<"$out"; then ok "full: without a handover a late one is still allowed"; else bad "full: late handover: $(grep '^ALLOW=' <<<"$out")"; fi
  KEPT=1 VSTATE=starting run
  is "full: a shorter time (one poll) only allows it" "$(sed -n 's/^EXPECT=//p' <<<"$out") $(grep -c '^ALLOW=.*PatroniPrimaryNotRunning:n2' <<<"$out")" "HostFilesystemSpaceLow:n2 HostFilesystemNearlyFull:n2 EtcdMemberAbsent:n2 1"
  if grep -q '^LOG outcome .* course leader-kept-flapping ' <<<"$out"; then ok "full: that course is leader-kept-flapping"; else bad "full: course: $(grep '^LOG outcome' <<<"$out")"; fi
  DECIDE=2 KEPT=1 VSTATE=starting MFAIL=1 run
  if grep -q '^LOG outcome .* course leader-kept-flapping ' <<<"$out"; then ok "full: unanswered polls are not counted as kept"; else bad "full: unanswered polls: $(grep '^LOG outcome' <<<"$out")"; fi
  MEMPTY=1 run
  is "full: an empty member list gives a state, then fails the run as unread" "$(grep '^INJECT=' <<<"$out") $(grep -c "^F=patronictl answered 0 of" <<<"$out")" "INJECT=failed 1"
  DECIDE=2 run
  if grep -q '^LOG outcome .* course leader-kept-up ' <<<"$out"; then ok "full: a leader never seen down is leader-kept-up"; else bad "full: never down: $(grep '^LOG outcome' <<<"$out")"; fi
  DECIDE=900 run
  is "full: an undecided outcome fails the inject, and is reverted" "$(grep '^INJECT=' <<<"$out") $(removed_after '^INJECT')" "INJECT=failed n2"
  ATTEMPT=ok run
  is "full: a fault no client write noticed fails the inject" "$(grep '^INJECT=' <<<"$out") $(grep -c '^F=no client write failed' <<<"$out")" "INJECT=failed 1"
  PROBED=space run
  is "full: an inject that fails after the start is reverted too" "$(removed_after '^RUN')" "n2"
  DUAL=2 run
  if grep -q '^F=two nodes writable' <<<"$out"; then ok "full: a dual primary fails the run"; else bad "full: dual primary: $(grep '^F=' <<<"$out")"; fi
}

part_xmin() { # XMIN_HORIZON_HELD
  local d out
  d=$(mktemp -d -p "$work")
  sed "s/^BURN_TIMEOUT=.*/BURN_TIMEOUT=\${BURN_T:-300}/" "$1" >"$d/xmin.sh"
  cat >"$d/lib.sh" <<'LIB'
FAILS=() STANDBY=sb SUBSCRIPTION=app_sub
log() { :; }
vm_query() { echo 10000000; }
docker() { echo "SESSION"; echo 700 >"$D/held"; }
wait_until() { shift 2; "$@"; }
psql_s() {
  case "$*" in
    *"SELECT source"*) echo "${SRC:-default}" ;;
    *"RESET hot_standby"*) echo RESET >&3; echo off >"$D/hsf" ;;
    *"SET hot_standby"*) echo SET >&3; echo on >"$D/hsf" ;;
    *"SELECT setting"*) cat "$D/hsf" ;;
    *pg_terminate*) echo END >&3; : >"$D/held" ;;
    *backend_xmin*) cat "$D/held" ;;
  esac
}
psql_p() {
  case "$*" in
    *json_build*) echo '{"physical_slot_xmin":null,"logical_slot_catalog_xmin":5,"client_sessions":0}' ;;
    *"DO "*) echo BURN >&3; [ -z "${BURN_FAILS:-}" ] || return 1; echo $(($(cat "$D/age") + ${AGE_STEP:-20000000})) >"$D/age" ;;
    *"SELECT coalesce(age"*) cat "$D/age" ;;
    *"xmin IS NULL"*) if [ -s "$D/held" ]; then echo f; else echo t; fi ;;
    *"SELECT xmin"*) cat "$D/held" ;;
    *.ready*) echo t ;;
    *wal_lsn_diff*) echo 1 ;;
    *) echo 0/0 ;;
  esac
}
run_scenario() { if inject >/dev/null; then echo INJECT=ok >&3; else echo INJECT=failed >&3; fi; revert; echo "REVERT=$?" >&3; if printf '%s\n' "${FAILS[@]}" | grep -q 'did not grow'; then echo GROWFAIL >&3; fi; }
LIB
  run() { echo off >"$d/hsf"; : >"$d/held"; echo 0 >"$d/age"; out=$(D=$d bash "$d/xmin.sh" 3>&1 >/dev/null 2>&1 | paste -sd' '); }
  SRC="command line" run
  is "xmin: refuses a parameter on the command line and touches nothing" "$out" "INJECT=failed REVERT=0"
  run
  is "xmin: cleans up, sets the parameter, burns, then ends the session and resets" "$out" "END RESET SET BURN INJECT=ok END RESET REVERT=0"
  BURN_FAILS=1 run
  is "xmin: the same revert after a failed burn" "$out $(cat "$d/hsf")" "END RESET SET BURN INJECT=failed END RESET REVERT=0 off"
  AGE_STEP=6000000 run
  is "xmin: an xmin that grows with each batch is burnt on" "$out" "END RESET SET BURN BURN INJECT=ok END RESET REVERT=0"
  AGE_STEP=500000 run
  is "xmin: an xmin that grows by one batch per batch is burnt on to the target" "$(grep -o BURN <<<"$out" | wc -l) $(grep -o 'INJECT=ok' <<<"$out")" "21 INJECT=ok"
  AGE_STEP=0 BURN_T=5 run
  is "xmin: an xmin that stops growing ends the burn at once and fails" "$out" "END RESET SET BURN INJECT=failed END RESET REVERT=0 GROWFAIL"
}

run_part() { local p=part_$1; shift; PART_FAIL=0; "$p" "$@"; [ "$PART_FAIL" = 0 ] || fail=1; }
run_part loop "$FULL"
run_part full "$FULL"
run_part grow "$GROW"
run_part xmin "$XMIN"

# mutant PART FILE OLD NEW NAME: PART must fail on a copy of FILE with OLD replaced by NEW
mutant() {
  PART_FAIL=0
  if ! python3 -I - "$2" "$work/mutant.sh" "$3" "$4" <<'PY'
import sys
text = open(sys.argv[1], encoding="utf-8").read()
n = text.count(sys.argv[3])
if n != 1:
    sys.exit(f"snippet found {n} times, want 1")
open(sys.argv[2], "w", encoding="utf-8").write(text.replace(sys.argv[3], sys.argv[4]))
PY
  then echo "FAIL mutation not applied: $5"; fail=1; return; fi
  "part_$1" "$work/mutant.sh" >/dev/null
  if [ "$PART_FAIL" = 1 ]; then echo "killed   $5"; else echo "SURVIVED $5"; fail=1; fi
}
mutant loop "$FULL" ' && [ $((size + want)) -le "$cap" ]' '' "the fill loop has no cap"
mutant loop "$FULL" ' && [ $((free * bs - want)) -ge "$min" ]' '' "the fill loop eats root's reserve"
mutant grow "$GROW" '[ "$CAP" -ge "$NEED" ]' 'true' "a file grows on a filesystem that is too small"
mutant grow "$GROW" ' -p "ExecStopPost=/usr/bin/rm -f $FILL"' '' "the growing file outlives the unit"
mutant grow "$GROW" '[ $((size + step)) -le "$cap" ]' '[ "$size" -le "$cap" ]' "the growing file passes its cap"
mutant grow "$GROW" '  grow_remove "$VICTIM" || return 1' '  :' "the revert leaves the growing file"
mutant full "$FULL" '[ $((free - avail)) -ge "$MIN_RESERVE" ]' 'true' "a filesystem without a reserve is filled"
mutant full "$FULL" '[ "$fstype" = ext4 ]' 'true' "a filesystem other than ext4 is filled"
mutant full "$FULL" ' -p "ExecStopPost=/usr/bin/rm -f $FILL"' '' "the file outlives the unit"
mutant full "$FULL" '--quiet --expand-environment=no' '--quiet' "systemd rewrites the program"
mutant full "$FULL" '"unit stopped and file removed on $VICTIM" fill_remove "$VICTIM"' '"nothing" true' "the revert leaves the file"
mutant full "$FULL" 'client_ack_since "$LEADER_SINCE"; then OUTCOME=failover' 'false; then OUTCOME=failover' "a failover is never recognised"
mutant full "$FULL" '  client_error_seen || {' '  true || {' "a fault that did not reach PostgreSQL passes"
mutant full "$FULL" 'strict=strict' 'strict=' "rows missing on the same leader do not count"
mutant full "$FULL" "'BEGIN{exit !(l >= k)}'" "'BEGIN{exit 0}'" "PatroniPrimaryNotRunning is expected in every course"
mutant full "$FULL" '  elif [ "$kept" = 1 ]; then' '  elif true; then' "a same-leader outcome without a kept leader is labelled leader-kept"
mutant full "$FULL" '    # an unanswered read: the time it covers is not counted as kept
    KEPT_START=""' '    :' "unanswered polls count as kept"
mutant full "$FULL" 'ALLOW+=("PatroniFailoverHappened:" "PostgresStandbyNotStreaming:$VICTIM"' 'ALLOW+=("PostgresStandbyNotStreaming:$VICTIM"' "a late handover is not allowed"
mutant full "$FULL" '  if [ "$kept" = 1 ]; then EXPECT+=' '  if [ "$OUTCOME" != failover ] && [ "$kept" = 1 ]; then EXPECT+=' "a failover after a kept leader does not expect PatroniPrimaryNotRunning"
mutant full "$FULL" '  [ -n "$mj" ] || mj=null' '  :' "an empty member list breaks the state"
mutant full "$FULL" "'BEGIN{exit !(l >= k)}'" "'BEGIN{exit 1}'" "PatroniPrimaryNotRunning is never expected"
mutant full "$FULL" '      KEPT_START=${KEPT_START:-$now}' '      KEPT_START=$now' "the time the leader is kept restarts at each poll"
mutant full "$FULL" '[ $((ANSWERED * 3)) -lt "$POLLS" ]' 'false' "a fault the polls never saw passes"
mutant full "$FULL" '      SEEN_DOWN=1
' '' "a leader seen down is labelled leader-kept-up"
mutant xmin "$XMIN" '"$age" -lt $((prev + BATCH / 2))' '"$age" -lt $((prev + BATCH * 2))' "a real burn rate is taken for a hold that is gone"
mutant xmin "$XMIN" '[ "$src" != "command line" ]' 'true' "a parameter that cannot be changed is accepted"
mutant xmin "$XMIN" '  TOUCHED=1' '  :' "the revert does nothing"
mutant xmin "$XMIN" '  feedback_reset || rc=1' '' "the revert leaves the parameter on"
mutant xmin "$XMIN" '    if [ -n "$prev" ] && [ "$age" -lt $((prev + BATCH / 2)) ]; then' '    if false; then' "a hold that is gone is burnt on until the timeout"
exit "$fail"
