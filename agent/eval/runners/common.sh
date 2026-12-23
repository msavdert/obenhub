# shellcheck shell=bash
# What the runners share. Source it, do not run it.
#
# usage of every runner: MODEL EFFORT PROMPT_FILE OUTPUT_PREFIX TIMEOUT MAX_STEPS
# EFFORT is low, medium, high, xhigh, max or none (send no effort: the API default). The runner writes
# OUTPUT_PREFIX.answer.txt, OUTPUT_PREFIX.run.json and the raw event log, and exits with the harness's exit code.

runner_args() {
  [ $# -eq 6 ] || { echo "usage: ${0##*/} MODEL EFFORT PROMPT_FILE OUTPUT_PREFIX TIMEOUT MAX_STEPS" >&2; exit 64; }
  MODEL=$1 EFFORT=$2 PROMPT_FILE=$(realpath -- "$3") || exit 64
  PREFIX=$(realpath -m -- "$4") || exit 64
  TIMEOUT=$5 MAX_STEPS=$6
  [[ "$MODEL" =~ ^[a-z0-9-]+$ ]] || { echo "runner: bad model $MODEL" >&2; exit 64; }
  case $EFFORT in low | medium | high | xhigh | max | none) ;; *) echo "runner: bad effort $EFFORT" >&2; exit 64 ;; esac
  [[ "$TIMEOUT" =~ ^[0-9]+$ && "$MAX_STEPS" =~ ^[1-9][0-9]*$ ]] || { echo "runner: bad timeout or max steps" >&2; exit 64; }
  [ -f "$PROMPT_FILE" ] || { echo "runner: no prompt file $PROMPT_FILE" >&2; exit 64; }
  EVAL=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
  # the one system line of the harnesses that take one; HolmesGPT has its own system prompt
  # shellcheck disable=SC2034  # read by the runners that source this file
  SYSTEM_LINE="You investigate incidents in a PostgreSQL environment. Use only the tools you are given."
}

# claude_bin VERSION -> that release of Claude Code as its installer keeps it (the `claude` in PATH updates itself)
claude_bin() {
  local bin=$HOME/.local/share/claude/versions/$1
  [ -f "$bin" ] && [ -x "$bin" ] && printf '%s\n' "$bin"
}

# claude_env CMD... -> CMD with the environment of the subscription run: no API key, no CLAUDE.md, no memory
claude_env() {
  env -i HOME="$HOME" USER="${USER:-agent}" PATH=/usr/bin:/bin LANG=C.UTF-8 CLAUDE_CODE_DISABLE_CLAUDE_MDS=1 \
    CLAUDE_CODE_DISABLE_AUTO_MEMORY=1 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 "$@"
}

# claude_login BIN -> succeeds when that environment is logged in with a claude.ai subscription. A key in ~/.claude.json
# would be charged in spite of claude_env. Asks Claude Code, reads no file, prints nothing of the login.
claude_login() {
  [ "$(claude_env timeout 30 "$1" auth status --json 2>/dev/null | jq -r '.authMethod // ""' 2>/dev/null)" = claude.ai ]
}

# finish RUNNER VERSION EXIT RAW_LOG [--subscription] -> answer.txt and run.json, secrets masked
finish() {
  python3 -I "$EVAL/runlog.py" --runner "$1" --version "$2" --model "$MODEL" --effort "$EFFORT" --exit "$3" \
    --raw "$4" --prefix "$PREFIX" "${@:5}" || exit 70
  exit "$3"
}

# holmes_effort DIR -> when EFFORT is not none, a HolmesGPT model list in DIR that sends it. Not REASONING_EFFORT:
# HolmesGPT 0.50.0 then also passes a top-level `reasoning_effort` to the API, which answers 400 "Extra inputs are
# not permitted" (2026-12-22). From a model list LiteLLM sends it as output_config.effort.
holmes_effort() {
  unset REASONING_EFFORT MODEL_LIST_FILE_LOCATION
  [ "$EFFORT" != none ] || return 0
  printf '%s:\n  model: %s\n  reasoning_effort: %s\n' "anthropic/$MODEL" "anthropic/$MODEL" "$EFFORT" >"$1/model_list.yaml" || return 1
  export MODEL_LIST_FILE_LOCATION=$1/model_list.yaml
}
