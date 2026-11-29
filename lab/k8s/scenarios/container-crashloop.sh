#!/usr/bin/env bash
# Scenario container-crashloop: a dedicated pod (crashloop, container crash) in the scratch namespace obenhub-scenario whose container exits with code 1 at once; restartPolicy Always makes the kubelet restart it with a growing back-off (10 s, 20 s, 40 s; the Kubernetes documentation's figures, the run records the restart count it saw). The cluster's own pods are not touched. The pod is pinned (nodeName) to the first worker and uses a local-path-helper image that this scenario reads from that node's crictl images at inject (kindest/local-path-helper, the kind node image's own, on the nodes 2026-11-29); imagePullPolicy is Never, so the run never pulls, and it fails closed with a message when the node has no such image. The image's busybox shell is an assumption confirmed by the pod's exit code in the run (extra.last_exit_code). The k8s_cluster receiver reports the container as service.instance.id obenhub-scenario.crashloop.crash.
# Expect KubernetesContainerRestarting (packs/k8s/rules.yml) for that container: three restarts in 15 minutes, held for 1m. The rule resolves about 3 minutes after the series is gone (the pod is deleted), not 15 minutes later: its second selector needs a sample in the last minute and keep_firing_for adds 2 minutes. Nothing else is allowed: the fault touches no PostgreSQL pod.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SCN_NS=obenhub-scenario
SCN_NODE="" SCN_IMAGE=""
EXPECT=("KubernetesContainerRestarting:$SCN_NS.crashloop.crash")
ALLOW=()
RESTARTS="" EXIT_CODE="" POD_STATE=""

scn_clear() { kcg delete namespace "$SCN_NS" --ignore-not-found --wait=true >/dev/null; }
scn_gone() { ! kcg get namespace "$SCN_NS" >/dev/null 2>&1; }
# scn_pick_image: first worker node and the local-path-helper tag in its image store
scn_pick_image() {
  SCN_NODE=$(kcg get nodes -l '!node-role.kubernetes.io/control-plane' -o jsonpath='{.items[0].metadata.name}') && [ -n "$SCN_NODE" ] || { log "no worker node found"; return 1; }
  SCN_IMAGE=$(docker exec "$SCN_NODE" crictl images -o json | jq -r '[.images[].repoTags[]? | select(test("/local-path-helper:"))][0] // empty') && [ -n "$SCN_IMAGE" ] || {
    log "node $SCN_NODE has no local-path-helper image (docker exec $SCN_NODE crictl images); the scenario does not pull"
    return 1
  }
}
inject() {
  scn_pick_image || return 1
  # residue of an aborted run: a leftover namespace would restart its pod's count
  scn_clear || return 1
  kcg create namespace "$SCN_NS" >/dev/null || return 1
  log "pod crashloop in namespace $SCN_NS on $SCN_NODE (image $SCN_IMAGE, never pulled): container exits 1, restartPolicy Always"
  kcg -n "$SCN_NS" apply -f - >/dev/null <<YAML || return 1
apiVersion: v1
kind: Pod
metadata:
  name: crashloop
spec:
  nodeName: $SCN_NODE
  restartPolicy: Always
  containers:
    - name: crash
      image: $SCN_IMAGE
      imagePullPolicy: Never
      command: ["/bin/sh", "-c", "echo crashing; exit 1"]
YAML
}
after_detect() {
  local st
  st=$(kcg -n "$SCN_NS" get pod crashloop -o json)
  RESTARTS=$(jq -r '.status.containerStatuses[0].restartCount // empty' <<<"$st")
  EXIT_CODE=$(jq -r '.status.containerStatuses[0].lastState.terminated.exitCode // empty' <<<"$st")
  POD_STATE=$(jq -r '.status.containerStatuses[0].state.waiting.reason // empty' <<<"$st")
  log "while firing: restartCount=${RESTARTS:-?} last exit code=${EXIT_CODE:-?} state=${POD_STATE:-?}"
}
revert() { scn_clear && scn_gone; }
extra_checks() {
  EXTRA_JSON=$(jq -n -c --arg r "$RESTARTS" --arg e "$EXIT_CODE" --arg w "$POD_STATE" \
    '{pod: "crashloop", namespace: "obenhub-scenario", restart_count_when_detected: ($r|if . == "" then null else tonumber end), last_exit_code: ($e|if . == "" then null else tonumber end), waiting_reason: (if $w == "" then null else $w end)}')
  [ "$EXIT_CODE" = 1 ] || FAILS+=("the container did not exit with code 1 (last exit code: ${EXIT_CODE:-none}); the image's shell may be missing")
  log "extra: $EXTRA_JSON"
}
run_scenario container-crashloop
