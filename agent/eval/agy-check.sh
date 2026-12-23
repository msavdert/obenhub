#!/usr/bin/env bash
# Real runs of the runner `agy` against a toy MCP server on 127.0.0.1: does a large result still reach the model, and
# does a tool error still leave a valid run? For a new agy release, before agy.version is changed. Needs agy with its
# login and no lab. It spends two short model runs of the person's quota.
#
# usage: agy-check.sh [OUTPUT_DIR]
# MODEL (claude-sonnet-5-5) and EFFORT (medium) can be set. BYTES is the size of one result to check instead of the
# two of the default: 46,000, which has to arrive whole (both code words, logged as restored), and 60,000, of which
# the start has to arrive and the end not (logged as cut). Up to 48 KiB counts as whole.
set -uo pipefail
EVAL=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=agent/eval/runlib.sh
. "$EVAL/runlib.sh"
MODEL=${MODEL:-claude-sonnet-5-5} EFFORT=${EFFORT:-medium}
SIZES=(46000 60000)
[ -z "${BYTES:-}" ] || SIZES=("$BYTES")
for bytes in "${SIZES[@]}"; do
  [[ "$bytes" =~ ^[1-9][0-9]{3,6}$ ]] || { echo "agy-check: BYTES is not between 1000 and 9999999" >&2; exit 64; }
done
AGY=$(agy_bin) || { echo "agy-check: agy not found" >&2; exit 69; }
VERSION=$(agy_env "$AGY" "$AGY" --version </dev/null 2>/dev/null | head -n1)
[ -n "$VERSION" ] || { echo "agy-check: agy does not tell its version" >&2; exit 69; }
OUT=$(realpath -m -- "${1:-$(mktemp -d)}") && mkdir -p "$OUT" || exit 70
WORK=$(mktemp -d) || exit 70
SERVER=
trap '[ -z "$SERVER" ] || kill "$SERVER" 2>/dev/null; rm -rf -- "${WORK:?}"' EXIT

# the runner reads the allowlist next to itself: a copy of what it needs, with the toy server in it. The copy takes the
# installed agy as the measured one, since measuring it is what this is for.
mkdir -p "$WORK/eval/mcp" && cp -R "$EVAL/runners" "$EVAL/runlog.py" "$EVAL/runlib.sh" "$EVAL/prices.json" "$WORK/eval" &&
  cp "$EVAL/mcp/check.py" "$WORK/eval/mcp" && printf '%s\n' "$VERSION" >"$WORK/eval/agy.version" || exit 70

fail() {
  echo "agy-check: FAILED on agy $VERSION, $bytes bytes: $1" >&2
  exit 1
}

for bytes in "${SIZES[@]}"; do
  run=$OUT/$bytes
  mkdir -p "$run" || exit 70
  first=MARKER-$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n') last=MARKER-$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')
  rm -f "${WORK:?}/port"
  python3 -I "$EVAL/agy_check_mcp.py" "$WORK/port" "$bytes" "$first" "$last" &
  SERVER=$!
  for _ in $(seq 50); do
    [ -s "$WORK/port" ] && break
    sleep 0.1
  done
  [ -s "$WORK/port" ] || fail "the toy server did not start"
  jq -n --arg url "http://127.0.0.1:$(cat "$WORK/port")/mcp" \
    '{toy: {host_url: $url, tools: {rows: "read", fail: "read"}}}' >"$WORK/eval/mcp/allowlist.json" || exit 70
  printf '%s\n' "Call the tool rows of the server toy exactly once, then its tool fail exactly once, both without \
arguments. Some rows of the first result state a code word that starts with MARKER-. Reply with every such code word \
that what you were given lets you see, or with NOT SHOWN if you see none. Do not guess." >"$run/prompt.txt"

  "$WORK/eval/runners/agy" "$MODEL" "$EFFORT" "$run/prompt.txt" "$run/run" 180 5
  rc=$?
  kill "$SERVER" 2>/dev/null
  SERVER=
  echo "agy-check: output in $run"
  cat "$run/run.answer.txt" "$run/run.run.json" "$run/run.results.jsonl"
  [ "$rc" = 0 ] || fail "the runner exited $rc"
  jq -e '.invalid == null and .tool_calls == ["toy/rows", "toy/fail"]' "$run/run.run.json" >/dev/null ||
    fail "the run is not valid or did not make the two calls"
  # a result that agy gives whole by itself would prove nothing, and the hook has to have read all of it
  jq -es --argjson n "$bytes" '[.[] | select(.delivered != "inline") | .chars] == [$n]' "$run/run.results.jsonl" >/dev/null ||
    fail "agy did not save a result of that size, or the hook did not read it"
  grep -q -- "$first" "$run/run.answer.txt" || fail "the model did not get the start of the saved result"
  if [ "$bytes" -le $((48 * 1024)) ]; then
    jq -e '.results_cut == 0' "$run/run.run.json" >/dev/null || fail "the result is logged as cut"
    grep -q -- "$last" "$run/run.answer.txt" || fail "the model did not get the end of the saved result"
  else
    jq -e '.results_cut == 1' "$run/run.run.json" >/dev/null || fail "the result is not logged as cut"
    # the last code word ends 3 bytes before the end: a cut of fewer bytes leaves it
    [ "$bytes" -lt $((48 * 1024 + 4)) ] || ! grep -q -- "$last" "$run/run.answer.txt" ||
      fail "the model got the end: agy no longer cuts there"
  fi
  echo "agy-check: $bytes bytes passed"
done
echo "agy-check: passed on agy $VERSION"
