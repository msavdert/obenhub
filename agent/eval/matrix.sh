#!/usr/bin/env bash
# The full L2 matrix (ADR 0012, roadmap L2): 15 executions of run.sh one after the other, repeat 1 of the five
# scenarios, then repeat 2, then repeat 3. Detached start, one `opwith` for the whole matrix:
#
#   setsid nohup opwith obenhub-llm agent/eval/matrix.sh >"$RUNS_DIR/matrix.log" 2>&1 &
#
# Stops cleanly (the lab is reverted by the scenario's own revert) when an execution fails (run.sh exits non-zero:
# the scenario did not pass or the main checkout is not clean), when 3 or more runs, or all, of an execution have no usable
# Holmes output or judge verdict, when the next execution could take total model spend above SPEND_LIMIT, when
# RUNS_DIR/STOP exists, or on TERM. Executions with rows of this ROUND in results.jsonl are skipped, so a restart resumes.
# Total spend = SPEND_BASELINE (spent before this file's rows existed: smoke tests and pilots, USD) + agent and judge
# cost of every line of results.jsonl. The next execution is started only when spend plus 1.5 times the dearest
# execution so far (at least 1 USD) stays within the limit. The role, the proxy and the password file stay: the
# cleanup is a separate step.
# Narrowed 2026-12-21 after the first three executions (owner: limited API budget): repeat 1 runs all three
# models, repeats 2 and 3 only MODELS_LATER (Opus was 72% of the agent cost). HOLD is 300 s: the first three ran
# with 720 s, which kept the pgBackRest backups paused by checkpoint-pressure, slot-retaining-wal and
# archiver-failing past the lab's 780 s backup age limit (slot-retaining-wal r1 stopped on PgBackRestBackupStale);
# the six runs of an execution needed about 3 minutes after detection.
# Environment (defaults): SPEND_LIMIT (20), SPEND_BASELINE (1.6), RUNS_DIR (~/work/obenhub-runs/l2), HOLD (300),
# ROUND (l2; a new round also needs its own RUNS_DIR or a RUN_SUFFIX, run directories are not named after the round),
# SCENARIOS (the five of the first round), REPEATS (1 2 3), both space-separated,
# MODELS_FIRST (all three), MODELS_LATER (claude-haiku-5-5 claude-sonnet-5-5), and those of run.sh.
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
RUNS_DIR=${RUNS_DIR:-$HOME/work/obenhub-runs/l2}
export RUNS_DIR
SPEND_LIMIT=${SPEND_LIMIT:-20}
SPEND_BASELINE=${SPEND_BASELINE:-1.6}
RESULTS=$HERE/results.jsonl
read -r -a SCENARIOS <<<"${SCENARIOS:-sequence-near-exhaustion checkpoint-pressure slot-retaining-wal archiver-failing autovacuum-off}"
read -r -a REPEATS <<<"${REPEATS:-1 2 3}"
TOTAL=$((${#SCENARIOS[@]} * ${#REPEATS[@]}))
export HOLD=${HOLD:-300}
export ROUND=${ROUND:-l2}
MODELS_FIRST=${MODELS_FIRST:-claude-haiku-5-5 claude-sonnet-5-5 claude-opus-5-5}
MODELS_LATER=${MODELS_LATER:-claude-haiku-5-5 claude-sonnet-5-5}

say() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
[ -n "${ANTHROPIC_API_KEY:-}" ] || { say "ANTHROPIC_API_KEY is not set (run under opwith obenhub-llm)"; exit 1; }
mkdir -p "$RUNS_DIR" || exit 1
PIDFILE=$RUNS_DIR/matrix.pid
if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then say "a matrix is already running (pid $(cat "$PIDFILE"))"; exit 1; fi
echo $$ >"$PIDFILE"
trap 'rm -f "${PIDFILE:?}"' EXIT

CHILD=""
on_term() { say "TERM: stopping run.sh (pid ${CHILD:-none}), its scenario reverts itself"; [ -n "$CHILD" ] && kill "$CHILD" 2>/dev/null && wait "$CHILD" 2>/dev/null; exit 143; }
trap on_term TERM INT

[ -e "$RESULTS" ] || : >"$RESULTS"
spent() { jq -s '[.[] | (.cost_usd // 0) + (.judge_cost_usd // 0)] | add // 0' "$RESULTS"; }
dearest() { jq -s 'group_by(.execution) | map(map((.cost_usd // 0) + (.judge_cost_usd // 0)) | add) | max // 0' "$RESULTS"; }
done_already() { [ "$(jq -s --arg round "$ROUND" --arg s "$1" --argjson r "$2" '[.[] | select(.scenario == $s and .repeat == $r and (.round // "l2") == $round)] | length' "$RESULTS")" -gt 0 ]; }
over() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a > b) }'; }

say "matrix start, pid $$, limit ${SPEND_LIMIT} USD, baseline ${SPEND_BASELINE} USD, results $RESULTS"
n=0
for r in "${REPEATS[@]}"; do
  for s in "${SCENARIOS[@]}"; do
    n=$((n + 1))
    if done_already "$s" "$r"; then say "[$n/$TOTAL] $s r$r: already in results.jsonl, skipped"; continue; fi
    if [ -e "$RUNS_DIR/STOP" ]; then say "STOP file found, stopping before $s r$r"; exit 0; fi
    sp=$(awk -v b="$SPEND_BASELINE" -v s="$(spent)" 'BEGIN { printf "%.4f", b + s }')
    est=$(awk -v d="$(dearest)" 'BEGIN { e = 1.5 * d; if (e < 1) e = 1; printf "%.4f", e }')
    if over "$(awk -v a="$sp" -v b="$est" 'BEGIN { printf "%.4f", a + b }')" "$SPEND_LIMIT"; then
      say "spend $sp USD plus estimate $est USD for the next execution is over $SPEND_LIMIT USD: stopping before $s r$r"; exit 0
    fi
    say "[$n/$TOTAL] $s r$r: start (spent $sp USD, estimate $est USD)"
    if [ "$r" -eq 1 ]; then m=$MODELS_FIRST; else m=$MODELS_LATER; fi
    MODELS=$m bash "$HERE/run.sh" "$s" "$r" &
    CHILD=$!
    wait "$CHILD"; rc=$?
    CHILD=""
    say "[$n/$TOTAL] $s r$r: run.sh exit $rc"
    if [ "$rc" -ne 0 ]; then say "FAILED: stopping, the lab was reverted by the scenario itself; see $RUNS_DIR/runs/$s-r$r/"; exit 1; fi
    bad=$(jq -s --arg round "$ROUND" --arg s "$s" --argjson r "$r" '[.[] | select(.scenario == $s and .repeat == $r and (.round // "l2") == $round and (.error != null or .judge_error != null or ((.holmes_exit // 0) != 0)))] | length' "$RESULTS")
    all=$(jq -s --arg round "$ROUND" --arg s "$s" --argjson r "$r" '[.[] | select(.scenario == $s and .repeat == $r and (.round // "l2") == $round)] | length' "$RESULTS")
    if [ "$bad" -ge 3 ] || [ "$bad" -eq "$all" ]; then say "FAILED: $bad of the runs of $s r$r have no usable output or verdict: stopping"; exit 1; fi
    say "[$n/$TOTAL] $s r$r: done, spent $(awk -v b="$SPEND_BASELINE" -v s="$(spent)" 'BEGIN { printf "%.2f", b + s }') USD"
  done
done
say "matrix complete, spent $(awk -v b="$SPEND_BASELINE" -v s="$(spent)" 'BEGIN { printf "%.2f", b + s }') USD"
