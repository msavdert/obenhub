#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2015,SC2329
# Test of lab/scenarios/guard.sh and run-suite.sh in a throwaway git repository:
# the dirty pathspec and the suite locks. No docker, no lab; takes a few seconds.
# Run it with `mise run lab:guard-test` (part of `mise run check`).
set -u

src="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work=$(mktemp -d)
FAILED=0
HELD=()
cleanup() {
  [ -n "${HOLDER:-}" ] && kill "$HOLDER" 2>/dev/null
  [ -n "${BGPID:-}" ] && kill "$BGPID" 2>/dev/null
  # holders of the per-lab tests wait for a file; end them with it
  touch "$work"/release.{oracle,slice1} 2>/dev/null
  [ "${#HELD[@]}" -eq 0 ] || wait "${HELD[@]}" 2>/dev/null
  rm -rf "$work"
}
trap cleanup EXIT

ok() { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; FAILED=1; }
check() { # description command...
  local d=$1; shift
  if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi
}
check_not() { # description command...
  local d=$1; shift
  if "$@" >/dev/null 2>&1; then bad "$d"; else ok "$d"; fi
}

repo=$work/repo
export SUITE_LOCK_FILE=$work/lock
mkdir -p "$repo/lab/scenarios" "$repo/lab/x/results" "$repo/lab/t/scenarios" "$repo/lab/a/b/results"
cp "$src/guard.sh" "$src/run-suite.sh" "$repo/lab/scenarios/"
echo '{}' >"$repo/lab/x/results/runs.jsonl"
echo '{}' >"$repo/lab/a/b/results/z"
echo a >"$repo/lab/tracked"
# fake lab "t": scenarios report what scenario_lock decided
cat >"$repo/lab/t/scenarios/who.sh" <<'EOF'
#!/usr/bin/env bash
. "$(dirname "$0")/../../scenarios/guard.sh"
scenario_lock; rc=$?
echo "rc=$rc suite=${SUITE_ID:-}" >"$WHO_OUT"
EOF
cat >"$repo/lab/t/scenarios/hold.sh" <<'EOF'
#!/usr/bin/env bash
until [ -e "$HOLD_RELEASE" ]; do sleep 0.1; done
EOF
cat >"$repo/lab/t/scenarios/bg.sh" <<'EOF'
#!/usr/bin/env bash
sleep 60 &
echo $! >"$BG_PID"
EOF
chmod +x "$repo"/lab/t/scenarios/*.sh "$repo/lab/scenarios/run-suite.sh"
git -C "$repo" init -q
git -C "$repo" add -A
git -C "$repo" -c user.name=t -c user.email=t@t commit -qm init

# in_repo CMD: run CMD in a fresh bash with guard.sh sourced
in_repo() { bash -c '. "$1/lab/scenarios/guard.sh"; shift; eval "$*"' _ "$repo" "$@"; }

echo "--- dirty pathspec"
check "clean tree is clean" in_repo '[ -z "$(dirty_paths)" ] && [ "$(git_dirty)" = false ]'
echo '{"a":1}' >>"$repo/lab/x/results/runs.jsonl"
echo '{}' >"$repo/lab/x/results/new.jsonl"
check "modified and new files in lab/<lab>/results/ are ignored" in_repo '[ -z "$(dirty_paths)" ] && [ "$(git_dirty)" = false ]'
echo x >>"$repo/lab/a/b/results/z"
check "results/ under a deeper directory is dirty" in_repo '[ "$(git_dirty)" = true ]'
git -C "$repo" checkout -q -- lab/a/b/results/z
echo x >"$repo/lab/a/b/results/new"
check "untracked file in a deeper results/ is dirty" in_repo '[ "$(git_dirty)" = true ]'
rm "$repo/lab/a/b/results/new"
echo x >>"$repo/lab/tracked"
check "modified tracked file is dirty" in_repo '[ "$(git_dirty)" = true ] && dirty_paths | grep -q tracked'
git -C "$repo" checkout -q -- lab/tracked
echo x >"$repo/lab/untracked"
check "untracked file is dirty" in_repo '[ "$(git_dirty)" = true ]'
rm "$repo/lab/untracked"
mkdir -p "$work/norepo/lab/scenarios"
cp "$src/guard.sh" "$work/norepo/lab/scenarios/"
check_not "a failing git status fails dirty_paths" bash -c '. "$1/lab/scenarios/guard.sh"; dirty_paths' _ "$work/norepo"
check "a failing git status reads as dirty in git_dirty" bash -c '. "$1/lab/scenarios/guard.sh"; [ "$(git_dirty)" = true ]' _ "$work/norepo"

echo "--- lock"
# a smoke run holds the lock; a second taker is refused
bash -c '. "$1/lab/scenarios/guard.sh"; scenario_lock && exec sleep 30' _ "$repo" &
HOLDER=$!
until [ -s "$SUITE_LOCK_FILE" ]; do sleep 0.1; done
check "lock file names the smoke holder" grep -q '^smoke ' "$SUITE_LOCK_FILE"
check_not "second taker is refused" in_repo 'scenario_lock'
check_not "second run-suite is refused" "$repo/lab/scenarios/run-suite.sh" t who
kill "$HOLDER"; wait "$HOLDER" 2>/dev/null; HOLDER=
check "lock is free after the holder exits" in_repo '! lock_taken'

# a suite runs a scenario that asks scenario_lock
export WHO_OUT=$work/who
"$repo/lab/scenarios/run-suite.sh" t who >"$work/suite.out" 2>&1
check "scenario in a suite keeps the SUITE_ID (matching content, ancestor pid)" grep -Eq '^rc=0 suite=t-[0-9]{8}T[0-9]{6}Z-' "$WHO_OUT"
check "lock is free after the suite" in_repo '! lock_taken'
SUITE_ID=stale in_repo 'scenario_lock; [ -z "$SUITE_ID" ]' && ok "stale SUITE_ID with a free lock becomes a smoke run (suite cleared)" || bad "stale SUITE_ID with a free lock becomes a smoke run"

# a suite holds the lock while a scenario waits; probes from outside it
export HOLD_RELEASE=$work/release
"$repo/lab/scenarios/run-suite.sh" t hold >"$work/suite2.out" 2>&1 &
SUITE=$!
until grep -q '^t-' "$SUITE_LOCK_FILE" 2>/dev/null; do sleep 0.1; done
id=$(cut -d' ' -f1 "$SUITE_LOCK_FILE")
check_not "stale SUITE_ID is refused while a suite holds the lock" env SUITE_ID=t-stale bash -c '. "$1/lab/scenarios/guard.sh"; scenario_lock' _ "$repo"
check_not "the real SUITE_ID is refused from a process that is not a descendant of the suite" env SUITE_ID="$id" bash -c '. "$1/lab/scenarios/guard.sh"; scenario_lock' _ "$repo"
check_not "no SUITE_ID is refused while a suite holds the lock" in_repo 'scenario_lock'
touch "$HOLD_RELEASE"
wait "$SUITE"
check "suite finished cleanly" test $? -eq 0
check "lock is free after the second suite" in_repo '! lock_taken'

# fd 9 must not reach background children of a scenario
export BG_PID=$work/bgpid
"$repo/lab/scenarios/run-suite.sh" t bg >"$work/suite3.out" 2>&1
BGPID=$(cat "$BG_PID")
check "background child of a scenario is still running" kill -0 "$BGPID"
check "background child of a scenario does not keep the suite lock" in_repo '! lock_taken'

# a symlink at the lock path is refused and its target is not written
echo keep >"$work/target"
ln -s "$work/target" "$work/linklock"
check_not "lock_acquire refuses a symlinked lock path" env SUITE_LOCK_FILE="$work/linklock" bash -c '. "$1/lab/scenarios/guard.sh"; lock_acquire smoke' _ "$repo"
check_not "scenario_lock refuses a symlinked lock path" env SUITE_LOCK_FILE="$work/linklock" bash -c '. "$1/lab/scenarios/guard.sh"; scenario_lock' _ "$repo"
check "a symlinked lock path reads as taken" env SUITE_LOCK_FILE="$work/linklock" bash -c '. "$1/lab/scenarios/guard.sh"; lock_taken' _ "$repo"
check "the symlink target is untouched" test "$(cat "$work/target")" = keep

# a symlinked lock path whose target names the suite id and a live ancestor pid must not be trusted
echo "t-fake $$" >"$work/target"
check_not "suite_trusted refuses a symlinked lock path" env SUITE_LOCK_FILE="$work/linklock" bash -c '. "$1/lab/scenarios/guard.sh"; suite_trusted t-fake' _ "$repo"
check_not "scenario_lock does not return 0 through a symlinked lock path" env SUITE_ID=t-fake SUITE_LOCK_FILE="$work/linklock" bash -c '. "$1/lab/scenarios/guard.sh"; scenario_lock' _ "$repo"

# an unusable (not symlink) lock path fails closed
nolock=$work/nodir/lock
check "lock_taken reads an unopenable lock file as taken" env SUITE_LOCK_FILE="$nolock" bash -c '. "$1/lab/scenarios/guard.sh"; lock_taken' _ "$repo"
check_not "scenario_lock refuses an unopenable lock file" env SUITE_LOCK_FILE="$nolock" bash -c '. "$1/lab/scenarios/guard.sh"; scenario_lock' _ "$repo"
check_not "lock_acquire fails on an unopenable lock file" env SUITE_LOCK_FILE="$nolock" bash -c '. "$1/lab/scenarios/guard.sh"; lock_acquire smoke' _ "$repo"
env SUITE_LOCK_FILE="$nolock" bash -c '. "$1/lab/scenarios/guard.sh"; scenario_lock' _ "$repo" >/dev/null 2>&1; rc=$?
[ "$rc" = 3 ] && ok "scenario_lock returns 3 on an unopenable lock file" || bad "scenario_lock returns 3 on an unopenable lock file (got $rc)"

# the default path must not depend on XDG_RUNTIME_DIR
default_path() { env -u SUITE_LOCK_FILE "$@" bash -c '. "$1/lab/scenarios/guard.sh"; echo "$SUITE_LOCK_FILE"' _ "$repo"; }
p1=$(default_path -u XDG_RUNTIME_DIR)
p2=$(default_path XDG_RUNTIME_DIR="$work")  # an existing writable dir: any variant that honours the variable differs
[ -n "$p1" ] && [ "$p1" = "$p2" ] && ok "default lock path ignores XDG_RUNTIME_DIR ($p1)" || bad "default lock path differs: '$p1' vs '$p2'"

# a failing id must not abort a caller under set -e; the /tmp path is used
mkdir -p "$work/stubbin"
printf '#!/bin/sh\nexit 1\n' >"$work/stubbin/id"
chmod +x "$work/stubbin/id"
p3=$(env -u SUITE_LOCK_FILE PATH="$work/stubbin:$PATH" bash -c 'set -e; . "$1/lab/scenarios/guard.sh"; echo "$SUITE_LOCK_FILE"' _ "$repo" 2>/dev/null)
[ "$p3" = /tmp/obenhub-lab-suite.lock ] && ok "failing id under set -e resolves the /tmp path" || bad "failing id under set -e: got '$p3'"

echo "--- lock per lab"
# A second throwaway tree without the SUITE_LOCK_FILE override. Its copy of
# guard.sh has the two lock directories moved under $work, so the lab rule runs
# as shipped and the real lock files are never opened.
own=$work/own
rt=$work/run/$(id -u)
mkdir -p "$rt" "$work/tmp" "$own/lab/scenarios" "$own/lab/oracle/scripts"
sed -e "s#/run/user/#$work/run/#" -e "s#GUARD_LOCK_DIR=/tmp\$#GUARD_LOCK_DIR=$work/tmp#" "$src/guard.sh" >"$own/lab/scenarios/guard.sh"
cp "$src/run-suite.sh" "$src/lib-core.sh" "$own/lab/scenarios/"
# fake labs under real names: a scenario goes through run_scenario of
# lib-core.sh and stops in the pre-flight, after the lock
for lab in oracle slice1 stage3; do
  mkdir -p "$own/lab/$lab/scenarios"
  cat >"$own/lab/$lab/scenarios/lib.sh" <<'EOF'
LAB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$LAB_DIR/../scenarios/lib-core.sh"
precondition() {
  trap - EXIT
  echo "suite=$SUITE_ID lock=$SUITE_LOCK_FILE" >"$WHO_OUT"
  if [ -n "${GATE_FILE:-}" ]; then until [ -e "$GATE_FILE" ]; do sleep 0.1; done; fi
  exit 0
}
EOF
  printf '#!/usr/bin/env bash\n. "$(dirname "$0")/lib.sh"\nrun_scenario who\n' >"$own/lab/$lab/scenarios/who.sh"
  chmod +x "$own/lab/$lab/scenarios/who.sh"
done
# restore-roles.sh as shipped, without the Oracle adapter: rn is defined, so it
# loads none, and its direct-run block reports the lock instead of the pair
cp "$src/../oracle/scripts/restore-roles.sh" "$own/lab/oracle/scripts/"
cat >"$own/run-restore.sh" <<'EOF'
#!/usr/bin/env bash
top="$(cd "$(dirname "$0")" && pwd)"
. "$top/lab/scenarios/guard.sh"
rn() { return 1; }
body=$(sed -e 's/"\${BASH_SOURCE\[0\]}" = "\$0"/1 = 1/' -e 's/^      restore_and_wait ;;$/      echo "took $SUITE_LOCK_FILE" ;;/' "$top/lab/oracle/scripts/restore-roles.sh")
grep -q 'echo "took' <<<"$body" || exit 9
eval "$body"
EOF
git -C "$own" init -q
git -C "$own" add -A
git -C "$own" -c user.name=t -c user.email=t@t commit -qm init

shared=$rt/obenhub-lab-suite.lock
oracle=$rt/obenhub-oracle-lab-suite.lock
# own_sh CMD: fresh bash with the second tree's guard.sh, no override
own_sh() { env -u SUITE_LOCK_FILE bash -c '. "$1/lab/scenarios/guard.sh"; shift; eval "$*"' _ "$own" "$@"; }
# suite LAB: run the fake suite of LAB; smoke LAB: its scenario on its own
suite() { env -u SUITE_LOCK_FILE -u GATE_FILE WHO_OUT="$work/who.$1" "$own/lab/scenarios/run-suite.sh" "$1" who; }
smoke() { env -u SUITE_LOCK_FILE -u SUITE_ID -u GATE_FILE WHO_OUT="$work/who.$1" "$own/lab/$1/scenarios/who.sh"; }
# hold suite|smoke LAB: start one in the background and wait until it is inside
hold() {
  local script=("$own/lab/$2/scenarios/who.sh")
  [ "$1" = smoke ] || script=("$own/lab/scenarios/run-suite.sh" "$2" who)
  rm -f "$work/release.$2" "$work/held.$2"
  env -u SUITE_LOCK_FILE -u SUITE_ID GATE_FILE="$work/release.$2" WHO_OUT="$work/held.$2" "${script[@]}" >"$work/hold.$2.out" 2>&1 &
  local pid=$!
  eval "PID_$2=$pid"
  HELD+=("$pid")
  until [ -s "$work/held.$2" ] || ! kill -0 "$pid" 2>/dev/null; do sleep 0.1; done
}
release() { # LAB: let the holder end; status is its own
  local pid
  eval "pid=\$PID_$1"
  touch "$work/release.$1"
  wait "$pid"
}
held() { grep -Eq "$2" "$work/held.$1"; } # LAB PATTERN
restore() { env -u SUITE_LOCK_FILE bash "$own/run-restore.sh"; }
restore_refused() { local rc; restore; rc=$?; [ "$rc" = 3 ]; }

# the copy must resolve under $work before anything takes a lock
# shellcheck disable=SC2016
paths=$(own_sh 'echo "$SUITE_LOCK_FILE"; lock_for_lab oracle; echo "$SUITE_LOCK_FILE"')
if [ "$(grep -c "^$work/" <<<"$paths")" != 2 ]; then
  bad "the test copy of guard.sh keeps its locks in the scratch directory: $paths"
else
  check "oracle has its own lock file, the default is the shared one" test "$paths" = "$shared"$'\n'"$oracle"
  for lab in slice1 stage3 pgha k8s managed adb; do
    check "lock_for_lab $lab is the shared file, also after oracle" own_sh "lock_for_lab oracle; lock_for_lab $lab; [ \"\$SUITE_LOCK_FILE\" = '$shared' ]"
  done
  check "sourcing guard.sh again is not taken for an override" own_sh ". '$own/lab/scenarios/guard.sh'; lock_for_lab oracle; [ \"\$SUITE_LOCK_FILE\" = '$oracle' ]"
  check "the chosen lock file is not exported to children" own_sh 'lock_for_lab oracle; ! env | grep -q ^SUITE_LOCK_FILE='
  check "an empty exported SUITE_LOCK_FILE is no override and is not exported on" env SUITE_LOCK_FILE= bash -c '. "$1/lab/scenarios/guard.sh"; lock_for_lab oracle; [ "$SUITE_LOCK_FILE" = "$2" ] && ! env | grep -q ^SUITE_LOCK_FILE=' _ "$own" "$oracle"
  check "an override from the environment wins for every lab" env SUITE_LOCK_FILE="$work/given" bash -c '. "$1/lab/scenarios/guard.sh"; lock_for_lab oracle; [ "$SUITE_LOCK_FILE" = "$2" ] && lock_for_lab slice1 && [ "$SUITE_LOCK_FILE" = "$2" ]' _ "$own" "$work/given"

  # the oracle suite and a suite of another lab, at the same time
  hold suite oracle
  check "a scenario of an oracle suite keeps SUITE_ID and sees the oracle lock" held oracle "^suite=oracle-[0-9]{8}T.* lock=$oracle\$"
  hold suite slice1
  check "a slice1 suite starts beside an oracle suite" held slice1 "^suite=slice1-[0-9]{8}T.* lock=$shared\$"
  check "both locks name their suite" bash -c 'grep -q "^oracle-" "$1" && grep -q "^slice1-" "$2"' _ "$oracle" "$shared"
  check_not "a second oracle suite is refused" suite oracle
  check_not "a single oracle scenario is refused during an oracle suite" smoke oracle
  check "restore-roles.sh is refused during an oracle suite" restore_refused
  check_not "a stage3 suite is refused during a slice1 suite" suite stage3
  check_not "a single stage3 scenario is refused during a slice1 suite" smoke stage3
  check "the oracle suite ends cleanly" release oracle
  check "a single oracle scenario runs beside a slice1 suite" smoke oracle
  check "the slice1 suite ends cleanly" release slice1
  check "the stage3 suite starts once the slice1 suite is over" suite stage3
  check "a single stage3 scenario starts too" smoke stage3

  # a single scenario holds the lock: the other direction
  hold smoke oracle
  check "a single oracle scenario is a smoke run on the oracle lock" held oracle "^suite= lock=$oracle\$"
  check_not "an oracle suite is refused during a single oracle scenario" suite oracle
  check_not "a second single oracle scenario is refused" smoke oracle
  check "a slice1 suite runs beside a single oracle scenario" suite slice1
  release oracle
  hold smoke slice1
  check_not "a stage3 suite is refused during a single slice1 scenario" suite stage3
  check "an oracle suite runs beside a single slice1 scenario" suite oracle
  check "restore-roles.sh takes the oracle lock beside a slice1 run" bash -c 'grep -qx "took $1" <<<"$2"' _ "$oracle" "$(restore 2>&1)"
  release slice1
fi

echo "--- planned incident"
in_repo 'PLANNED_RESULTS=/x; scenario_lock && grep -Eq "^planned [0-9]+$" "$SUITE_LOCK_FILE"' && ok "a planned run writes its word into the lock file" || bad "a planned run writes its word into the lock file"
in_repo 'PLANNED_RESULTS=; scenario_lock && grep -Eq "^smoke [0-9]+$" "$SUITE_LOCK_FILE"' && ok "an empty PLANNED_RESULTS is a smoke run" || bad "an empty PLANNED_RESULTS is a smoke run"
results_of() { env "$@" bash -c 'RESULTS=/lab/runs.jsonl; . "$1/lib-core.sh"; echo "$RESULTS"' _ "$src"; }
check "a planned run has its record elsewhere" test "$(results_of PLANNED_RESULTS="$work/p.jsonl")" = "$work/p.jsonl"
check "an empty PLANNED_RESULTS changes nothing" test "$(results_of PLANNED_RESULTS=)" = /lab/runs.jsonl
check_not "a planned run cannot write where it has no file" results_of PLANNED_RESULTS="$work"
touch "$work/evidence"
check_not "a planned run cannot write into the lab's file" env PLANNED_RESULTS="$work/evidence" bash -c 'RESULTS=$2; . "$1/lib-core.sh"' _ "$src" "$work/evidence"
# slice1's precondition with Acme's database there: only a planned run goes on
acme_check=$(grep -m1 'orders_prod.*PRE_ERR=' "$src/../slice1/scenarios/lib.sh")
beside_acme() { env "$@" bash -c "psql_quiet() { echo 1; }; f() { $acme_check; }; f"; }
check "the check for Acme's database is found" test -n "$acme_check"
check "a planned slice1 scenario starts beside Acme" beside_acme PLANNED_RESULTS=/x
check_not "an ordinary one does not" beside_acme -u PLANNED_RESULTS
check_not "nor one with an empty PLANNED_RESULTS" beside_acme PLANNED_RESULTS=
check "any other run has it in the lab's file" test "$(results_of -u PLANNED_RESULTS)" = /lab/runs.jsonl
# the hold is known when the pre-flight starts; HOLD_AFTER_DETECT=60 is what a scenario sets itself
hold_of() { env -u PLANNED_RESULTS "$@" bash -c 'RESULTS=/lab/runs.jsonl LAB_DIR=/lab/slice1; . "$1/lib-core.sh"; HOLD_AFTER_DETECT=60
  precondition() { trap - EXIT; echo "$HOLD_AFTER_DETECT"; exit 0; }; run_scenario x' _ "$src"; }
check "a planned run has the hold it is given" test "$(hold_of PLANNED_RESULTS="$work/p.jsonl" PLANNED_HOLD=600)" = 600
check "without one it has the scenario's" test "$(hold_of PLANNED_RESULTS="$work/p.jsonl")" = 60
check "PLANNED_HOLD alone changes nothing" test "$(hold_of PLANNED_HOLD=600)" = 60
rm -f "$WHO_OUT"
PLANNED_RESULTS=/x "$repo/lab/scenarios/run-suite.sh" t who >"$work/suite.out" 2>&1 && bad "run-suite with PLANNED_RESULTS is refused" \
  || { grep -q 'PLANNED_RESULTS is set' "$work/suite.out" && [ ! -e "$WHO_OUT" ] && ok "run-suite with PLANNED_RESULTS is refused" || bad "run-suite with PLANNED_RESULTS: $(cat "$work/suite.out")"; }

echo "--- timing overrides"
timing=$(bash -c '. "$1/lab/scenarios/guard.sh"; echo "$SUITE_TIMING_VARS"' _ "$repo")
rm -f "$WHO_OUT"
for v in $timing; do
  if env "$v=60" "$repo/lab/scenarios/run-suite.sh" t who >"$work/suite.out" 2>&1; then
    bad "run-suite with $v set is refused"
  else
    grep -q "refusing to start: $v is set" "$work/suite.out" && [ ! -e "$WHO_OUT" ] \
      && ok "run-suite with $v set is refused" || bad "run-suite with $v set: $(cat "$work/suite.out")"
  fi
done
env CONTROL_SECONDS= "$repo/lab/scenarios/run-suite.sh" t who >/dev/null 2>&1 \
  && bad "an empty CONTROL_SECONDS is refused too" || ok "an empty CONTROL_SECONDS is refused too"
# every ${NAME:-default} timing knob under lab/ is refused or named here as not one
# (RR_HOOK_SECONDS is a measured duration restore-roles.sh records, not a knob; PLANNED_HOLD counts in a planned run only)
not_timing=" STANDBY_OF_WAIT REMOTE_TIMEOUT RESTORE_TIMEOUT REINSTATE_WAIT FSFO_ENABLE_WAIT S_HOLD SECONDS_DOWN WAIT_S NET_DEADLINE HOLDER CLUSTER_READY_TIMEOUT CNPG_WEBHOOK_TIMEOUT RR_HOOK_SECONDS PLANNED_HOLD "
unlisted=$(grep -rhoE '\$\{[A-Z_]*(SECONDS|TIMEOUT|DEADLINE|WAIT|HOLD)[A-Z_]*:-' "$src/.." --include='*.sh' \
  | sed 's/^\${//; s/:-$//' | sort -u | while read -r n; do
      case " $timing $not_timing" in *" $n "*) ;; *) echo "$n" ;; esac
    done)
[ -z "$unlisted" ] && ok "every timing knob under lab/ is classified" \
  || bad "timing knobs neither in SUITE_TIMING_VARS nor in not_timing: $unlisted"

[ "$FAILED" = 0 ] && echo "guard tests passed" || echo "guard tests FAILED"
exit "$FAILED"
