# AGENTS.md

obenhub is an OpenTelemetry-centred database and operating-system monitoring
learning platform, Apache-2.0, PostgreSQL first. See README.md. Five labs
run four PostgreSQL topologies and one Oracle Data Guard pair with fault
scenarios and alerting; `lab/README.md` lists them.

## Where things live

- Decisions: `docs/adr/` (index and template in `docs/adr/README.md`).
- Plans: `docs/roadmap.md` only. Nowhere else.
- Labs: `lab/<name>/` (slice1, stage3, pgha, k8s, oracle; overhead and obi
  are one-off measurements). Each lab keeps its evidence in `results/runs.jsonl`.
- Shared lab code: queries and rules with unit tests in `packs/<component>/`,
  the scenario harness in `lab/scenarios/lib-core.sh`. A new lab reuses these
  instead of copying another lab's files.
- Long-running targets observed rather than broken: `targets/<name>/` (homelab
  and box, ADR 0011); their evidence is `results/windows.jsonl`, not `runs.jsonl`.
- The LLM layer's generic parts (ADR 0012): `agent/` (the diagnosis event, `agent/event/`).
- Repository tooling: `mise.toml`, `scripts/`, `.github/`.
- `CLAUDE.local.md` is machine-specific and gitignored.

## Working rules

- Conventional Commits (feat, fix, docs, chore, ci, build, refactor, perf,
  test, revert; optional scope; `!` for breaking). The PR title is the
  squashed commit message.
- Every change is a short-lived branch and a pull request, squash-merged; no
  direct pushes to `main` (the ruleset enforces it). An agent may merge an
  ordinary PR once `check` and `semantic-title` are green and the audit
  (the tier chosen by the `audit` skill: light, standard or risky) passed.
- A release is a closed milestone (a roadmap section with every item
  closed), not a session, and it follows a full chain (below), so there is at
  most one a month. release-please keeps its PR open and accumulates the
  changelog; only the owner merges it. An agent never merges a release PR; it
  says when one is ready, and only after `scripts/check-evidence.sh --strict
  --full` passes for every lab; CI checks it on release-please PRs.
- A roadmap item is done when the scenarios that fire the signals it adds or
  changes passed together with the lab's `control` as one suite on `main`
  (`lab/scenarios/run-suite.sh <lab> <scenario>... control`; the lab's
  `scenarios` task in `mise.toml` shows the environment it needs) with the
  results committed, its dashboard shows the signal, and its README states
  the prerequisites; an item without a lab signal closes on the criterion the
  roadmap gives it. Any other change that reaches a lab runs, after its merge
  and on `main`, what `scripts/affected-scenarios.sh <lab> <commit>~1
  <commit>` names for its squashed commit, and `control`; where that answers
  `ALL`, the scenarios whose behaviour the change was meant to alter and
  `control`; the weekly `control` below is the one exception.
  `mise run lab:affected <lab>` and the `scenarios:affected` tasks
  count from the lab's last accepted evidence (the full suite and the
  targeted suites `scripts/check-evidence.sh` accepts after it), so after a
  change that maps to `ALL` they name the whole suite; that run is then left
  to the chain.
- The full chain (every lab's full suite) runs at most once a month,
  detached, and no roadmap item waits for it (owner, 2026-12-23). Dependency
  updates that reach a lab (Collector, database, backend and operator
  versions) are held and merged together just before it. When a suite fails
  in the chain, the fix is merged and every lab that
  `scripts/check-evidence.sh --full` then calls stale runs again; that is
  still the same chain. A release needs the chain to be the last thing that
  reached a lab: any other change that reaches a lab, merged after the chain
  has started and before the owner has merged the release PR, moves the
  release to the next chain. So when a release is due, prefer work that does
  not reach a lab between the chain's start and the owner's merge; when none
  is left, or the owner says the release can wait, go on with lab work and
  tell the owner that the release has moved. Between two chains
  `scripts/check-evidence.sh --strict` may call a lab stale; the accepted
  price is that a regression in an alert nobody touched is found at the next
  chain, not at the next pull request.
- Once a week, before the review round, `control` alone runs on stage3, pgha
  and k8s, each updated to `main` first, and the results are committed (owner,
  2026-12-24). A change that reaches these three labs only through a shared
  pack, and whose own scenarios and `control` passed on slice1, needs no
  other run there until the chain; an alert that only one of the three can
  fire still runs its scenario there. A lab that no change reached since its
  last `control` needs none that week.
- No heavy work (the unit tests of a whole pack, `packs:sql-test`, the event
  builder's whole test file, `check:evidence`, an image build, an evaluation)
  runs beside a suite or the chain on the machine that hosts the labs, in any
  session (owner, 2026-12-26). Work for that time is written, audited and
  tested by the light checks; a commit whose checks include a heavy one waits
  for the end of the suite or of the whole chain. Only a fix the chain itself
  needs is checked and merged during it, while no suite runs.
- A review round runs once a week, or when a numbered roadmap section closes
  if that comes first (owner, 2026-12-24): the strongest model the owner has
  reads what changed since the last round (merged pull requests, evidence
  records, agent reports) against the roadmap, read-only, and returns
  findings and advice. Its must-fix findings are fixed before new roadmap work starts, a
  change it proposes to the roadmap goes through a pull request, and a
  finding that would reverse an owner decision is put to the owner as a
  question. How a round is started on this machine is in `CLAUDE.local.md`.
- Documents describe what runs. Plans go only in `docs/roadmap.md`.
- Depth before breadth (ADR 0001): finish the first PostgreSQL slice before a
  second engine or topology. Check breadth requests against the ADR.
- Metric, attribute and alert names follow the naming contract, ADR 0006.
- Prefer standard upstream building blocks over custom code (ADR 0001, 0003).
- Licences (ADR 0004): everything is Apache-2.0; no GPL or AGPL in what the
  project ships or builds. SQL or configuration copied from another project
  records source file, upstream licence and commit next to it, and the
  upstream licence is read from its `LICENSE` file, not assumed.
- Before a commit the checks that read the changed files must pass
  (generated references, evidence and navigation checks included; new files
  `git add`ed first, the linters read `git ls-files`). The full set,
  `mise run check`, runs in CI, which must be green before merge; it is not
  run on the machine of the labs (owner, 2026-12-26). For a branch that
  changes nothing but result files (`lab/*/results/`, `targets/*/results/`),
  `docs/runbooks/` and `docs/roadmap.md` those checks are
  `mise run check:evidence`; such results may also go with the next pull
  request.
  `mise run eol` needs network and is run separately.
- No emoji. English in repository files.
- Never commit secrets. Credentials come from 1Password `op://` references
  injected per command.
- Mark assumptions and unconfirmed versions as such.
- Every workflow action is pinned by full commit SHA with a version comment.

## Keeping it real

An earlier private project on the same theme was judged AI slop by more than
half of the reviewers the owner asked: 47% of its lines were Markdown and nothing it
promised ran end to end. These are habits to keep, not gates:

- Running code and lab evidence come first; prose follows them. A page is
  written when the thing it describes runs, or when it explains a source that
  was actually read.
- Every claim about OpenTelemetry or database behaviour names its source: a
  spec or semantic-conventions version, an upstream file at a commit, a
  database doc for a major version, or a lab run. Unchecked claims are marked
  as such or left out.
- Prefer generated reference (metric lists, config reference) over
  hand-written copies that drift.
- Say a thing once and link to it; do not restate ADRs elsewhere.
- No placeholder pages, no "coming soon", no summaries of summaries. Shorter
  beats complete; delete rather than pad.
- Before a release, reread what changed and ask whether a sceptical reviewer
  would call it padding. Cut what they would.
