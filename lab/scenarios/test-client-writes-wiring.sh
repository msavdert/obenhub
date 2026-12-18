#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2329
# Test of the shell around lab/scenarios/write-accounting.py (roadmap F9), with
# stubs; no docker, no lab. Part of `mise run lab:write-accounting-test`.
#   core   record_client_writes (lib-core.sh): what adds to FAILS and what does not
#   pgha   stop_writer, writer_account (lab/pgha/scenarios/lib.sh), and the fault
#          epoch leader-killed.sh and network-partition.sh hand to it
#   k8s    client_writes_k8s (lab/k8s/scenarios/lib.sh)
#   load   the id the k8s load client (lab/k8s/load/load.yaml) starts from
# Each part then runs against mutated copies and must fail on every one; a
# mutation whose snippet is not found exactly once is an error.
set -u
src="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work=$(mktemp -d)
trap 'rm -rf "${work:?}"' EXIT
export SUITE_LOCK_FILE=$work/lock
fail=0
CORE=$src/lib-core.sh
PGHA=$src/../pgha/scenarios/lib.sh
KILLED=$src/../pgha/scenarios/leader-killed.sh
PARTITION=$src/../pgha/scenarios/network-partition.sh
K8S=$src/../k8s/scenarios/lib.sh
LOADYAML=$src/../k8s/load/load.yaml

PART_FAIL=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; PART_FAIL=1; }
is() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2', want '$3'"; fi; }

# a healthy writer, 20 failed attempts, then healthy again; the fault is at 1030
logs() { # DIR KIND: clean, stall (then one attempt hangs 15 s and succeeds: a gap no error explains) or dead (no attempt after 1031)
  awk -v kind="$2" -v d="$1" 'BEGIN {
    t = 1000; id = 0
    while (t < 1070) {
      bad = (t >= 1030 && t < 1038)
      if (kind == "dead") { bad = 0; if (t > 1031) break }
      id++; e = (kind == "stall" && t >= 1045 && t < 1060) ? 1060 : t + 0.05
      printf "%.3f %.3f %d %s\n", t, e, id, bad ? "err" : "ok" >(d "/attempts")
      if (!bad) printf "%.3f %d\n", e, id >(d "/acked")
      t = e + (bad ? 0.35 : 0.2)
    }
  }'
}

part_core() { # LIB
  local d out
  d=$(mktemp -d -p "$work")
  cp "$1" "$d/lib-core.sh"; cp "$src/guard.sh" "$src/write-accounting.py" "$d/"
  cat >"$d/run.sh" <<'RUN'
. "$1/lib-core.sh"
wait_until() { shift 2; "$@"; }
VLINES=$5
vl() { [ "$VLINES" = none ] || echo '{"_time":"1970-01-01T00:17:15Z"}'; }
FAILS=()
record_client_writes "$2/attempts" "$2/acked" 1030 "$3" 0.5 "" n1 "$4" note
printf 'N=%s\n' "${#FAILS[@]}"
printf 'F=%s\n' "${FAILS[@]}"
printf 'CW=%s\n' "$CW_JSON"
RUN
  # case NAME KIND END NEW VL: one run; its output in out
  run() { rm -rf "${d:?}/l"; mkdir "$d/l"; if [ "$1" = empty ]; then : >"$d/l/attempts"; : >"$d/l/acked"; else logs "$d/l" "$1"; fi; out=$(bash "$d/run.sh" "$d" "$d/l" "$2" "$3" "$4" 2>&1); }
  n() { sed -n 's/^N=//p' <<<"$out"; }
  cw() { sed -n 's/^CW=//p' <<<"$out" | jq -c "$1"; }
  run clean 1070.5 n2 found
  is "core: an outage both methods agree on adds no failure" "$(n)" 0
  is "core: the promotion times and the first client commit are recorded" "$(cw '[.methods_agree, .promoted_at != null, .accepting_connections_at != null, .first_client_commit_at != null, has("first_client_commit_time")]')" "[true,true,true,true,false]"
  run stall 1070.5 n2 found
  is "core: methods_agree false adds one failure" "$(n) $(cw .methods_agree)" "1 false"
  if grep -q '^F=client write accounting: outage by longest gap' <<<"$out"; then ok "core: it names the two outage figures"; else bad "core: disagreement reason: $out"; fi
  run empty 1070.5 n2 found
  is "core: a log that cannot be analysed adds one failure" "$(n) $(cw '.error != null')" "1 true"
  if grep -q '^F=client write accounting failed closed: ' <<<"$out"; then ok "core: it says that it failed closed"; else bad "core: fail-closed reason: $out"; fi
  run dead 1070.5 n2 found
  is "core: a writer silent until END fails closed" "$(n) $(cw '.error // "" | test("silent")')" "1 true"
  run dead "" n2 found
  is "core: a missing END fails closed" "$(n) $(cw '.error != null')" "1 true"
  run clean 1070.5 n2 none
  is "core: promotion lines not found add one failure" "$(n) $(cw .promoted_at)" "1 null"
  if grep -q '^F=promotion log lines of n2 not found' <<<"$out"; then ok "core: it names the node"; else bad "core: promotion reason: $out"; fi
  run clean 1070.5 n1 none
  is "core: the same leader is no promotion, nothing is added" "$(n) $(cw '[.promoted_at, .first_client_commit_at]')" "0 [null,null]"
  run clean 1070.5 "" none
  is "core: no new leader is no promotion, nothing is added" "$(n) $(cw .promoted_at)" "0 null"
}

part_pgha() { # LIB
  local d out
  d=$(mktemp -d -p "$work")
  mkdir "$d/bin"
  printf '#!/usr/bin/env bash\necho $$ >"%s/psqlpid"\n: >"%s/started"\nexec sleep 30\n' "$d" "$d" >"$d/bin/psql"; chmod +x "$d/bin/psql"
  echo "APP_PASSWORD=stub" >"$d/.env"
  sed -n '/^# --- client writer/,/^# --- network partition helpers/p' "$1" >"$d/writer.sh"
  cat >"$d/run.sh" <<'RUN'
LAB_DIR=$1 PATH=$1/bin:$PATH NODES=(n1) FAILS=()
node_ip() { echo 127.0.0.1; }
. "$1/writer.sh"
psql_n() { printf '1\n2\n'; }
clock_note() { echo note; }
record_client_writes() { echo "RECORD=$3,$4,$5,$7,$8"; CW_JSON='{}'; }
# the writer gets time to notice that its psql was killed
pkill() { command pkill "$@"; sleep 1; }
start_writer
until [ -e "$1/started" ]; do sleep 0.1; done
stop_writer
echo "LOGGED=$(wc -l <"$WR_DIR/attempts")"
kill -0 "$(cat "$1/psqlpid")" 2>/dev/null && { echo LEAKED=yes; kill "$(cat "$1/psqlpid")"; } || echo LEAKED=no
printf '1001.0 1\n1002.0 2\n1003.0 3\n' >"$WR_DIR/acked"
WR_STOP=1004.0
writer_account n2 "" n1; echo "NOFAULT=$?,$CW_JSON,$WR_ACKED,$WR_MISSING,$WR_MISS_IDS"
echo "--"
writer_account n2 1001.5 n1; echo "FAULT=$?,$CW_JSON,$WR_ACKED,$WR_MISSING,${#FAILS[@]}"
rm -rf "${WR_DIR:?}"
RUN
  out=$(bash "$d/run.sh" "$d" 2>/dev/null)
  is "pgha: the attempt our stop interrupts is not logged" "$(sed -n 's/^LOGGED=//p' <<<"$out")" 0
  is "pgha: the stop ends the psql in flight" "$(sed -n 's/^LEAKED=//p' <<<"$out")" no
  is "pgha: without a fault epoch the acknowledged rows are checked and client_writes stays null" "$(sed -n 's/^NOFAULT=//p' <<<"$out")" "0,null,3,1,3"
  if sed '/^--$/q' <<<"$out" | grep -q '^RECORD='; then bad "pgha: accounting ran without a fault epoch"; else ok "pgha: without a fault epoch no accounting runs"; fi
  is "pgha: with one it runs, up to the writer's stop" "$(sed -n 's/^RECORD=//p' <<<"$out" | tail -n 1)" "1001.5,1004.0,0.5,n1,n2"
  is "pgha: and the same acknowledged rows are checked" "$(sed -n 's/^FAULT=//p' <<<"$out")" "0,{},3,1,0"
}

# leader-killed.sh and network-partition.sh against a stub adapter: the writer runs,
# then the inject fails before the fault, so writer_account must get no fault epoch
part_callers() { # LEADER_KILLED NETWORK_PARTITION
  local d out f name
  d=$(mktemp -d -p "$work")
  cat >"$d/lib.sh" <<'LIB'
NODES=(n1 n2) FAILS=() CW_JSON=null WR_DIR="" POLL_DIR="" T_INJECT=2026-01-01T00:00:00Z
WR_ACKED=3 WR_MISSING=0 WR_MISS_IDS="" WR_GAP=0.2
log() { :; }
now_ts() { echo 2026-01-01T00:00:00Z; }
sleep() { :; }
leader_name() { echo n1; }
timeline() { echo 3; }
boot_id() { echo boot; }
boot_id_retry() { echo boot; }
# no Patroni MainPID: leader-killed.sh stops there, before it freezes anything
rn() { :; }
vl() { :; }
start_poll() { POLL_DIR=$(mktemp -d -p "$D"); }
stop_poll() { :; }
poll_summary() { echo '{"samples":3,"dual_samples":0,"new_leader":"n1","new_first_writable":1}'; }
primary_gap_seconds() { echo 0; }
start_writer() { WR_DIR=$(mktemp -d -p "$D"); echo "1 1" >"$WR_DIR/acked"; }
stop_writer() { :; }
writer_table_create() { :; }
writer_table_drop() { :; }
writer_hook_start() { start_writer; }
writer_hook_cleanup() { :; }
writer_account() { echo "ACCOUNT=$1,$2,$3"; }
drops_now() { echo null; }
isolate_node() { return 1; }
clear_fault_tables() { :; }
wait_until() { return 0; }
cluster_healthy() { return 0; }
run_scenario() { inject || echo "INJECT=failed"; revert; echo "CW=$(jq -c .client_writes <<<"$EXTRA_JSON")"; }
LIB
  for f in "$1" "$2"; do
    name=$(basename "$f" .sh)
    cp "$f" "$d/$name.sh"
    out=$(D=$d bash "$d/$name.sh" 2>/dev/null)
    is "callers: $name hands over no fault epoch when the inject fails before the fault" "$(grep -E '^(INJECT|ACCOUNT|CW)=' <<<"$out" | paste -sd' ')" "INJECT=failed ACCOUNT=n1,,n1 CW=null"
  done
}

part_k8s() { # LIB
  local d out now end
  d=$(mktemp -d -p "$work")
  sed -n '/^client_writes_k8s() {/,/^}/p' "$1" >"$d/fn.sh"
  cat >"$d/run.sh" <<'RUN'
. "$1/fn.sh"
LOAD=x K8S_CLOCK_NOTE=note FAILS=() CW_JSON=stale
kc() { case "$*" in *printenv*) echo 0.5 ;; *attempts) date +%s.%N >"$D/read"; echo "1001 1002 7 ok" ;; *acked) echo "1002 7" ;; esac; }
psql_n() { echo 7; }
record_client_writes() { echo "RECORD=$3,$5,$7,$8"; echo "END=$4"; CW_JSON='{}'; }
client_writes_k8s "$2" n1 n2
echo "CW=$CW_JSON FAILS=${#FAILS[@]}"
RUN
  now=$(date +%s.%N)
  out=$(D=$d bash "$d/run.sh" "$d" 1001.5 2>&1)
  is "k8s: the accounting runs with the fault, the interval and both primaries" "$(sed -n 's/^RECORD=//p' <<<"$out")" "1001.5,0.5,n1,n2"
  end=$(sed -n 's/^END=//p' <<<"$out")
  if awk -v a="$now" -v b="${end:-0}" -v c="$(cat "$d/read")" 'BEGIN { exit !(b >= a && b <= c) }'; then ok "k8s: END is the time just before the log is read"; else bad "k8s: END '$end', started at $now, read at $(cat "$d/read")"; fi
  out=$(bash "$d/run.sh" "$d" "" 2>&1)
  is "k8s: without a fault epoch nothing runs and client_writes is null" "$out" "CW=null FAILS=0"
}

part_load() { # YAML
  local d first case_ table log want pid n0 _
  d=$(mktemp -d -p "$work")
  mkdir "$d/bin" "$d/w"
  printf '#!/usr/bin/env bash\ncase "$*" in *max*) echo "$TABLE_MAX" ;; esac\n' >"$d/bin/psql"; chmod +x "$d/bin/psql"
  awk '/^          args:/ { getline; on = 1; next } /^          env:/ { on = 0 } on { sub(/^ {14}/, ""); print }' "$1" | sed "s#/work/#$d/w/#g" >"$d/load.sh"
  for case_ in "10 - 11" "10 42 43" "50 42 51" "10 torn 43"; do
    read -r table log want <<<"$case_"
    rm -f "$d/w/attempts" "$d/w/acked"
    case $log in
      42) printf '1.0 2.0 9 ok\n2.0 3.0 42 err\n3.0 4.0 10 ok\n' >"$d/w/attempts" ;;
      torn) printf '1.0 2.0 42 err\n1797517464' >"$d/w/attempts" ;;
    esac
    touch "$d/w/attempts"
    n0=$(wc -l <"$d/w/attempts")
    TABLE_MAX=$table PATH=$d/bin:$PATH timeout 20 bash "$d/load.sh" >/dev/null 2>&1 &
    pid=$!
    for _ in $(seq 100); do [ "$(wc -l <"$d/w/attempts")" -le "$n0" ] || break; sleep 0.1; done
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
    # the first attempt of this start is the first line it adds (after a torn line: the rest of it)
    first=$(awk -v n="$n0" 'NR == n + 1 { print $(NF - 1) }' "$d/w/attempts")
    is "load: highest id $table in the table, $log in the attempt log: starts at $want" "$first" "$want"
  done
}

run_part() { local p=part_$1; shift; PART_FAIL=0; "$p" "$@"; [ "$PART_FAIL" = 0 ] || fail=1; }
run_part core "$CORE"
run_part pgha "$PGHA"
run_part callers "$KILLED" "$PARTITION"
run_part k8s "$K8S"
run_part load "$LOADYAML"

# mutant PART FILE OLD NEW NAME: PART must fail on a copy of FILE with OLD replaced by NEW
mutant() {
  local part=$1 file=$2 m
  PART_FAIL=0
  m=$work/mutant/$(basename "$file")
  mkdir -p "$work/mutant"
  if ! python3 -I - "$file" "$m" "$3" "$4" <<'PY'
import sys
text = open(sys.argv[1], encoding="utf-8").read()
n = text.count(sys.argv[3])
if n != 1:
    sys.exit(f"snippet found {n} times, want 1")
open(sys.argv[2], "w", encoding="utf-8").write(text.replace(sys.argv[3], sys.argv[4]))
PY
  then echo "FAIL mutation not applied: $5"; fail=1; return; fi
  case $(basename "$file") in
    leader-killed.sh) "part_$part" "$m" "$PARTITION" >/dev/null ;;
    network-partition.sh) "part_$part" "$KILLED" "$m" >/dev/null ;;
    *) "part_$part" "$m" >/dev/null ;;
  esac
  if [ "$PART_FAIL" = 1 ]; then echo "killed   $5"; else echo "SURVIVED $5"; fail=1; fi
}
mutant core "$CORE" 'FAILS+=("client write accounting: outage by' 'IGNORED+=("client write accounting: outage by' "disagreeing methods do not fail the run"
mutant core "$CORE" 'FAILS+=("client write accounting failed closed' 'IGNORED+=("client write accounting failed closed' "a failed-closed analysis does not fail the run"
mutant core "$CORE" '|| FAILS+=("promotion log lines' '|| IGNORED+=("promotion log lines' "missing promotion lines do not fail the run"
mutant core "$CORE" 'if [ -n "$new" ] && [ "$new" != "$old" ]; then' 'if [ -n "$new" ]; then' "the same leader counts as a promotion"
mutant core "$CORE" '--end "$end"' '--end "$fault"' "END is not handed to the analysis"
mutant pgha "$PGHA" 'kill -STOP "$WR_PID" 2>/dev/null; ' '' "the writer logs the attempt we interrupt"
mutant pgha "$PGHA" 'pkill -P "$WR_PID" 2>/dev/null; ' '' "the psql in flight outlives the stop"
mutant pgha "$PGHA" '  [ -n "$fault" ] || return 0' '' "pgha accounting without a fault epoch"
mutant pgha "$PGHA" '"$fault" "$WR_STOP" "$WRITER_SAMPLING_INTERVAL"' '"$fault" "$fault" "$WRITER_SAMPLING_INTERVAL"' "pgha END is not the writer's stop"
mutant callers "$KILLED" 'writer_account "$nl" "$FREEZE_EPOCH"' 'writer_account "$nl" "${FREEZE_EPOCH:-0}"' "leader-killed accounts from fault 0"
mutant callers "$PARTITION" 'writer_account "$nl" "${PART_EPOCH:-}"' 'writer_account "$nl" "${PART_EPOCH:-0}"' "network-partition accounts from fault 0"
mutant k8s "$K8S" '  [ -n "$fault" ] || return 0' '' "k8s accounting without a fault epoch"
mutant k8s "$K8S" '  end=$(date +%s.%N)' '  end=$fault' "k8s END is not the read time"
mutant load "$LOADYAML" 'if [ "${j:-0}" -gt "$i" ]; then i=$j; fi' ':' "the load client reuses the ids of failed attempts"
mutant load "$LOADYAML" 'if [ "${j:-0}" -gt "$i" ]; then i=$j; fi' 'i=${j:-$i}' "the load client ignores the table's highest id"
mutant load "$LOADYAML" "cut -s -d' '" "cut -d' '" "a torn line is read as an id"
exit "$fail"
