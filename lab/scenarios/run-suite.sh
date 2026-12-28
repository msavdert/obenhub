#!/usr/bin/env bash
# Run a list of fault scenarios of one lab as a suite, in the order given,
# stopping at the first failure.
#   lab/scenarios/run-suite.sh LAB SCENARIO...      (LAB: slice1, stage3, pgha, k8s)
# Refuses to start when the tree has changes outside lab/*/results/ (the
# records carry git_sha, so they must describe a commit) or when another run
# holds the lab's lock (guard.sh: the oracle lab has its own; all other labs
# share one, as their suites would compete for the host and their timings
# would not be independent). Exports SUITE_ID and
# SUITE_SIZE (the number of scenarios it will run), which every record of the
# suite carries, and SUITE_STATE_FILE (the end of the previous scenario, where
# each scenario's unexpected-alert window starts). Refuses an environment that overrides a scenario timing
# (SUITE_TIMING_VARS in guard.sh).
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lab/scenarios/guard.sh
. "$here/guard.sh"

[ "$#" -ge 2 ] || { echo "usage: run-suite.sh LAB SCENARIO..." >&2; exit 2; }
lab=$1; shift
case "$lab" in *[!a-z0-9]*|"") echo "bad lab name: $lab" >&2; exit 2;; esac
dir="$GUARD_TOP/lab/$lab/scenarios"
[ -d "$dir" ] || { echo "no such lab: $lab" >&2; exit 2; }
for s in "$@"; do
  case "$s" in *[!a-z-]*|lib|"") echo "bad scenario name: $s" >&2; exit 2;; esac
  [ -x "$dir/$s.sh" ] || { echo "no such scenario in $lab: $s" >&2; exit 2; }
done

# a suite runs every scenario with its own timings: an override in the caller's
# environment (a shortened control run or detection window) would be recorded
# as if it were the real scenario. Scenario scripts that set these themselves
# are not affected; they set them after this check.
for v in $SUITE_TIMING_VARS; do
  if [ -n "${!v+x}" ]; then
    echo "refusing to start: $v is set in the environment; a suite runs with the scenario timings (unset it)" >&2
    exit 1
  fi
done

if [ -n "${PLANNED_RESULTS:-}" ]; then
  echo "refusing to start: PLANNED_RESULTS is set; the records of a suite go to the lab's runs.jsonl (unset it)" >&2
  exit 1
fi

dirty=$(dirty_paths) || { echo "refusing to start: cannot tell whether the tree is clean" >&2; exit 1; }
if [ -n "$dirty" ]; then
  echo "refusing to start: the tree has changes outside lab/*/results/ (commit or stash them):" >&2
  printf '%s\n' "$dirty" >&2
  exit 1
fi

SUITE_ID="$lab-$(date -u +%Y%m%dT%H%M%SZ)-$(git_sha)"
SUITE_SIZE=$#
export SUITE_ID SUITE_SIZE
lock_for_lab "$lab"
lock_acquire "$SUITE_ID" || { echo "refusing to start: another lab run holds $SUITE_LOCK_FILE" >&2; exit 1; }
echo "suite $SUITE_ID: $*"

# One unexpected-alert window over the suite: the state file starts with the
# suite start; each scenario reads the end of the one before it (and its
# expected alerts) from it and writes its own (lib-core.sh, SUITE_STATE_FILE).
SUITE_TMP=$(mktemp -d) || { echo "cannot create a scratch directory" >&2; exit 1; }
trap 'rm -rf "${SUITE_TMP:?}"' EXIT
SUITE_STATE_FILE="$SUITE_TMP/state.json"
export SUITE_STATE_FILE
jq -n -c --arg end "$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)" '{end: $end, allow: []}' >"$SUITE_STATE_FILE"

n=0 passed=0
for s in "$@"; do
  n=$((n + 1))
  echo "=== $s ($n/$#)"
  # fd 9 is the lock: closed for the scenario so its background children cannot keep it
  if "$dir/$s.sh" 9>&-; then
    passed=$((passed + 1))
  else
    echo "suite $SUITE_ID: FAILED at $s; $passed of $# passed, $(($# - n)) not run" >&2
    exit 1
  fi
done
echo "suite $SUITE_ID: $passed of $# passed"
