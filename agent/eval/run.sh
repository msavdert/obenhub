#!/usr/bin/env bash
# One scenario execution of the L2 evaluation (ADR 0012, roadmap L2): run a slice1 fault scenario from the
# main checkout with a hold, and while the fault is held run the agent runs (runners x models x arms; by default six
# HolmesGPT runs) one after the other in shuffled order, judge them and append one line each to
# agent/eval/results.jsonl. A runner is a program of agent/eval/runners/ (see runners/common.sh); an invalid run
# (run.json `invalid`) is written with its reason and never judged.
#
# usage: opwith obenhub-llm agent/eval/run.sh SCENARIO REPEAT
#
# SCENARIO is a script of lab/slice1/scenarios/ or scenarios/hard/. Its answer key may set `page:` (the expected
# alerts shown to the agent, comma separated; default all) and `question:` (instead of the prompt below; {since} is
# the time of the scenario's "symptom since HH:MM" line). A scenario with an empty EXPECT shows no alert, so the
# prompt is the question alone and the event arm is left out.
#
# Needs ANTHROPIC_API_KEY in the environment (the caller's one `opwith`), the slice1 lab up, the read-only role
# obenhub_agent and its proxy (agent/README.md), and a clean main checkout with no lab run active. The runners
# holmes, claude-code and agy also need the MCP servers (`agent/eval/mcp.sh up`); before each of their runs the role's
# backends are ended and the PostgreSQL one is restarted, and after each the backends are ended again. No run goes on
# after the hold: its time limit is HOLMES_TIMEOUT or what is left of the hold, whichever is less (a run cut there is
# invalid, and its cost may be unknown). Every wanted runner is checked (version, image, agy's login) before the scenario starts.
# Environment (defaults): HOLD (300 s, the hold of the fault after detection; 720 s outlived the lab's 780 s
# backup age limit for the backup-pausing scenarios), DB_NAME (app, the database the
# agent's SQL toolset connects to: the lab's sequence and table scenarios live there, a connection to postgres
# cannot see them), MAIN (~/work/obenhub, where the
# scenario runs), RUNS_DIR (~/work/obenhub-runs/l2: raw outputs, scenario rows, DB password file),
# DB_PASS_FILE (RUNS_DIR/agent-db.pass), AM (Alertmanager, http://127.0.0.1:19093), HOLMES_TIMEOUT (600 s a run,
# every runner), MAX_STEPS (25), RUNNERS (space-separated, holmes-native by default), EFFORT (unset: medium,
# except holmes-native, which sends none, as the rounds before the runners did), CLAUDE_AUTH (api, or
# subscription: the claude-code runner uses the person's own login on the host), JUDGE_AUTH (the same two for the
# judge), MODELS (space-separated, all
# three by default), ARMS (space-separated, "tools event" by default),
# RUN_SUFFIX (appended to the run directory name, for a rerun of an execution that already has one),
# ROUND (l2, written to every row: the summary prints one table per round, so runs made after the lab's telemetry
# changed are not averaged with the earlier ones).
set -uo pipefail

SCENARIO=${1:?usage: run.sh SCENARIO REPEAT}
REPEAT=${2:?usage: run.sh SCENARIO REPEAT}
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
WT=$(cd "$HERE/../.." && pwd)
# shellcheck source=agent/eval/runlib.sh
. "$HERE/runlib.sh"
HOLD=${HOLD:-300}
MAIN=${MAIN:-$HOME/work/obenhub}
RUNS_DIR=${RUNS_DIR:-$HOME/work/obenhub-runs/l2}
DB_PASS_FILE=${DB_PASS_FILE:-$RUNS_DIR/agent-db.pass}
DB_NAME=${DB_NAME:-app}
AM=${AM:-http://127.0.0.1:19093}
HOLMES_TIMEOUT=${HOLMES_TIMEOUT:-600}
ROUND=${ROUND:-l2}
read -r -a MODELS <<<"${MODELS:-claude-haiku-5-5 claude-sonnet-5-5 claude-opus-5-5}"
[ "${#MODELS[@]}" -gt 0 ] || { echo "MODELS is empty" >&2; exit 1; }
read -r -a ARMS <<<"${ARMS:-tools event}"
for a in "${ARMS[@]}"; do case $a in tools | event) ;; *) echo "unknown arm: $a" >&2; exit 1 ;; esac; done
[ "${#ARMS[@]}" -gt 0 ] || { echo "ARMS is empty" >&2; exit 1; }
read -r -a RUNNERS <<<"${RUNNERS:-holmes-native}"
[ "${#RUNNERS[@]}" -gt 0 ] || { echo "RUNNERS is empty" >&2; exit 1; }
for x in "${RUNNERS[@]}"; do case $x in holmes-native | holmes | claude-code | agy) ;; *) echo "unknown runner: $x" >&2; exit 1 ;; esac; done
MAX_STEPS=${MAX_STEPS:-25}
PRIMARY=obenhub-slice1-pg-primary
KEY=$HERE/answers/$SCENARIO.yaml
RESULTS=$HERE/results.jsonl
LOCKS=("/run/user/$(id -u)/obenhub-lab-suite.lock" "/run/user/$(id -u)/obenhub-oracle-lab-suite.lock")
PROMPT="These alerts are firing in a PostgreSQL environment (JSON below). Investigate with the tools you have and name the root cause: which object or setting, why, with the evidence you used. Be brief."

die() { echo "run.sh: $*" >&2; exit 1; }
say() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }

[ -n "${ANTHROPIC_API_KEY:-}" ] || die "ANTHROPIC_API_KEY is not set (run under: opwith obenhub-llm $0 ...)"
SCRIPT=$(scenario_script "$MAIN" "$SCENARIO") || die "no scenario script $SCENARIO.sh in $MAIN/lab/slice1/scenarios or scenarios/hard"
[ -f "$KEY" ] || die "no answer key $KEY"
[ -f "$DB_PASS_FILE" ] || die "no $DB_PASS_FILE (create the read-only role first)"
[[ "$REPEAT" =~ ^[1-9][0-9]*$ ]] || die "REPEAT is a positive number without leading zeros"
[[ "$HOLD" =~ ^[0-9]+$ ]] || die "HOLD is a number of seconds"
[[ "$ROUND" =~ ^[a-z0-9-]+$ ]] || die "ROUND is lower-case letters, digits and - only"
python3 -I "$HERE/judge.py" --check || die "the judge cannot run"

# --- setup checks: nothing is started before all of them pass
[ -z "$(git -C "$MAIN" status --porcelain)" ] || die "$MAIN is not clean"
[ "$(git -C "$MAIN" rev-parse --abbrev-ref HEAD)" = main ] || die "$MAIN is not on main"
# the oracle lab's too: its suite writes results into the same checkout, which has to stay clean
for l in "${LOCKS[@]}"; do
  [ ! -e "$l" ] || flock -n "$l" true 2>/dev/null || die "the lab run lock $l is held"
done
for x in "${RUNNERS[@]}"; do
  for m in "${MODELS[@]}"; do
    preflight_runner "$x" "$m" "$(run_effort "$x" "${EFFORT:-}")" || die "runner $x cannot run"
    [ "$x" = agy ] || break
  done
done
export DB_PASS_FILE
[ "${RUNNERS[*]}" = holmes-native ] || RUNS_DIR=$RUNS_DIR DB_PASS_FILE=$DB_PASS_FILE bash "$HERE/mcp.sh" check >&2 \
  || die "the MCP servers are not as expected (agent/eval/mcp.sh up)"
POSTGRES_URL="postgresql://obenhub_agent:$(cat "$DB_PASS_FILE")@127.0.0.1:15432/$DB_NAME"
export POSTGRES_URL LITELLM_LOCAL_MODEL_COST_MAP=True
# the checks below pass the password through PGPASSWORD, never in the argv of psql
agent_sql() { PGPASSWORD=$(cat "$DB_PASS_FILE") psql "postgresql://obenhub_agent@127.0.0.1:15432/$DB_NAME" -Atc "$1" 2>/dev/null; }
[ "$(agent_sql 'select 1')" = 1 ] || die "the agent role does not connect through 127.0.0.1:15432"
# the agent's own errors must never reach the PostgreSQL log (and so the diagnosis event and the other agents):
# set the three logging settings of the role as superuser (idempotent), verify them in pg_db_role_setting
docker exec -i "$PRIMARY" psql -U postgres -X -v ON_ERROR_STOP=1 -q \
  -c "ALTER ROLE obenhub_agent SET log_min_messages = 'panic'" -c "ALTER ROLE obenhub_agent SET log_min_error_statement = 'panic'" \
  -c "ALTER ROLE obenhub_agent SET log_statement = 'none'" >/dev/null || die "cannot set the logging settings of obenhub_agent"
SETTINGS=$(docker exec -i "$PRIMARY" psql -U postgres -X -At -c "SELECT array_to_string(s.setconfig, ' ') FROM pg_db_role_setting s JOIN pg_roles r ON r.oid = s.setrole WHERE r.rolname = 'obenhub_agent' AND s.setdatabase = 0")
for want in log_min_messages=panic log_min_error_statement=panic log_statement=none default_transaction_read_only=on statement_timeout=10s; do
  [[ " $SETTINGS " == *" $want "* ]] || die "pg_db_role_setting of obenhub_agent lacks $want (has: $SETTINGS)"
done
[ "$(agent_sql 'show log_min_messages')" = panic ] || die "the agent session does not run with log_min_messages = panic"
# no failing statement here: it would land in the PostgreSQL log and so in the diagnosis event the agent reads
[ "$(agent_sql 'show transaction_read_only')" = on ] || die "the agent role is not read-only (transaction_read_only is not on)"
[ "$(agent_sql 'show default_transaction_read_only')" = on ] || die "the agent session does not run with default_transaction_read_only = on"
[ "$(agent_sql 'show statement_timeout')" = 10s ] || die "the agent session does not run with statement_timeout = 10s"
[ "$(curl -fsS "$AM/api/v2/alerts?active=true&silenced=false&inhibited=false" | jq -r '[.[].labels.alertname] | sort | join(",")')" = Watchdog ] \
  || die "Alertmanager shows more than Watchdog"
command -v mise >/dev/null || die "mise not found"

# EXPECT=("A:pg-primary" ...) of the scenario script
EXPECT=()
grep -q '^EXPECT=' "$SCRIPT" || die "no EXPECT in $SCRIPT"
eval "$(grep -m1 '^EXPECT=' "$SCRIPT")"
SHOWN_LIST=$(shown_entries "$(key_scalar "$KEY" page)" ${EXPECT[@]+"${EXPECT[@]}"}) || die "page of $KEY does not match EXPECT of $SCRIPT"
SHOWN=()
[ -z "$SHOWN_LIST" ] || mapfile -t SHOWN <<<"$SHOWN_LIST"
QUESTION=$(key_scalar "$KEY" question)
[ -n "$QUESTION" ] || QUESTION=$PROMPT
# without an alert there is no alert JSON and no diagnosis event
if [ "${#SHOWN[@]}" -eq 0 ]; then
  say "no alert in this scenario: the event arm is left out"
  [[ " ${ARMS[*]} " == *" tools "* ]] || die "ARMS has no tools arm and the event arm needs an alert"
  ARMS=(tools)
fi

SHA=$(git -C "$WT" rev-parse --short HEAD)
EXEC_ID="l2-$(date -u +%Y%m%dT%H%M%SZ)-$SHA-$SCENARIO-r$REPEAT"
[[ "${RUN_SUFFIX:-}" =~ ^[A-Za-z0-9_]*$ ]] || die "RUN_SUFFIX is letters, digits and _ only"
RD=$RUNS_DIR/runs/$SCENARIO-r$REPEAT${RUN_SUFFIX:+-$RUN_SUFFIX}
mkdir -p "$RD" || die "cannot create $RD"
[ -z "$(ls -A "$RD")" ] || die "$RD is not empty"
say "execution $EXEC_ID, hold ${HOLD}s, expect ${EXPECT[*]:-no alert}"

# --- the scenario, in the background, without the API key in its environment
SPID=""
cleanup() { if [ -n "$SPID" ] && kill -0 "$SPID" 2>/dev/null; then say "stopping the scenario (pid $SPID)"; kill "$SPID" 2>/dev/null; wait "$SPID" 2>/dev/null; fi; }
# cleanup waits for the scenario's own EXIT trap (it reverts the lab); then the main checkout is made clean again
trap 'cleanup; git -C "$MAIN" checkout -- lab/slice1/results/runs.jsonl; exit 130' INT TERM HUP
(cd "$MAIN" && exec env -u ANTHROPIC_API_KEY HOLD_AFTER_DETECT="$HOLD" "${SCRIPT#"$MAIN"/}") >"$RD/scenario.log" 2>&1 &
SPID=$!

finish_scenario() {
  wait "$SPID"; SRC=$?; SPID=""
  local row; row=$(tail -n 1 "$MAIN/lab/slice1/results/runs.jsonl")
  if [ "$(jq -r '.scenario' <<<"$row" 2>/dev/null)" = "$SCENARIO" ]; then
    jq -c --arg id "$EXEC_ID" --argjson rep "$REPEAT" '. + {eval_execution: $id, eval_repeat: $rep}' <<<"$row" >>"$RUNS_DIR/scenario-rows.jsonl"
    SPASS=$(jq -r '.pass' <<<"$row")
  else
    SPASS=unknown
  fi
  git -C "$MAIN" checkout -- lab/slice1/results/runs.jsonl
  say "scenario ended, exit $SRC, pass=$SPASS"
}

# wait until every expected alert is detected and after_detect has run: the hold starts
t0=$(date +%s)
until grep -q 'holding the fault for' "$RD/scenario.log"; do
  if ! kill -0 "$SPID" 2>/dev/null; then finish_scenario; die "the scenario ended before the hold (see $RD/scenario.log)"; fi
  [ $(($(date +%s) - t0)) -lt 2700 ] || { cleanup; finish_scenario; die "no detection within 2700 s"; }
  sleep 2
done
HLINE=$(grep -m1 'holding the fault for' "$RD/scenario.log" | cut -d' ' -f1)
HOLD_START=$(date -u -d "$(date -u +%F) $HLINE" +%s)
[ "$HOLD_START" -le $(($(date +%s) + 5)) ] || HOLD_START=$((HOLD_START - 86400))
HOLD_END=$((HOLD_START + HOLD))
say "fault held from $HLINE until $(date -u -d "@$HOLD_END" +%H:%M:%S)"

# --- the same inputs for all runs
QUESTION=$(fill_question "$QUESTION" "$(symptom_since "$RD/scenario.log")") || { cleanup; finish_scenario; die "no 'symptom since' line in $RD/scenario.log"; }
if [ "${#SHOWN[@]}" -gt 0 ]; then
  NAMES=$(printf '%s\n' "${SHOWN[@]}" | cut -d: -f1 | jq -R . | jq -s -c .)
  curl -fsS "$AM/api/v2/alerts?active=true&silenced=false&inhibited=false" | jq -c --argjson n "$NAMES" '[.[] | select(.labels.alertname as $a | $n | index($a))]' >"$RD/alerts.json"
  [ "$(jq 'length' "$RD/alerts.json")" -ge 1 ] || { cleanup; finish_scenario; die "none of the expected alerts is active in Alertmanager"; }
fi
NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EV_START=$(date +%s)
: >"$RD/events.json"; : >"$RD/events.raw.json"
for e in ${SHOWN[@]+"${SHOWN[@]}"}; do
  a=${e%%:*}; i=${e#*:}
  (cd "$WT" && mise run agent:event -- --lab slice1 --alertname "$a" --instance "$i" --at "$NOW" --out "$RD/event-$a.json") >>"$RD/event-build.log" 2>&1 \
    || { cleanup; finish_scenario; die "event build failed for $e (see $RD/event-build.log)"; }
  # the runbook text ends with "Seen in the lab: ..." and names scenario scripts (lab/<lab>/scenarios/<file>): neither is
  # sent (raw event kept next to it); every string of the event loses its scenario script paths
  strip_event "$RD/event-$a.json" >"$RD/event-$a.sent.json" \
    || { cleanup; finish_scenario; die "cannot strip the runbook of event $a"; }
  cat "$RD/event-$a.json" >>"$RD/events.raw.json"; echo >>"$RD/events.raw.json"
  cat "$RD/event-$a.sent.json" >>"$RD/events.json"; echo >>"$RD/events.json"
done
# fail closed: nothing that names the scenario may reach the agent (no agent run has started yet)
LEAK=false
if grep -qi 'seen in the lab' "$RD/events.json"; then LEAK=true; say "'Seen in the lab' is still in the event text sent"; fi
if grep -qF "$SCENARIO" "$RD/events.json"; then LEAK=true; say "the scenario name is in the event text sent"; fi
if grep -qF 'scenarios/' "$RD/events.json"; then LEAK=true; say "a scenarios/ path is in the event text sent"; fi
[ "$LEAK" = false ] || { cleanup; finish_scenario; die "the event text sent would leak the scenario (see $RD/events.json); no agent was run"; }
EVENT_SECONDS=$(($(date +%s) - EV_START))
EVENT_BYTES=$(wc -c <"$RD/events.json")
write_prompts "$RD" "$QUESTION"
say "events built in ${EVENT_SECONDS}s, ${EVENT_BYTES} bytes"

# --- the runs (six by default), shuffled with a seed derived from the execution (reproducible)
COMBOS=(); for x in "${RUNNERS[@]}"; do for m in "${MODELS[@]}"; do for a in "${ARMS[@]}"; do COMBOS+=("$x:$m:$a"); done; done; done
mapfile -t ORDER < <(printf '%s\n' "${COMBOS[@]}" | shuf --random-source=<(openssl enc -aes-256-ctr -pass "pass:$SCENARIO-$REPEAT" -nosalt </dev/zero 2>/dev/null))
printf '%s\n' "${ORDER[@]}" >"$RD/order.txt"
# a statement still running for the agent role outlives its server (pgEdge's restart closes the socket, the backend
# goes on), with whatever it has locked: the role's backends are ended first
end_backends() {
  local out
  out=$(docker exec -i "$PRIMARY" psql -U postgres -X -At -v ON_ERROR_STOP=1 \
    -c "SELECT pg_terminate_backend(pid, 5000) FROM pg_stat_activity WHERE usename = 'obenhub_agent'") || return 1
  ! grep -qx f <<<"$out"
}
fresh_sessions() {
  end_backends && RUNS_DIR=$RUNS_DIR DB_PASS_FILE=$DB_PASS_FILE bash "$HERE/mcp.sh" restart-postgres
}
# the backends are ended after every MCP run too, and on every exit while one may be left
LEFT=0 SESSIONS_LEFT=0
trap '[ "$LEFT" = 0 ] || end_backends >&2 || say "WARNING: backends of obenhub_agent may be left"' EXIT
RESTART_FAILED=0
# a run that is cut at the end of the hold reports no cost, so none starts with less than this left (seconds)
MIN_LEFT=120
idx=0
for c in "${ORDER[@]}"; do
  idx=$((idx + 1)); IFS=: read -r runner m arm <<<"$c"
  out=$RD/$idx-$runner-$m-$arm
  effort=$(run_effort "$runner" "${EFFORT:-}")
  skip=""
  # a model can change session settings (statement_timeout, search_path) that the server's pooled connections keep:
  # every run of an MCP runner gets a freshly started PostgreSQL MCP server; the time is not part of the run
  if [ "$runner" != holmes-native ] && ! fresh_sessions >>"$out.log" 2>&1; then
    skip=$RESTART_SKIP
    RESTART_FAILED=1
  fi
  start=$(date +%s)
  [ -n "$skip" ] || [ $((HOLD_END - start)) -ge "$MIN_LEFT" ] || skip="hold over before the run started"
  if [ -n "$skip" ]; then
    say "run $idx $runner $m $arm skipped: $skip"
    jq -n -c --arg t "$(date -u +%FT%TZ)" --arg id "$EXEC_ID" --arg s "$SCENARIO" --argjson r "$REPEAT" --arg m "anthropic/$m" --arg a "$arm" --argjson o "$idx" --arg round "$ROUND" --arg x "$runner" --arg why "$skip" \
      '{round: $round, time: $t, execution: $id, scenario: $s, repeat: $r, model: $m, arm: $a, order: $o, runner: $x, skipped: $why, fault_held: false}' >>"$RESULTS"
    continue
  fi
  # no runner goes on after the hold: its time limit is what is left of it, at most HOLMES_TIMEOUT
  limit=$((HOLD_END - start))
  [ "$limit" -le "$HOLMES_TIMEOUT" ] || limit=$HOLMES_TIMEOUT
  say "run $idx: $runner $m $arm effort $effort, limit ${limit}s"
  [ "$runner" = holmes-native ] || LEFT=1
  "$HERE/runners/$runner" "$m" "$effort" "$RD/prompt-$arm.txt" "$out" "$limit" "$MAX_STEPS" >>"$out.log" 2>&1
  rc=$?
  end=$(date +%s)
  if [ "$LEFT" = 1 ]; then
    if end_backends >>"$out.log" 2>&1; then LEFT=0; else SESSIONS_LEFT=1; fi
  fi
  held=false; [ "$end" -le "$HOLD_END" ] && held=true
  [ -f "$out.answer.txt" ] || : >"$out.answer.txt"
  ANS_SHA=$(sha256sum "$out.answer.txt" | cut -d' ' -f1)
  result_row "$out.run.json" \
    --arg t "$(date -u +%FT%TZ)" --arg id "$EXEC_ID" --arg s "$SCENARIO" --argjson r "$REPEAT" --arg m "anthropic/$m" --arg a "$arm" --argjson o "$idx" \
    --arg x "$runner" --argjson rc "$rc" --argjson wall $((end - start)) --argjson held "$held" --arg sha "$ANS_SHA" \
    --argjson evb "$([ "$arm" = event ] && echo "$EVENT_BYTES" || echo 0)" --argjson hold "$HOLD" \
    --argjson leak "$([ "$arm" = event ] && echo "$LEAK" || echo false)" >"$out.row.json" 2>>"$out.log" \
    || die "cannot write the row of run $idx (see $out.log)"
  say "run $idx done: rc=$rc wall=$((end - start))s cost=$(jq -r '.cost_usd' "$out.row.json") invalid=$(jq -r '.invalid // "no"' "$out.row.json") held=$held"
done

# --- judge (after the runs, so the hold is not spent on it)
idx=0
for c in "${ORDER[@]}"; do
  idx=$((idx + 1)); IFS=: read -r runner m arm <<<"$c"
  out=$RD/$idx-$runner-$m-$arm
  [ -f "$out.row.json" ] || continue   # skipped run: its line is already written
  if [ "$(jq -r '.invalid // ""' "$out.row.json")" != "" ]; then
    jq -c --arg round "$ROUND" '{round: $round} + . + {score: null, root_cause_correct: null}' "$out.row.json" >>"$RESULTS"
    continue
  fi
  if [ -s "$out.answer.txt" ] && grep -q . "$out.answer.txt"; then
    python3 -I "$HERE/judge.py" "$KEY" "$out.answer.txt" >"$out.judge.json" 2>>"$out.log" \
      || jq -e .judge_error "$out.judge.json" >/dev/null 2>&1 || : >"$out.judge.json"
  else
    : >"$out.judge.json"
  fi
  if jq -e .judge_error "$out.judge.json" >/dev/null 2>&1; then
    # charged in spite of the subscription: no verdict, but its cost counts
    jq -c --arg round "$ROUND" --slurpfile v "$out.judge.json" '{round: $round} + . + $v[0] + {score: null, root_cause_correct: null}' "$out.row.json" >>"$RESULTS"
  elif [ -s "$out.judge.json" ]; then
    jq -c --arg round "$ROUND" --slurpfile v "$out.judge.json" '{round: $round} + . + {judge_facts: ($v[0].facts | map({(.id): .met}) | add), judge_quotes: ($v[0].facts | map({(.id): .quote}) | add),
      score: $v[0].score, root_cause_correct: $v[0].root_cause_correct, judge_model: $v[0].judge_model,
      judge_temperature: $v[0].judge_temperature, judge_cost_usd: $v[0].judge_cost_usd,
      judge_cost_source: $v[0].judge_cost_source}' "$out.row.json" >>"$RESULTS"
  else
    jq -c --arg round "$ROUND" '{round: $round} + . + {judge_error: "no verdict", score: null, root_cause_correct: null}' "$out.row.json" >>"$RESULTS"
  fi
done
say "$(jq -s --arg id "$EXEC_ID" '[.[] | select(.execution == $id)] | length' "$RESULTS") lines of $EXEC_ID in $RESULTS"

finish_scenario
# a non-zero exit stops the matrix driver: the scenario failed, or the main checkout is not clean
RC=0
[ "$RESTART_FAILED" = 0 ] || { say "WARNING: the PostgreSQL MCP server did not restart for a run"; RC=1; }
[ "$SESSIONS_LEFT" = 0 ] || { say "WARNING: backends of obenhub_agent were not ended after a run"; RC=1; }
[ "$SPASS" = true ] || { say "WARNING: the scenario row says pass=$SPASS (see $RUNS_DIR/scenario-rows.jsonl)"; RC=1; }
[ -z "$(git -C "$MAIN" status --porcelain)" ] || { say "WARNING: $MAIN is not clean"; RC=1; }
exit "$RC"
