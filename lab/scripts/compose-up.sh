#!/usr/bin/env bash
# Start a lab's compose project and recreate every service that still runs on
# a replaced or changed single-file bind mount.
#
# Usage: lab/scripts/compose-up.sh <project> <compose file> [extra "up" args]
#
# A single-file bind mount keeps the inode the container started with: a
# checkout that replaces the file leaves the container, and every reload, on
# the old copy, and compose sees nothing to change (the scenarios then stop on
# the config-hash precondition). Directory mounts see new files and are
# skipped. ctime, which any replacement sets, rather than content: some images
# have no tools to read the file, and docker cp reads the host path, not the
# container's view. First written for lab/k8s in #358.
set -euo pipefail

[ $# -ge 2 ] || { echo "usage: $0 <project> <compose file> [extra up args]" >&2; exit 2; }
project=$1 file=$2
shift 2

dc() { docker compose -p "${project}" -f "${file}" "$@"; }

# Scan before "up --wait": a stale service that is unhealthy on its old copy
# would otherwise fail the wait and never be recreated.
stale=()
for svc in $(dc config --services); do
  cid="$(dc ps -q "${svc}")"
  [ -n "${cid}" ] || continue
  started="$(docker inspect -f '{{.State.StartedAt}}' "${cid}")"
  while read -r src; do
    if [ -f "${src}" ] && [ -n "$(find "${src}" -newerct "${started}" -print -quit)" ]; then
      echo "${svc} started before ${src} changed; recreating it" >&2
      stale+=("${svc}")
      break
    fi
  done < <(docker inspect -f '{{range .Mounts}}{{if eq .Type "bind"}}{{.Source}}{{"\n"}}{{end}}{{end}}' "${cid}")
done
if [ "${#stale[@]}" -gt 0 ]; then
  dc up -d --force-recreate "$@" "${stale[@]}"
fi
dc up -d --wait "$@"
