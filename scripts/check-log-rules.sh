#!/usr/bin/env bash
# Validate the LogsQL rule files packs/*/log-rules.yml the way vmalert-logs
# loads them (lab/mon/compose.base.yaml): vmalert -dryRun with
# -rule.defaultRuleType=vlogs parses each group, each LogsQL expression (it
# rejects one without a `| stats` pipe) and the annotation templates, and
# exits non-zero on the first error. vmalert-tool unittest has no log input
# (https://docs.victoriametrics.com/victoriametrics/vmalert-tool/, read
# 2026-11-28: input_series are time series), so this is a syntax check only;
# the scenarios that expect the alerts test what they fire on. Also fails
# when a group does not say `type: vlogs`, so a rule file never depends on the
# default flag. The image is the vmalert of lab/mon/compose.base.yaml, the one
# that runs the rules. Needs docker and yq (mise.toml).
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

image=$(yq '.services.vmalert.image' lab/mon/compose.base.yaml)
case "$image" in victoriametrics/vmalert:*@sha256:*) ;; *) echo "cannot read the pinned vmalert image from lab/mon/compose.base.yaml: $image" >&2; exit 1 ;; esac

files=()
for f in packs/*/log-rules.yml; do [ -e "$f" ] && files+=("$f"); done
[ "${#files[@]}" -gt 0 ] || { echo "no packs/*/log-rules.yml" >&2; exit 1; }

failed=0
for f in "${files[@]}"; do
  bad=$(yq '[.groups[] | select(.type != "vlogs") | .name] | join(", ")' "$f")
  if [ -n "$bad" ]; then echo "FAIL $f: groups without type: vlogs: $bad" >&2; failed=1; fi
done

args=()
for f in "${files[@]}"; do args+=("-rule=/repo/$f"); done
if out=$(docker run --rm -v "$PWD/packs:/repo/packs:ro" "$image" -dryRun -rule.defaultRuleType=vlogs "${args[@]}" 2>&1); then
  printf 'ok   %s\n' "${files[@]}"
else
  echo "FAIL vmalert -dryRun:" >&2
  printf '%s\n' "$out" | grep -E 'error|fatal|invalid' >&2 || printf '%s\n' "$out" | tail -n 5 >&2
  failed=1
fi
exit "$failed"
