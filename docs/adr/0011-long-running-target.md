# ADR 0011: A long-running target - identity, stack and evidence

- Status: Accepted
- Date: 2026-12-06

## Context

The roadmap section "Homelab as a long-running target" attaches obenhub to the
owner's homelab: a three-node Talos cluster (2 vCPU, about 8 GiB per node)
with two CloudNativePG 1.30.1 clusters on PostgreSQL 18.6, `database/postgres`
(three instances) and `keycloak/keycloak-db` (two), both on the
`18.6-minimal-trixie` image (read live with `kubectl`, 2026-12-06). The
homelab monitors itself; its decision D46 (repository `msavdert/homelab`,
`docs/decisions.md`) lets obenhub attach beside that monitoring as a reader and
says the homelab provides a namespace, a monitoring role and the network path
as a phase of its own. The owner agreed the scope on 2026-11-30: the
PostgreSQL instances (full `postgresql` pack), CloudNativePG operator state,
the database pods' Kubernetes signals and the Collector's own health; not the
nodes, the control plane, Talos or other workloads.

Three things in obenhub assume a lab and do not fit a target that is only
observed:

- Every lab sets `service.namespace=obenhub-lab` and is reset between runs.
- `scripts/check-evidence.sh` counts a suite of injected faults with a control
  run. A target nobody breaks on purpose produces no such record.
- The box that runs the backends is rolled back to a snapshot at the owner's
  call, and the rollback takes `~/work` and every Docker volume with it.

The 1.0 criterion (roadmap, owner 2026-12-02) asks for four consecutive weeks
on this target in which every delivered alert is explained.

## Decision

1. **Identity.** The target's series carry `service.namespace=obenhub-target`,
   never `obenhub-lab`, and an `obenhub.cluster.name` prefixed with the
   target's name: `homelab-postgres`, `homelab-keycloak-db` (ADR 0006
   decision 7: unique across namespaces). No new attribute.
2. **A stack of its own.** The target's gateway, store, rule evaluator and
   Alertmanager run in `targets/homelab/` on the box, separate from every lab
   stack, built from the same files as the labs (`lab/mon/`, the packs). The
   gateway follows `lab/pgha`: OTLP/HTTP with mutual TLS on the box address,
   with a CA of its own (gitignored, regenerated after a rollback). Notifications
   go to the stack's VictoriaLogs as in the labs (`lab/mon/alertmanager.yml`).
3. **Production defaults.** The target runs the packs' default thresholds.
   An override is a rule change: it lands by pull request and is listed in the
   observation record of the week it took effect.
4. **Who owns what.** The homelab repository owns the namespace `obenhub`, a
   login role with `pg_monitor` on both clusters (CloudNativePG managed role,
   password from 1Password through the homelab's external-secrets), and any
   network policy, as one homelab phase under the homelab's own rules. obenhub
   owns the Collector: a Helm release in that namespace installed by a script
   in `targets/homelab/`, values derived from `lab/k8s/otel/`, so a query or
   rule change does not need a homelab pull request. The script copies only
   the public `ca.crt` of each cluster's CA into a ConfigMap, as `lab/k8s`
   does; the Collector never reads a CA key. Nothing in the homelab's own
   monitoring changes.
5. **Evidence is an observation window.** One record per week (Monday 00:00
   UTC to the next Monday) in `targets/homelab/results/windows.jsonl`: the
   obenhub commits deployed during the week, the coverage (share of minutes in
   which every instance reported), and every delivered alert with its first
   and last notification and an explanation: `fault` (what happened, from the
   homelab's own record where there is one), `rule-change` (the pull request
   that changed or removed the rule) or `unexplained`. A script builds the
   record from the stack's VictoriaLogs and VictoriaMetrics; the explanations
   are written by hand in the pull request that commits it. A week counts when
   its coverage is at least 99% and nothing in it is `unexplained`.
   `check-evidence.sh` does not read these records; a separate check does.
6. **The store may be lost.** It lives on the box and a rollback loses it. The
   weekly records in the repository are the evidence; raw series are not kept
   elsewhere. A lost store shows as missing coverage, so the week fails and the
   count of consecutive weeks starts again.

## Consequences

- The 1.0 criterion can be checked by running something: the window check
  over `windows.jsonl`.
- Rules that name the k8s lab's cluster (`pg`) or depend on the lab inventory
  have to work from the cluster name the Collector sets; that is part of the
  Collector step, found by running the packs against the target.
- A rollback of the box restarts the four weeks. Accepted rather than adding
  a remote store.
- Unverified until it runs: that the homelab pods reach the box gateway (the
  box reaches the homelab nodes through the Proxmox host, 2026-12-06; the
  reverse path was not tested), that the `postgresql` pack finds what its
  queries need in the minimal image, and what the Collector costs on 8 GiB
  nodes next to the homelab's own scraping.

## Addendum 2026-12-31: one target stack, several targets

The owner asked for the box that hosts the labs as a second long-running target
(2026-12-30). A second monitoring stack would cost that box memory and disk for
the same services, so decision 2 now reads: the stack in `targets/homelab/`
(Compose project `obenhub-homelab`, whose name stays) is the stack of the
long-running targets, still separate from every lab stack.

- A target is told apart by its own identities. The box
  (`targets/box/`) sends `service.namespace=obenhub-target` with the host
  `agent-vm` and the Collector `otelcol-box`; its host series carry no
  `obenhub.cluster.name` (ADR 0006, decision 7).
- Each target has records of its own (`targets/<target>/results/windows.jsonl`).
  An alert belongs to the box when its `service.instance.id` is one of those
  two, else to the homelab. The 1.0 criterion reads the homelab's records only.
- A minute of the box counts only when its host reported and vmalert recorded
  the box's inventory entry, and a record of the box is made only while vmalert
  has the host rules: a week without them is not a week without host alerts.
- On the box, `fault` also covers work run on it that really caused the
  condition (a lab suite or scenario, a planned reboot); the record names that
  run or reboot and its time. An alert that should not fire for such work is
  answered by a rule change.
- The box's Collector is a container on the box, installed from this
  repository; decision 4 is about the homelab.
- Accepted: a failure or restart of the stack takes coverage from both targets,
  and the box observes itself.
