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
- Long-running targets observed rather than broken: `targets/<name>/` (homelab,
  ADR 0011); their evidence is `results/windows.jsonl`, not `runs.jsonl`.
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
- A release is a closed milestone (a stage's closing criterion met), not a
  session. release-please keeps its PR open and accumulates the changelog;
  only the owner merges it. An agent never merges a release PR; it says when
  one is ready, and only after `scripts/check-evidence.sh --strict --full`
  passes for every lab.
- A stage or roadmap item is done only when `scripts/check-evidence.sh
  --strict <lab>` passes (a full suite plus targeted suites of the scenarios
  the later changes affect, all on `main`, results committed), the control run
  used the same rules, its dashboard shows the scenarios, and its README states
  the prerequisites. After an ordinary PR only the affected scenarios run:
  `mise run lab:affected <lab>` lists them, `mise run lab:scenarios:affected`
  (slice1) and `lab:<lab>:scenarios:affected` run them. A release, and the end
  of a dependency update batch, need `--strict --full` on every lab (a full
  suite with no change that affects the lab since); CI checks it on
  release-please PRs.
- Documents describe what runs. Plans go only in `docs/roadmap.md`.
- Depth before breadth (ADR 0001): finish the first PostgreSQL slice before a
  second engine or topology. Check breadth requests against the ADR.
- Metric, attribute and alert names follow the naming contract, ADR 0006.
- Prefer standard upstream building blocks over custom code (ADR 0001, 0003).
- Licences (ADR 0004): everything is Apache-2.0; no GPL or AGPL in what the
  project ships or builds. SQL or configuration copied from another project
  records source file, upstream licence and commit next to it, and the
  upstream licence is read from its `LICENSE` file, not assumed.
- `mise run check` must pass before a branch's first commit. Later fixes on the
  same branch (audit rounds, rebase conflicts) run the checks that read the
  changed files (generated references, evidence and navigation checks included;
  new files `git add`ed first, the linters read `git ls-files`) and are
  committed only when those pass; CI's `check` runs the full set and must be
  green before merge.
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
