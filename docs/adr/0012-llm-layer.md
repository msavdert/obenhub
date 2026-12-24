# ADR 0012: An LLM layer - read-only agent, memory repository, evaluation

- Status: Accepted (2026-12-21, with the changes listed under Amendments)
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
2. **Three places.**
   - obenhub works without an agent and calls no model. It owns the
     telemetry, the labs and scenarios with their answer keys, and the
     diagnosis event (decision 4), which is deterministic code.
   - A public agent repository, `obenhub-sre` (Apache-2.0), owns everything that calls a
     model: the runners, prompts, generic skills, the judge and the
     evaluation results. It opens when phase 0 of the roadmap ends (since
     2026-12-24 the item "The agent repository" in the roadmap's section 7);
     until then that code stays in `agent/eval/`.
   - Each installation keeps its own memory repository for what is specific
     to it: systems, incidents, learned runbooks, decisions. Site data never
     enters the two public repositories.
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
5. **Standard parts for the rest.** HolmesGPT investigates alerts and is
   replaceable if the evaluation shows a reason. A report, a digest or a
   memory page is one model call that returns structured output; code
   validates it and writes the file. Tool access is through upstream toolsets
   or MCP servers. Own code is limited to the diagnosis event, the writer and
   the evaluation glue.
6. **No dependence on one model vendor.** Hosted APIs and local models behind
   an OpenAI-compatible endpoint are the paths a user gets. Claude Code and the
   Antigravity CLI are optional runners for a person who has them; a user's
   subscription login is never handled by the project. A runner reads
   telemetry only when its tools are limited to a named read-only set, shown by a
   test. Keys are injected per command, in a workspace with a monthly spend
   limit. Which model runs where is decided by the evaluation, not assumed.
7. **Evaluation like lab evidence.** Fault scenarios with known causes are the
   evaluation set. Each run records scenario, model, condition (tools only, or
   tools plus the diagnosis event), whether the named cause matches the known
   one, tokens and cost, in a JSONL file like `results/runs.jsonl`. A model or
   prompt change is adopted only after it runs on that set.
8. **Gates before wider use.** Lab scenarios first; then shadow mode on Acme,
   a fictional company laid over the labs (business schema, load, changes,
   owners, history), where the agent writes and the owner grades; then other
   estates. The homelab alone gives too few cases: from 2026-12-06 to
   2026-12-21 it delivered alerts on three days, the set-up and two host
   reboots. Acme's load and faults stop while an evidence suite runs. Each step
   needs the previous one's results recorded.
9. **Safety.** Telemetry and log text is data, never instruction: a log line
   can carry an attacker's words, which is why decision 1 matters. The process that reads telemetry holds no
   Git credential, and the one that writes to Git has no telemetry tools, so a
   log line cannot become lasting knowledge without validation. The agent cannot
   change its own permissions, CI or runner configuration. No secrets
   in prompts; values are redacted before they leave the box. Every agent run
   is itself observed (tokens, cost, tool calls), using the GenAI conventions
   pinned to one version and marked experimental.

10. **The agent improves the system through pull requests.** What it learns
    from incidents and gradings becomes proposals: a runbook written or
    corrected, a rule threshold, a missing signal, a dashboard panel. Site
    matters go to the memory repository. The agent holds no credential for a
    public repository, which would be a path for site data to leak; a person
    carries generic improvements there. Each pull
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
12. **Write access is a separate programme.** Not before the proposals of
    phase 3 are graded, in the labs only, and after an ADR of its own: a
    program without a model runs one of a few predefined actions after a
    person approves it, with its own credential. Failover, DDL and parameters that
    need a restart are never in that list.

What the memory holds, beyond incident reports: a periodic digest (capacity
trend, backups, certificates, versions near end of life), alert quality
(rules that never fire, flap or fire without action, with evidence),
change history correlated with incidents, upgrade notes read against the
inventory (release notes that break something here), postmortem drafts, and
answers to questions asked in issues. The order is in `docs/roadmap.md`.

## Amendments

2026-12-21, after the L2 evaluation and two independent reviews of the whole
idea: decisions 2, 5, 6, 8, 9 and 10 changed, decision 12 added. Read on that
day for them: HolmesGPT 0.50.0 documents providers through LiteLLM, no memory
the agent writes, no Oracle toolset, and scheduling only through an alpha
Kubernetes operator; Anthropic does not permit a third-party project to offer
Claude.ai login or route requests through a user's plan
([legal and compliance](https://code.claude.com/docs/en/legal-and-compliance)).

## Consequences

- The last consequence of ADR 0001 (AI root-cause analysis out of scope) no
  longer applies; this ADR replaces it.
- Two more repositories exist: the public agent repository, which documents
  the memory layout, and one memory repository per installation. The one of
  Acme can be public, because the company is fictional.
- Spend is real and recurring: the workspace limit caps it, and the
  evaluation records cost per run so the choice of model can be judged.
- Oracle has no upstream agent toolset; it is reached through the backend's
  series and logs until one exists.
- The OpenTelemetry GenAI conventions may still change; the pinned version is
  recorded with the data.
