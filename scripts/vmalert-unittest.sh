#!/usr/bin/env bash
# Run vmalert-tool unittest on every *.yml of the given test directories (paths
# under lab/ or packs/), so a new test file is never skipped. The image is pinned in
# packs/versions.sh. A directory without a *.yml, or outside lab/ and packs/, is an error.
# One container per file, at most VMALERT_UNITTEST_JOBS at a time (default: nproc). Each
# file's output is printed as one block when it finishes; the files that failed are
# listed at the end and the exit status is 1.
# Usage: scripts/vmalert-unittest.sh packs/patroni/tests [packs/etcd/tests ...]
set -euo pipefail
self=$(realpath "$0")
cd "$(git rev-parse --show-toplevel)"
# shellcheck source=packs/versions.sh
. packs/versions.sh

# Worker mode (xargs runs this script again as "--one FILE"): run one file, print its
# block under a lock so parallel blocks do not interleave, note a failure in $WORK/failed.
if [ "${1:-}" = "--one" ]; then
  f=$2
  rc=0
  out=$(docker run --rm -v "$PWD:/repo:ro" "$VMALERT_TOOL_IMAGE" unittest --files="/repo/$f" 2>&1) || rc=$?
  {
    flock 9
    if [ "$rc" = 0 ]; then
      printf '=== %s: ok\n%s\n' "$f" "$out"
    else
      printf '=== %s: FAILED (exit %s)\n%s\n' "$f" "$rc" "$out"
      echo "$f" >> "$WORK/failed"
    fi
  } 9> "$WORK/lock"
  exit 0
fi

[ "$#" -gt 0 ] || { echo "usage: $0 DIR..." >&2; exit 2; }
WORK=$(mktemp -d)
trap 'rm -rf "${WORK:?}"' EXIT
: > "$WORK/failed"
for d in "$@"; do
  d=${d%/}
  case "$d" in lab/* | packs/*) ;; *) echo "$d: not under lab/ or packs/" >&2; exit 2 ;; esac
  found=0
  for f in "$d"/*.yml; do
    [ -e "$f" ] || continue
    printf '%s\0' "$f" >> "$WORK/files"
    found=1
  done
  [ "$found" = 1 ] || { echo "$d: no *.yml test files" >&2; exit 2; }
done

export WORK VMALERT_TOOL_IMAGE
# A worker that cannot even start (xargs exit 123 or more) is a failure as well.
xargs -0 -P "${VMALERT_UNITTEST_JOBS:-$(nproc)}" -n 1 "$self" --one < "$WORK/files" || {
  echo "vmalert-unittest: a worker failed to run" >&2
  exit 1
}
if [ -s "$WORK/failed" ]; then
  echo "failed files:" >&2
  sed 's/^/  /' "$WORK/failed" >&2
  exit 1
fi
