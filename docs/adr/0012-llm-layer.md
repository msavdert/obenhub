# ADR 0012: An LLM layer - read-only agent, memory repository, evaluation

- Status: Proposed
- Date: 2026-12-20

## Context

The owner wants obenhub to be the base layer for language-model agents: an
agent watches the whole estate, reports to a person when something breaks,
writes and corrects runbooks, recommends fixes and improvements, and keeps
what it learns as the organisation's memory. People read what it writes,
correct it and ask it to write more.

ADR 0001 kept AI-assisted root-cause analysis out of scope until the
telemetry it would read exists and has been validated by fault scenarios.
That condition now holds: five labs fire their alerts from fault scenarios
with recorded evidence (`lab/README.md`), and the homelab target is observed
continuously (ADR 0011).

What was read before this decision (2026-12-20; secondary sources marked):

- HolmesGPT 0.50.0 (github.com/HolmesGPT/holmesgpt, release page; year not
  shown on the page): Apache-2.0, CNCF sandbox, toolsets for
  VictoriaMetrics, VictoriaLogs and PostgreSQL, Alertmanager as an alert
  source, a model-comparison eval runner. No Oracle toolset.
- `mcp-victoriametrics` and `mcp-victorialogs` (VictoriaMetrics organisation,
  Apache-2.0): read-only APIs exposed as MCP tools.
- OpenTelemetry GenAI semantic conventions: status Development, moved to
  `open-telemetry/semantic-conventions-genai` with semconv v1.42.0
  (secondary: Dash0, 2026-09-14).
- ORCA-bench (arXiv 2607.28545, abstract): on an OpenTelemetry testbed,
  reducing the context given to the agent lowers root-cause accuracy by 19 to
  50 points; the best agents reach 25.3% on medium and 10.0% on hard tasks.
- HolmesGPT eval history pages (secondary, preview builds, test sets differ
  between runs): Haiku 4.5 10 to 20 points below Sonnet at about a quarter of
  the cost per test.
- No study found that compares data quality against model size for root-cause
  analysis on observability data. The labs can measure it, because every
  scenario has a known cause.

## Decision

1. **Read and report only.** The agent changes no monitored system. Its
   access to databases, hosts and the backend is read-only and enforced by
   the credential (a monitoring role, a read-only API), not by a tool flag.
   It writes only to Git: the memory repository (decision 3) and pull
   requests (decision 10). Proposing a change is allowed; merging it or
   carrying it out is a person's act.
2. **Two places.** obenhub (public, Apache-2.0) ships the generic parts: the
   diagnosis event (decision 4), the agent configuration, the evaluation set
   and how to run it. Each installation keeps its own memory repository,
   private, for what is specific to it: systems, incidents, learned runbooks,
   decisions. Site data never enters the obenhub repository.
3. **The memory repository is a Git repository the agent maintains.**
   - Markdown with YAML front matter, one page per thing: a system, an
     incident, a runbook, a recommendation, a decision, a digest.
   - Every factual claim cites its evidence: a query with its time range, a
     file, a run record. A page carries `last_verified`; the agent re-checks
     stale facts.
   - The agent commits reports (incidents, digests) directly. Anything that
     changes how a person acts (a runbook, a recommendation, a correction to a
     system page) goes as a pull request that a person merges.
   - People talk to it through issues and review comments. A correction
     becomes a lesson page that later runs read.
   - Git history is the audit trail of what the agent believed and when.
4. **A diagnosis event per alert group.** When an alert fires, obenhub builds
   one structured, versioned document: the alert and its labels, the series
   the rule reads over a window before and after, the log lines of the same
   target, the runbook section, the inventory entry and recent changes. Names
   follow ADR 0006. PostgreSQL first. This is the part obenhub owns; it is
   what the context finding above points at.
5. **Standard parts for the rest.** The agent loop is HolmesGPT for the
   first evaluation; tool access is through upstream toolsets or MCP servers.
   obenhub writes its own code only for the diagnosis event, the memory
   writer and the evaluation glue. The loop is replaceable if the evaluation
   shows a reason.
6. **Models are a parameter.** Anthropic API through a key in 1Password,
   injected per command, in a workspace of its own with a monthly spend limit
   set by the owner. Which model runs where is decided by the evaluation, not
   assumed.
7. **Evaluation like lab evidence.** Fault scenarios with known causes are the
   evaluation set. Each run records scenario, model, condition (tools only, or
   tools plus the diagnosis event), whether the named cause matches the known
   one, tokens and cost, in a JSONL file like `results/runs.jsonl`. A model or
   prompt change is adopted only after it runs on that set.
8. **Gates before wider use.** Lab scenarios first; then the homelab in
   shadow mode, where the agent writes and the owner grades; then other
   estates. Each step needs the previous one's results recorded.
9. **Safety.** Telemetry and log text is data, never instruction: a log line
   can carry an attacker's words, which is why decision 1 matters. No secrets
   in prompts; values are redacted before they leave the box. Every agent run
   is itself observed (tokens, cost, tool calls), using the GenAI conventions
   pinned to one version and marked experimental.

10. **The agent improves the system through pull requests.** What it learns
    from incidents and gradings becomes proposals: a runbook written or
    corrected, a rule threshold, a missing signal, a dashboard panel. Site
    matters go to the memory repository, generic ones to obenhub. Each pull
    request carries one change, passes the same checks as any other, and a
    change to a rule or query comes with the test or lab run that shows it.
    The agent never merges, and branch protection enforces it. How many of
    its proposals are merged unchanged is recorded as a measure of its
    quality.
11. **Written for the person who decides.** Everything the agent writes for
    people is plain and short: what happened or what changes, why, the
    evidence as links, the risk, how to check it and how to undo it, in
    that order and in fixed headings. No jargon a reader of the runbook
    would not know, no padding, no hedged filler. The language of a memory
    repository is its readers' choice; obenhub stays in English. Readability
    is graded with correctness in the shadow mode of decision 8.

What the memory holds, beyond incident reports: a periodic digest (capacity
trend, backups, certificates, versions near end of life), alert quality
(rules that never fire, flap or fire without action, with evidence),
change history correlated with incidents, upgrade notes read against the
inventory (release notes that break something here), postmortem drafts, and
answers to questions asked in issues. The order is in `docs/roadmap.md`.

## Consequences

- The last consequence of ADR 0001 (AI root-cause analysis out of scope) no
  longer applies; this ADR replaces it.
- A second repository exists per installation; obenhub documents its layout
  and ships nothing site-specific.
- Spend is real and recurring: the workspace limit caps it, and the
  evaluation records cost per run so the choice of model can be judged.
- Oracle has no upstream agent toolset; it is reached through the backend's
  series and logs until one exists.
- The OpenTelemetry GenAI conventions may still change; the pinned version is
  recorded with the data.
