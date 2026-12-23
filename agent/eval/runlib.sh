# shellcheck shell=bash
# The parts of run.sh that need no lab, as functions; agent/eval/test_eval.py calls them. Source it, do not run it.

# scenario_script CHECKOUT NAME -> the slice1 script of a scenario, in scenarios/ or scenarios/hard/
scenario_script() {
  local dir=$1/lab/slice1/scenarios f
  for f in "$dir/$2.sh" "$dir/hard/$2.sh"; do
    [ ! -f "$f" ] || { printf '%s\n' "$f"; return 0; }
  done
  return 1
}

# key_scalar KEY NAME -> a top-level scalar of an answer key without its quotes (as judge.py reads it); empty when absent
key_scalar() {
  sed -n "s/^$2:[[:space:]]*//p" "$1" | head -n1 | sed -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/"
}

# shown_entries PAGE [ENTRY...] -> the "Alert:instance" entries shown to the agent: all of them, or those whose alert
# name is in PAGE (comma separated). Fails on a name in PAGE that no entry has.
shown_entries() {
  local page=$1 name e found any=0
  local -a names
  shift
  if [ -z "$page" ]; then
    [ $# -eq 0 ] || printf '%s\n' "$@"
    return 0
  fi
  IFS=', ' read -r -a names <<<"$page"
  for name in "${names[@]}"; do
    [ -n "$name" ] || continue
    found=0
    for e in "$@"; do
      [ "${e%%:*}" != "$name" ] || { printf '%s\n' "$e"; found=1; }
    done
    [ "$found" = 1 ] || { echo "page: $name is not an expected alert" >&2; return 1; }
    any=1
  done
  [ "$any" = 1 ] || { echo "page: no alert name in it" >&2; return 1; }
}

# symptom_since LOG -> HH:MM of the first "symptom since HH:MM" line of a scenario log
symptom_since() {
  grep -m1 -o 'symptom since [0-9][0-9]:[0-9][0-9]' "$1" | awk '{print $3}'
}

# fill_question QUESTION SINCE -> QUESTION with {since} replaced; fails when it has {since} and SINCE is empty
fill_question() {
  local q=$1
  case $q in
    *'{since}'*) [ -n "$2" ] || return 1; q=${q//'{since}'/$2} ;;
  esac
  printf '%s\n' "$q"
}

# write_prompts DIR QUESTION -> DIR/prompt-tools.txt and, when DIR/alerts.json exists, DIR/prompt-event.txt (the
# alerts and the events of DIR/events.json). Without alerts the prompt is the question alone.
write_prompts() {
  local rd=$1 q=$2
  if [ -f "$rd/alerts.json" ]; then
    { echo "$q"; cat "$rd/alerts.json"; } >"$rd/prompt-tools.txt"
    { echo "$q"; cat "$rd/alerts.json"; echo "A diagnosis event collected for these alerts follows."; cat "$rd/events.json"; } >"$rd/prompt-event.txt"
  else
    echo "$q" >"$rd/prompt-tools.txt"
  fi
}

# strip_event FILE -> the diagnosis event as sent to the agent: without the runbook's "Seen in the lab:" block and
# with every lab/<lab>/scenarios/<file> and lab/scenarios/<file> path (subdirectories included) replaced
strip_event() {
  jq '.runbook.section |= (if type == "string" then sub("\n*Seen in the lab:\n(\n|- [^\n]*\n?)*"; "\n") else . end)
      | walk(if type == "string" then gsub("lab/([A-Za-z0-9_./-]*/)?scenarios/[A-Za-z0-9_./-]+"; "[lab script]") else . end)' "$1"
}

# run_effort RUNNER EFFORT -> the effort argument of the runner: EFFORT when given, else medium, and none (send no
# effort) for holmes-native, whose earlier rounds ran that way
run_effort() {
  if [ -n "$2" ]; then printf '%s\n' "$2"; elif [ "$1" = holmes-native ]; then echo none; else echo medium; fi
}

# result_row RUN_JSON JQ_ARGS... -> the results.jsonl line of one run (judge fields are added later). JQ_ARGS set
# $t $id $s $r $m $a $o $x (runner) $rc $wall $held $sha $evb $leak $hold. Without a readable run.json the row
# says so and is invalid.
result_row() {
  local run=$1 data
  shift
  data=$(jq -c . "$run" 2>/dev/null) || data=
  [ -n "$data" ] || data=null
  jq -n -c "$@" --argjson d "$data" '
    {time: $t, execution: $id, scenario: $s, repeat: $r, model: $m, arm: $a, order: $o, runner: $x}
    + (if $d == null then {exit: $rc, cost_usd: null, cost_source: null, invalid: "the runner wrote no run.json", error: "no runner output"}
       else ($d | del(.runner, .model)) end)
    + (if $d == null and ($x == "agy" or ($x == "claude-code" and env.CLAUDE_AUTH == "subscription")) then {cost_source: "subscription", list_cost_usd: null} else {} end)
    + (if ($x | startswith("holmes")) then {holmes_version: ($d.runner_version // null), holmes_exit: $rc} else {} end)
    + {wall_s: $wall, event_bytes: $evb, event_leak: $leak, hold_s: $hold, fault_held: $held, answer_sha256: $sha}'
}

# unknown_cost RESULTS ROUND SCENARIO REPEAT -> how many of its done_rows spent an API key, or a charged judge
# call, and have no cost
unknown_cost() {
  done_rows "$@" | jq '[.[] | select((.skipped == null and .cost_usd == null and .cost_source != "subscription")
    or (.judge_cost_source == "charged" and .judge_cost_usd == null))] | length'
}

# the skip reason of a run whose PostgreSQL MCP server was not fresh; an execution with such a row is not done
RESTART_SKIP="the PostgreSQL MCP server did not restart"

# done_rows RESULTS ROUND SCENARIO REPEAT -> the rows (a JSON array) of the executions that count as done for resume
done_rows() {
  jq -s --arg round "$2" --arg s "$3" --argjson r "$4" --arg why "$RESTART_SKIP" \
    '[.[] | select(.scenario == $s and .repeat == $r and (.round // "l2") == $round)] | group_by(.execution)
     | map(select(any(.[]; .skipped == $why) | not)) | add // []' "$1"
}

# broken_executions RESULTS ROUND SCENARIO REPEAT -> how many executions of it have a RESTART_SKIP row
broken_executions() {
  jq -s --arg round "$2" --arg s "$3" --argjson r "$4" --arg why "$RESTART_SKIP" \
    '[.[] | select(.scenario == $s and .repeat == $r and (.round // "l2") == $round and .skipped == $why) | .execution]
     | unique | length' "$1"
}

# the agy release on which the handling of large MCP results was measured (runners/agy_result.py): agy updates itself.
# runlog.py reads the same file and marks a run of another release invalid.
AGY_VERSION=$(cat "$(dirname "${BASH_SOURCE[0]}")/agy.version")

# agy_bin -> the agy binary itself (under mise the found path is the shim of mise)
agy_bin() {
  local bin
  bin=$(command -v agy) || return 1
  bin=$(realpath -- "$bin") || return 1
  [ "${bin##*/}" = agy ] || bin=$(mise which agy) || return 1
  printf '%s\n' "$bin"
}

# agy_env BIN CMD... -> CMD with the environment agy gets, in a run and in the check before it
agy_env() {
  local bin=$1
  shift
  env -i HOME="$HOME" USER="${USER:-agent}" PATH="$(dirname "$bin"):/usr/bin:/bin" LANG=C.UTF-8 "$@"
}

# missing_runners RESULTS ROUND SCENARIO REPEAT RUNNER... -> the wanted runners that the rows of an execution lack,
# space separated; nothing when the execution has no rows at all
missing_runners() {
  local results=$1 round=$2 scenario=$3 repeat=$4
  shift 4
  done_rows "$results" "$round" "$scenario" "$repeat" | jq -r --arg want "$*" \
    '[.[] | .runner // "holmes-native"] as $have
     | if $have == [] then "" else ($want | split(" ")) - $have | join(" ") end'
}

# preflight_runner RUNNER MODEL EFFORT -> fails with a reason on stderr when the runner cannot run. Calls no model.
preflight_runner() {
  case $1 in
    holmes | holmes-native)
      [ "$(holmes version 2>/dev/null | tail -1)" = 0.50.0 ] || { echo "holmes version is not 0.50.0" >&2; return 1; } ;;
    claude-code)
      case ${CLAUDE_AUTH:-api} in
        api) ;;
        subscription)
          # a subshell keeps common.sh's functions out of run.sh
          (
            # shellcheck source=agent/eval/runners/common.sh
            . "$(dirname "${BASH_SOURCE[0]}")/runners/common.sh"
            bin=$(claude_bin 2.1.356) || { echo "no Claude Code 2.1.356 on the host" >&2; exit 1; }
            claude_login "$bin" || { echo "Claude Code is not on a claude.ai login; a key could be charged" >&2; exit 1; }
          )
          return ;;
        *) echo "CLAUDE_AUTH is neither api nor subscription" >&2; return 1 ;;
      esac
      docker image inspect obenhub-eval-claude:2.1.356 >/dev/null 2>&1 \
        || { echo "no image obenhub-eval-claude:2.1.356 (build agent/eval/claude-code)" >&2; return 1; } ;;
    agy)
      local bin models
      bin=$(agy_bin) || { echo "agy not found" >&2; return 1; }
      local version
      version=$(agy_env "$bin" timeout 60 "$bin" --version </dev/null 2>/dev/null | head -n1)
      if [ "$version" != "$AGY_VERSION" ]; then
        echo "agy is ${version:-of an unknown version}, its large MCP results were measured on $AGY_VERSION: run" \
          "agent/eval/agy-check.sh and, when it passes, write the version to agent/eval/agy.version" >&2
        return 1
      fi
      # assumption: `agy models` needs the login, as `agy -p` does, and lists full model names; its output, which
      # may hold a login URL, is only searched and never written anywhere
      if ! models=$(agy_env "$bin" timeout 120 "$bin" models </dev/null 2>/dev/null) ||
        ! grep -qE "(^|[[:space:]])$2-$3([[:space:]]|\$)" <<<"$models"; then
        echo "agy does not list $2-$3 (not logged in, or no such model)" >&2
        return 1
      fi ;;
  esac
}
