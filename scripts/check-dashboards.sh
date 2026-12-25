#!/usr/bin/env bash
# Static check of the pack dashboards (needs no Grafana). A state-timeline panel with color mode "thresholds" and
# mergeValues draws the threshold range of a value, not its value mapping (seen in Grafana 13.3.2 and 13.4.0: every
# role was one red bar labelled with an infinity sign), so such a panel must not have value mappings,
# whether the two come from the defaults or from an override. A panel id must be used once per dashboard: links to a
# panel (viewPanel, d-solo) name it by id.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
bad=0
for f in packs/*/dashboards/*.json; do
  out=$(jq -r 'def prop($id): [.fieldConfig.overrides[]?.properties[]? | select(.id == $id) | .value];
    [.panels[], (.panels[].panels[]?)][] | select(.type == "state-timeline" and .options.mergeValues != false)
    | select(any(.fieldConfig.defaults.color.mode, (prop("color")[] | .mode); . == "thresholds")
        and any(.fieldConfig.defaults.mappings, prop("mappings")[]; (. // []) | length > 0)) | .title' "$f")
  [ -z "$out" ] || { bad=1; while IFS= read -r t; do echo "$f: \"$t\": state-timeline with value mappings needs color mode fixed, not thresholds"; done <<<"$out"; }
  dup=$(jq -r '[.panels[], (.panels[].panels[]?)] | group_by(.id)[] | select(length > 1)
    | "id \(.[0].id) is used by \(map("\"" + .title + "\"") | join(", "))"' "$f")
  [ -z "$dup" ] || { bad=1; while IFS= read -r t; do echo "$f: $t"; done <<<"$dup"; }
done
[ "$bad" = 0 ] && echo "dashboards ok"
exit "$bad"
