# Roadmap

The only place for plans, open items only: what runs is described in
`lab/README.md` and each lab's README. Scope and order are
decided in [ADR 0001](adr/0001-goal-and-scope.md).

## Next

Every lab has a full suite recorded on `main`; the evidence is in each lab's
`results/runs.jsonl` and `scripts/check-evidence.sh --strict <lab>` verifies
it (`--full` for a release). The order below was decided by the owner on
2026-11-19 after a review of release 0.17.0 (`9aa8c51`) and replaces the
order of 2026-11-12: the packs leave the lab before PostgreSQL 19 arrives.
Each item names the files it starts from and a criterion that is checked by
running something. Items marked "by reading" were found in the source and
are reproduced by a test before they are fixed. Within phases B and C the
items land back to back and share one full suite chain, which also carries
the held dependency update batch and closes a release. That chain ran on 2026-11-22
with the update batch of #145: slice1 `slice1-20261122T073739Z-4f6f8a9`,
stage3 `stage3-20261122T110328Z-4f6f8a9`, k8s `k8s-20261122T121116Z-4f6f8a9`,
pgha `pgha-20261122T140350Z-4f6f8a9` and oracle
`oracle-20261122T174237Z-c0e174e` passed, and `scripts/check-evidence.sh
--strict --full` passes.

### A. Tooling and documents, no lab run

- [x] A2 Affected-scenario mapping (`scripts/affected-scenarios.sh`,
      `scripts/evidence-paths.sh` and the test), before any pack edit. Today
      one changed alert in a pack reruns every scenario of every lab that
      uses the pack (about 7 h for the `postgresql` pack), and a changed
      shared Patroni scenario maps to all scenarios of all five labs (by
      reading: `links()` keeps only targets under the lab's own
      `scenarios/`). Wanted: a changed alert maps to the scenarios whose
      `EXPECT` or `ALLOW` name it, plus `control`; a shared Patroni scenario
      maps to its linked scenario in stage3 and pgha and to nothing
      elsewhere; comment-only and annotation-only changes (in an alerting
      config file `control` since 2026-11-28: they change `config_sha256`),
      `versions.sh` and `upstream-receiver-metrics.txt` map to nothing (`versions.sh` to ALL under `--full`); a Grafana-only change
      maps to `lab:<lab>:panels`; a test derives the cross-lab mounts from
      the Compose files and compares them with `evidence_extra_paths`. Done
      when `mise run lab:affected-test` has a case for each
- [x] A3 Documents that drifted: site navigation, `README.md`, the plans in
      ADR 0002, the etcd version, the pgha `leader-killed` outcomes, the
      oracle suite of record, the k8s tool versions in its README (the
      `mise.k8s.toml` comment moved to A4) and the pgha load rate
      comment. `mise run docs:nav-check` now fails on a page missing from the
      navigation (`zensical build --strict` does not)
- [x] A4 Renovate raised `kubectl` to 1.37.2 against a 1.36.4 kind node
      although `renovate.json` means to hold minors back: its rule matched
      `kind` and `kubectl` by `matchPackageNames`, which matches the package
      name (`kubernetes-sigs/kind`, `kubernetes/kubernetes`), not the
      dependency name. The rule names the package names now; kubectl stays
      at 1.37.2 (within the skew policy; the k8s suite of record ran after #94, and
      `up.sh` checks each tool against its pin).
      `affected-scenarios.sh` treats comment-only TOML changes as nothing
- [x] A5 `release-evidence` as a required check on `main` (owner,
      2026-11-19; the ruleset requires it next to `check` and
      `semantic-title`)
- [x] A6 `lab/obi` and `lab/overhead` reduced to their results pages and
      scripts (`results/cells`, `contaminated-2026-11-06`,
      `2026-11-07-old-pack`)

### B. Defects that need lab runs

- [x] B1 Oracle. `OraclePrimaryChanged` also fires when a primary is
      demoted: the role is an attribute of `oracledb.database.primary`, and
      the `fsfo-failover` record of suite `oracle-20261118T202631Z-37e22f2`
      shows a firing at the reinstate, without a promotion.
      `oracledb.backup.failed` counts a database backup for one kind where
      `oracledb.backup.age` counts it for both, and has no tie-breaker
      (`packs/oracledb-backup/queries.yaml`). The inventory has no
      gateway and no `obenhub.upstream`
      (`lab/oracle/mon/vmalert/inventory.yml`). The `sql_query` receivers in
      `lab/oracle/files/otelcol-obs.yaml` set no `max_open_conn` (ADR 0003).
      The account query matches only `C##OBENHUB\_%`. Done when a unit test
      covers a demotion without a promotion and the backup kinds, and the
      oracle suite passes. Done in #123 and suite
      `oracle-20261119T153131Z-4ac9423` (12 of 12; `fsfo-failover` fired
      `OraclePrimaryChanged` twice, for the two promotions). The backup
      kinds are tested on the rule; the SQL itself only by the suite
- [x] B2 PostgreSQL and Kubernetes rules. The logical-replication rules
      used `increase()` without the counter-start handling the pack
      documents (`PostgresDeadlocks`); moved into `packs/postgresql/rules.yml`
      with last-minus-first and a unit test (C2).
      `KubernetesNodeNotReady` names its node in
      `service.instance.id`, and stage3, pgha and k8s give the `postgresql`
      receiver the database `app` too; done when the full suites of
      stage3, pgha and k8s pass with them (chain of 2026-11-22)
- [x] B3 Harness (`lab/scenarios/lib-core.sh`, `run-suite.sh`, each lab's
      `lib.sh`), with a test per item (`mise run lab:harness-test`, stub
      VictoriaLogs and Alertmanager): the precondition fails when running and
      declared images differ (slice1, stage3, k8s; the record gains
      `running_images`); the unexpected-alert window runs from the end of the
      previous scenario of the suite (`window_start`); `control` sends a
      synthetic alert and counts database log records; resolution is searched
      from detection (`resolved_before_revert`). Done when every lab's full
      suite passes with it (chain of 2026-11-22)
- [x] B4 slice1 Alertmanager: slice1 had its own copy with inhibit rules,
      which race with delivery (`lab/mon/alertmanager.yml`); each was already
      covered by a guard in the rule expression. slice1 now mounts the shared
      file and `scripts/test-alertmanager.sh` checks that nothing is
      inhibited; done when the full slice1 suite passes with it (chain of 2026-11-22)

### C. Packs usable outside the lab

- [x] C1 `lab/packs` moves to `packs/`, paths only (scripts, `mise.toml`,
      lab mounts, tests, generated reference, Renovate file patterns). Done
      when `git grep lab/packs` is empty, `mise run check` passes and every
      lab's full suite passes with it (the mounts changed) (chain of 2026-11-22)
- [x] C2 What the labs kept moved into packs: the logical-replication rules
      (`packs/postgresql`, counter start as in `PostgresDeadlocks`), a
      `pgbouncer` pack, the PostgreSQL, Patroni and CloudNativePG dashboards,
      and `packs/postgresql/monitoring-role.sql` (slice1, stage3, pgha; k8s
      keeps its CNPG managed role, `lab/overhead` its own copy). Done when
      every lab's full suite passes with it, slice1, stage3 and pgha rebuilt
      first (the role SQL runs only at bootstrap). Every full suite passed
      (chain of 2026-11-22); slice1 and stage3 were rebuilt before it, pgha
      was wiped and rebuilt after it (#154) and suite
      `pgha-20261122T215002Z-8037e39` passed 16 of 16 with the role from
      bootstrap (`monitor_role_errors` 0)
- [x] C3 Identity, with an amendment to ADR 0006 first. Every join in the
      `postgresql` pack is on `service.instance.id` alone (13 places), so
      two clusters with a `pg-1` in one backend break the rules, and a
      recreated pod has two series for a few minutes. `obenhub.cluster.name`
      becomes mandatory, joins use cluster, instance and pod UID where
      present, the backend-wide guards (`PostgresStandbyNotStreaming`, the
      etcd member count) become per cluster, and a rule fires on a target
      without a cluster. Done when unit tests with two clusters sharing an
      instance name, and with two pod UIDs for one instance, pass. The tests
      are `packs/{postgresql,patroni,etcd}/tests/*identity.yml`; the stage3
      and pgha etcd resources now carry `stage3-etcd` and `pgha-etcd`, and
      the lab suites run in the chain
- [x] C4 Thresholds: a production default in the rule and an optional
      override series, in one form everywhere, `<expr> > on() group_left()
      (obenhub.<component>.<thing>.limit{...} or on() vector(<default>))`,
      as `packs/etcd/rules.yml` does since #113. 29 limit series in the
      postgresql, oracledb-dg, host, etcd and pgbouncer packs (the patroni
      pack has none: `PatroniReplicaNotEligible` must equal Patroni's
      `maximum_lag_on_failover` and the collection interval and boot window
      stay literal, each with its reason beside it); the owner set each
      production value on 2026-11-20. The labs keep today's values as
      override series in a `<component>-parameters` group of their
      inventory; the dashboards draw the same series (with the same fallback)
      as a dashed line. `docs/reference/<pack>-pack-alerts.md` has a
      generated Thresholds table (series, selector, default, unit,
      comparison) and `scripts/gen-pack-alerts.py` fails on a `.limit`
      series in any other form. Every pack has `tests/thresholds.yml` (the
      defaults, and an override that moves the limit; a tiered rule's
      warning band follows its critical limit) and every lab a
      `limits.yml` test of its own values
- [x] C5 Collection interval: the rules assume 15 s (windows of 30 s in 17
      places, which cannot hold at 60 s). Each pack README that sizes windows
      to its interval (postgresql, pgbouncer, patroni, cnpg, oracledb-dg,
      oracledb-backup) states the interval per source and that a window holds
      at least two collections. `PostgresCollectionIntervalTooLong`,
      `OracleCollectionIntervalTooLong`, `PgbouncerCollectionIntervalTooLong`
      and `PatroniCollectionIntervalTooLong` fire when the samples of the
      target's heartbeat series are on average more than 20 s apart
      (`scrape_interval()` over 5 m, held 10 m); the tests are
      `packs/{postgresql,oracledb-dg,pgbouncer,patroni}/tests/collection-interval.yml`.
      Every window was checked against the interval of its own source (the
      `oracledb` receiver at 30 s, the backup queries at 60 s). The second,
      slower `sqlquery` tier for catalog-heavy queries moved to F1: no
      current query scales with the number of relations, so a tier now
      would be an empty placeholder
- [x] C6 `description` and `runbook_url` on every alert (94 today; all
      carry both and `lint:alert-docs` enforces it), a runbook page only
      for alerts a scenario fires, with the SQL or LogsQL to look at first;
      the runbook pages are in `docs/runbooks/`
- [x] C7 One complete Collector fragment per pack, checked by
      `lint:otelcol`, and inventories generated from a target list,
      byte-equal to the hand-written ones; the fragments are
      `packs/<pack>/otelcol.yaml` on `packs/otelcol-base.yaml` (VM) or
      `packs/otelcol-base-k8s.yaml`, the target lists `lab/<lab>/targets.json`
      (`lab:inventory-check`)

### D. Install path

- [x] D1 `deploy/compose`: the backend and gateway of `lab/mon` on their
      own; Collector configuration for a host and values for the upstream
      Helm chart; an Alertmanager example that routes by severity and has a
      dead-man route for `Watchdog` (stack started clean: every pack's rules
      loaded without a parameters group, `Watchdog` routed to `deadman`, the
      gateway refuses a client without a certificate, a host Collector
      reaches it, `helm template` renders both values files)
- [x] D2 An install test without lab files: a plain PostgreSQL container
      and D1 with production defaults; the heartbeat is there, nothing but
      `Watchdog` fires, the dashboard panels have data
      (`mise run deploy:install-test`, run of 2026-11-20 on 119ff5c, clean
      tree: pass in 844 s; only `Watchdog` firing after a 720 s settle,
      `CollectorAbsent` of the host Collector only in its first 18 s, six
      dead-man notifications 60 s apart, 28 panels with data, 15 empty by
      design, 2 replication slot panels accepted empty; line in
      `deploy/results/runs.jsonl`)
- [x] D3 Quick start on slice1 and the install guide: a stranger reaches a
      fired and resolved alert in under 15 minutes, timed on a clean VM
      (`docs/guides/quick-start.md` run as written on 2026-11-22 on a clean
      Debian 13.7 VM at `2eabe0c`: 539 s of commands, `replay-paused` fired
      in 111.7 s and resolved in 58.3 s, no unexpected alert; reading time
      not measured). These are the first Guides pages on the docs site;
      further Learn pages follow, each for a scenario that runs
- [x] D4 pgha and oracle read their addresses from an untracked file
      (`lab/pgha/nodes.sh`, `lab/oracle/gateway.sh` and `pair.sh`, copied
      from the tracked `*.example.sh`), so that the labs run elsewhere on a
      clean tree (`mise run check` passes in a fresh clone without the three
      files; the scripts stop with one line naming the example to copy);
      done when the full suites of pgha and oracle pass with it, in the
      chain of phases B and C (chain of 2026-11-22)

### E. PostgreSQL versions

- [x] E1 The pack's queries run against a throwaway container of every
      supported major in `mise run check`, and a generated diff lists the
      views and columns the packs read that changed between two versions
      of an engine (PostgreSQL majors; Oracle release updates and 19c
      against 26ai), run when Renovate or the EOL check brings a new
      version. Queries carry the versions they support.
      PostgreSQL: `mise run packs:sql-test` (in check) and
      `packs:catalog-diff`. Oracle has no 19c container, so
      `packs:oracle-sql-test` and `packs:oracle-catalog-diff` run on the
      lab databases over ssh, outside check (2026-11-24: every query ran
      on 19.32, 19.33 and 26ai; one column widened, see
      `packs/oracledb-dg/README.md`)
- [x] E2 PostgreSQL 19 as the major slice1 runs its suite on, once the
      `postgresql` receiver, pgBackRest and the official image support it
      (checked 2026-11-24 on the rebuilt slice1: `postgres:19.0-trixie`,
      pgBackRest 2.60.1 stanza and backups, Collector 0.165.0 without
      receiver errors). The full suite runs on one major; the other
      supported majors are covered by E1 (suite
      slice1-20261124T044836Z-562a6a1, 27 of 27 on 19)
- [x] E3 The one query that needs PostgreSQL 18
      (`pg_stat_subscription_stats` conflict columns,
      `packs/postgresql/README.md`) is gated by version, so the pack
      runs on 17, and on 16 if E1 passes there (2026-11-24: reads
      on 15 to 19, checked by `packs:sql-test`, #164)
- [x] E4 `CDB26` (26ai, no standby) in `lab/oracle` as a compatibility
      check of the receiver and the pack queries, not a second suite (ADR
      0008 decision 3; `lab:oracle:cdb26-check`, result in
      `lab/oracle/README.md`)

### G. Monitoring a database obenhub did not build

Added by the owner on 2026-11-26 and placed before F2, F3 and F5 on the
same day; F4 finishes first, its measurement has already run. The
question each item answers:
someone already runs a database on a VM, in Docker, on Kubernetes or as a
managed service, and wants it watched by one backend and one Grafana. The
labs keep a backend each so their scenarios do not see each other;
`deploy/compose` is the single backend (it already provisions the host,
postgresql, patroni, cnpg and oracledb-dg dashboards).

- [x] G1 One guide, "Monitor what you already run", with one page per
      target kind: VM or bare metal (today's `docs/guides/monitor/vm.md`),
      a PostgreSQL container, PostgreSQL on Kubernetes (Helm values in
      `deploy/helm/`, a plain StatefulSet and CloudNativePG) and a managed
      service (Stage 5 below supplies the evidence). A table of what changes
      on the database: `pg_monitor` through
      `packs/postgresql/monitoring-role.sql` is required; the
      `pg_stat_statements` signals need `shared_preload_libraries` (a
      restart) and `CREATE EXTENSION`, and are skipped without them
      (`packs/postgresql/queries.yaml`); `pg_hba.conf` and network reach.
      Criterion: each page is followed by a test against a target built
      without this repository's lab files (a stock `postgres` image, a
      StatefulSet on kind, the Stage 5 free service), all reporting into
      one `deploy/compose` backend. All four pages run
      (`deploy:vm-test`, `deploy:install-test`, `deploy:k8s-test`,
      `deploy:managed-test` on the Supabase and Aiven free services,
      2026-11-28, commit `76dd85f`)
- [x] G2 Oracle from empty VMs: scripts under `lab/oracle/build/` that take
      three blank Oracle Linux 9 VMs to what `lab/oracle/README.md` lists
      today (19c home, `CDB19` and `CDB19B`, physical standbys by RMAN
      duplicate, broker with fast-start failover, observers on
      `ora-dg-obs`, `CDB26`). Source: the owner's lab runbooks (OL9
      template, 19c and 26ai install via AutoUpgrade, the 19c Data Guard
      lab of 2026-11-04/05), turned into scripts. Criterion: the VMs rebuilt from the clean snapshot by the
      scripts alone, then the oracle full suite passes.
      Done 2026-12-01: `build.sh all` built three blank clones of the OL9
      template on 2026-11-30 (#221); the first suite failed `fsfo-failover`
      because the build left `network/admin` of each home empty, which was
      fixed on the VMs and in the build (#228), after which
      `build.sh all --plan` reads 0 steps to run and
      `oracle-20261201T173420Z-097e122` passed 13 of 13 (#230)
- [x] G3 Oracle in the G1 guide: the monitoring user and grants of
      `lab/oracle/scripts/provision.sh` as a standalone script, the
      Collector fragment, and an install test against an Oracle the lab
      did not provision (the 26ai Free container;
      `docs/guides/monitor/oracle.md`, `deploy:oracle-test`)

### F. Depth

- [x] F1 Query-level telemetry from `pg_stat_statements` (an ADR on
      cardinality first; database-level totals and a bounded top-K, never a
      series per `queryid`), autovacuum and dead tuples, wait events.
      First step: read what the pinned `postgresqlreceiver` already emits
      for dead tuples, vacuum counts and the checkpointer, and write pack
      SQL only for the rest. Autovacuum is a count per database of tables
      past their effective threshold (per-table `reloptions` honoured,
      tables without recent writes left out), a count of tables with
      autovacuum disabled, and the global `autovacuum` and `track_counts`
      settings; wait events are sessions by state, wait event type and
      wait event. The autovacuum count scales with the number of
      relations, so it is the first query of a second, slower `sqlquery`
      tier (5 minutes) so it never runs at 15 s on a busy primary; the
      pack README states that interval (C5) and the rules over it use
      windows that hold at it. Each signal comes with a scenario
      (2026-11-25: ADR 0009; slice1 suite
      `slice1-20261125T185820Z-2edce7c`, 31 of 31, with
      `statements-evicted`, `autovacuum-backlog`, `autovacuum-off` and
      `top-query`)
- [x] F2 Logs in use: every lab ships logs to VictoriaLogs and no rule or
      dashboard panel reads them. One panel and one log rule per engine
      (`PostgresAuthenticationFailures` and `OracleInternalError` in a
      second vmalert per lab, panels in both dashboards; slice1 suite
      `slice1-20261128T180430Z-bcbd739` with `auth-failures`, oracle suite
      `oracle-20261129T034125Z-bcbd739` with `alert-log-internal-error`)
- [x] F3 Host rules beyond filesystem, memory and reboot: disk I/O
      (`HostDiskIOSaturation`, pgha suite `pgha-20261129T002356Z-bcbd739`
      with `disk-saturated`); OOM kills in `HostOOMKill` (pgha suite
      `pgha-20261130T053909Z-a08712a` with `oom-kill`); restarts in
      `KubernetesContainerRestarting` (k8s suite
      `k8s-20261130T081223Z-a08712a` with `container-crashloop`); volume
      fill on Kubernetes is a known gap below
- [x] F4 The overhead measurement repeated with the current pack, after
      the `pg_stat_activity` queries (five scans every 15 s) are merged
      into one
- [x] F5 Signals taken as ideas from the dasha review (owner, 2026-11-19),
      each with a rule and a scenario, in this order: `safe_wal_size` in
      the slot query with the time until a slot is lost computed in
      MetricsQL from the WAL rate (also a candidate for the upstream slot
      work below); sequence exhaustion against the owning column's type
      ceiling, as the highest ratio per database; then, lower priority,
      lock-table saturation and a count of invalid indexes and unvalidated
      constraints. The sequence and invalid-index queries scale with the
      number of relations and use the slower tier F1 creates. The sequence
      query needs a grant in the monitoring role (C2). Slot and sequence
      done (`PostgresReplicationSlotNearLoss` with `slot-near-loss`,
      `PostgresSequenceNearExhaustion` with `sequence-near-exhaustion`,
      slice1 suite `slice1-20261128T180430Z-bcbd739`); lock-table
      saturation and invalid indexes in `PostgresLockTableSaturation` with
      `lock-table-saturated` and `PostgresInvalidIndex` with
      `index-invalid` (slice1 suite `slice1-20261129T225815Z-a08712a`);
      unvalidated constraints are a dashboard panel without a rule, see
      the pack README.
      Unvalidated constraints are a dashboard panel with no alert: `NOT
      VALID` is a deliberate migration step, not a fault
- [x] F6 A cheaper guard for the two `pg_stat_statements` queries (owner,
      2026-11-27, from the F4 measurement): they are 79-86% of the pack's
      execution time, and each runs a `pg_settings` lookup (a scan of
      `pg_show_all_settings()`) and a `pg_extension` lookup on every
      scrape. Candidates: one statement for totals and deallocation, so
      the guard runs once; a guard that avoids the settings scan while a
      role without `pg_read_all_settings` still gets no rows instead of
      an error. Done when pg_stat_statements on pg-lab shows the new
      means against the F4 ones (`lab/overhead/results/pack-cost.csv`)
      and the unit tests cover the missing-extension, not-preloaded and
      unprivileged cases
      (measured in `lab/overhead/results/results.md`, section "F6: one
      statement and a cheaper guard")
- [x] F7 Alert lead time before client impact (owner, 2026-11-30). Today
      `runs.jsonl` records when the alert fired (`seconds_to_detect`), not
      whether it fired before a client saw an error. In the scenarios
      where a client eventually fails (first candidates:
      `connections-exhausted`, `pgbouncer-client-limit`), the load client
      records the time of its first error, and the record gets
      `lead_seconds` (first client error minus detection; negative when
      the alert came late). Both scenarios are in slice1. Done when a
      targeted suite of them on slice1 records the field and
      `scripts/check-evidence.sh` prints it per scenario without failing
      on a negative value. Idea from the method of
      github.com/isaactony/postgres-monitoring (no licence file found on
      2026-11-30), read for the method only; nothing is copied.
- [x] F8 Lead time on a gradual approach (follow-up of F7). F7 measured
      negative lead in both scenarios (slice1 suite
      `slice1-20261202T031812Z-313ceb1`: `connections-exhausted` -118.0 s,
      `pgbouncer-client-limit` -110.6 s). Both faults jump from idle to the
      limit in one step, and `PostgresConnectionSaturation` and
      `PgbouncerClientSaturation` hold the ratio over `[75s:15s]` with at
      least five samples, so on a step fault the alert comes after the
      first refusal by construction; a step fault cannot show whether the
      85 % warning is early enough. Add a ramp mode to both scenarios
      (clients added at a fixed rate until refused) and record
      `lead_seconds` for the warning. Done when a targeted suite records
      it; if the warning still comes after the first refusal, shorten the
      window or add a refusal-based signal, with the rule change, its unit
      tests and the affected scenarios in the same PR. Done with
      `connections-ramp` and `pgbouncer-client-ramp`, suite
      `slice1-20261202T134151Z-08c5c32`: the warning came 82.7 s and
      74.1 s before the first refusal, 106.5 s and 118.0 s after the ratio
      passed 0.85; no rule change.
- [ ] F9 Client-side write accounting in the failover scenarios (owner,
      2026-12-10). The pgha and k8s load clients record acknowledged ids,
      missing acknowledged rows and the longest gap between acknowledged
      writes. Add three things: a count of writes the client saw fail or
      time out whose row is present on the new primary (committed but
      unacknowledged); the outage measured a second way, first client
      error to first later success, next to the longest gap, with the run
      failing when the two disagree by more than one sampling interval;
      and timestamps for promotion, new primary accepting connections and
      first client commit. Done when a targeted suite of the failover
      scenarios on pgha and k8s records the fields and
      `scripts/check-evidence.sh` prints them. Method from
      github.com/Sajish85/client-observed-write-unavailability (MIT, paper
      and CSVs only, no harness code; read 2026-12-10); nothing is copied.

Method references for F1 and F5: github.com/dbulashev/dasha is GPL-3.0, so
it is read for how a signal is derived and nothing is copied from it; the
SQL is written from the PostgreSQL documentation. Where a query is adapted
from a permissive source (postgres_dba, BSD-3-Clause; pghero and
db_verifier, MIT), ADR 0004 applies. Considered and left out: a composite
health score, an index advisor, schema linting, continuous bloat
estimation and plan comparison from `auto_explain` logs, which are
per-object diagnostics for a user interface, not signals for a metrics
pipeline.

stage3 stays in the release gate next to pgha (owner, 2026-11-19): its full
suite takes about an hour (66 minutes, `stage3-20261118T214721Z-e47dc14`),
and it is the Patroni lab that runs without the owner's VMs.

## Known gaps, accepted for now

- `leader-killed` on pgha does not require a leadership change: three of
  the four suite runs kept the old leader, one failed over
  (`pgha-20261118T225346Z-e47dc14`), and `PatroniFailoverHappened` fires on
  a timeline rise in both (`lab/pgha/scenarios/leader-killed.sh`)
- `PostgresTransactionIdWraparound` is unit-tested only; no scenario
  induces it (owner decision 2026-11-19: burning a billion transaction IDs
  tests the lab, and `pg_resetwal` tests `pg_resetwal`)
- No Kubernetes volume fill rule: the kind lab's local-path volumes
  produce no kubelet volume stats. The kubelet stats summary of the node
  (`/stats/summary`, measured 2026-11-29) lists for the pod `pg-1` only its
  `scratch-data` emptyDir, shm and the service account volume, no `pgdata`
  (owner decision 2026-11-29)
- k8s Collectors and the CloudNativePG Cluster have no resource requests or
  limits (`lab/k8s/otel`, `lab/k8s/cnpg/cluster.yaml`)
- Split-brain alerts (`PatroniMultiplePrimaries`,
  `PostgresMultiplePrimaries`) are unit-tested only, never induced in a lab
- Dashboard metric names are checked only against a running lab
  (`mise run lab:<lab>:panels`)
- Dropping the last replication slot or subscription on purpose fires
  `PostgresSeriesVanished` for up to an hour
  (`packs/postgresql/rules.yml`)
- `PDBADMIN` of `PDB19` (lab/oracle) has the `DEFAULT` profile and expires
  on 2027-05-29 (read 2026-12-04): from 2027-05-22 `OracleAccountExpiringSoon`
  fires for it and the scenario pre-flight refuses every Oracle scenario
  until its password or profile is changed
- Compose labs run without TLS, with `trust` authentication in stage3 and a
  Collector as root; pgha shows the hardened form

## Scenario gaps before the next engine

Owner decision 2026-12-17: these land before MySQL. Each scenario follows the
rules of its lab (pre-flight, revert, control run, runbook section) and is
done when a targeted suite on `main` records it.

- [ ] PostgreSQL: the data filesystem really full. `filesystem-filling`
      (pgha) stops at 7 % available, so PostgreSQL running out of space and
      its recovery have not been seen
- [ ] PostgreSQL: `PostgresXminHorizonHeld` fired by a scenario (unit tests
      only today)
- [ ] Patroni: `PatroniFailsafeActive` fired by a scenario, together with the
      upgrade to Patroni 5. Scenario `failsafe-active`: trial on stage3
      2026-12-23 (leader and timeline kept, all three nodes in failsafe), no
      suite yet; one run on pgha, no watchdog reset
- [ ] Oracle: `primary-corrupt-block` reviewed and run (designed, parked in
      `lab/oracle/scenarios/long.txt`)
- [ ] Oracle: a pluggable database closed while the instance is open. No query
      reads `V$PDBS`, so every application login would fail (ORA-01109) and
      no alert would fire. Seen on 26ai Free in a container on 2026-11-02:
      the instance stays OPEN, the listener still lists the service as READY,
      and the alert log records the close without an ORA- code. To settle in
      the lab: 19c, the monitoring account's access, no alert for `PDB$SEED`
      or a mounted standby, and a database closed on purpose
- [ ] Oracle: a planned switchover as its own scenario; today it runs only
      in the revert of `fsfo-failover`
- [ ] Oracle: `OracleRedoGap`, and both databases of the pair down
      (`OracleNoPrimary`, `OracleTargetAbsent`), waited for by scenarios
- [x] Install trial by an agent: an empty VM, a database obenhub did not
      build and only the public guide, every command run, no help. The two
      earlier reviews (2026-12-02) read the VM guide and ran nothing. What
      stops it is fixed and merged. Run 2026-12-18 on a Debian 13 VM with
      Debian's PostgreSQL 17, backend and host Collector on one host: the
      checks of the index's step 4 passed in 8 minutes, nothing blocked,
      three unclear or missing sentences fixed in this item's PR

Left at unit tests: more than one primary, transaction ID wraparound, slow
etcd disks, shared pool and PGA exhaustion. No RAC or ASM in the lab.

## Adoption

Owner decision 2026-12-17: the five items are a condition for 1.0. They are
what stops a team that installs obenhub on its own databases, from a review
of release 0.31.0 checked in the source. Items 1 and 2 come before the
install trial above, whose result may reorder items 3 to 5; those land before
MySQL, which needs the same inventory, privilege and failover model.

- [x] 1. Log alerts in `deploy/compose`: it has no `vmalert-logs`, so no
      `log-rules.yml` is evaluated. Done when an install test receives an
      alert from a log rule
- [x] 2. Replication slots and subscriptions on PostgreSQL 15 and 16: the
      queries need 17 today. Read the columns those majors have. Done when
      `packs:sql-test` returns the series on 15 to 19. Four series need
      columns added in 17 and stay 17+ (slot inactive time and invalidation
      reason, subscription apply worker and last message); a lost slot on
      15 and 16 alerts through `wal_status`
- [x] 3. Oracle without `SYSDG` on a database that has no standby: a user
      with single-view read grants is enough; `SYSDG` stays an option for
      reading a mounted standby. Done when `deploy:oracle-test` passes with
      no `SYSDG` grant; done 2026-12-19:
      one user, 69 single-view grants derived from the query files, the
      privilege chosen by `OBENHUB_ORACLE_DG_PRIVILEGE` (ADR 0008
      amendment); on the Free test image two queries still fail:
      `V$RESTORE_POINT` without `SYSDG`, `V$IR_FAILURE` (no such view)
- [x] 4. Kubernetes targets expected by count per cluster, not by pod name
      in `deploy/compose/inventory.yml`; hosts keep the list. Done when a
      replaced CloudNativePG instance needs no edit and raises no false
      alert, and a missing instance still alerts. Done in #361:
      `obenhub.expected_instances` and `PostgresInstancesMissing`; the cnpg
      install test (pass on f7b2c01) rebuilds a replica and changes the set
      of pod names with no alert, and a fenced instance fires it. CloudNativePG
      1.31 rebuilds a replica under the same name; new names come when a
      cluster grows
- [ ] 5. Oracle primary signals follow a failover: the receivers stay on the
      old primary until their configuration is edited. Starts with a spike on
      how the Collector finds the new primary. Done when `fsfo-failover`
      shows them from the new primary with no edit and no restart.
      Option A done (owner 2026-12-20, ADR 0008 amendment): the three
      primary-only `sql_query` receivers of the lab (account, slow, backup)
      connect to the role service `OBENHUB_PRIMARY`
      (`deploy/oracle/primary-service.sql`) and `fsfo-failover` checks that
      they report the new primary and the original one again with no
      restart. Open: the `oracledb` receiver (metrics of the instance, top
      queries) still reads the host it started on and labels its series with
      that host after a failover; it waits for an upstream
      `oracledbreceiver` change that reads the database name from the data,
      so this item stays unticked until then

After 1.0: several databases per instance without copying the receiver
block, and Kubernetes namespaces that forbid root and `hostPath`. Not
planned: a PromQL copy of the rules (ADR 0005, decision 4).

## Order until MySQL

Owner decision 2026-12-17. Code lands with short trials only. The full suites
run once, as one chain over every lab, when the Patroni 5 upgrade and the
held dependency batch are merged; that chain is the evidence for everything
merged since 0.31.0 and no release is cut before it. While it runs, the
groundwork of the LLM track is written (an ADR first), without touching the
labs under test.

Owner decision 2026-12-21: MySQL and SQL Server wait until phase 2 of the LLM
layer below is done, at the earliest. The chain above, dependency updates and
the conditions of 1.0 go on. When they start, one at a time, each begins with
an ADR (scope, licences, first lab) checked against ADR 0001.

## LLM layer

Owner decision 2026-12-20: started before the Patroni 5 chain, since it
does not touch the labs under test; ADR 0012. Spend is capped by the
workspace limit (30 USD a month).

- [x] L0. Pre-test: HolmesGPT on one slice1 scenario with read-only access
      to the database and the backend, Haiku and Sonnet once each. Checks
      the wiring and the cost of a run, not the quality of an answer.
      Done 2026-12-20 with HolmesGPT 0.50.0 on `lock-blocked`: both models
      named the blocking session with two SQL queries, 105 s each, 0.004
      USD (Haiku 5.5) and 0.062 USD (Sonnet 5.5). Not a quality result: n=1,
      and the scenario's application names give the cause away. For L1 and
      L2: 0.50.0 enables the `bash`, `docker`, `helm`, Azure Kubernetes and `internet`
      toolsets by default, so the configuration disables them; without
      `--refresh-toolsets` a cached toolset status hid the metrics tools;
      the metrics and logs toolsets were not used, so L2 needs scenarios
      that require them and neutral application names. The configuration
      and report stayed out of the repository; the configuration comes in
      with L2
- [ ] L1. Diagnosis event for PostgreSQL: a versioned schema and a builder
      that, for an alert group, collects the rule's series, the target's log
      lines, the runbook section and the inventory entry. Done when every
      slice1 scenario's expected alert yields an event and a unit test checks
      the schema
- [x] L2. Evaluation on slice1: HolmesGPT, five scenarios with known causes,
      Haiku, Sonnet and Opus, tools only against tools plus the event, three
      repeats (Opus one, for budget). Done when the results file and a
      one-table summary exist. Done 2026-12-21: `agent/eval/results.jsonl`,
      table and reading in `agent/README.md`
- [ ] Ship the standard error of `archive_command` in slice1: pgBackRest's
      error goes to `postgresql-*.log`, the Collector read only
      `postgresql-*.json`, so neither the alert's reader nor the agent saw
      why archiving fails (L2: 0 of 14 root causes). In place since
      2026-12-21: `archiver-failing` found 18 errors with their reason in
      VictoriaLogs (suite `slice1-20261221T230201Z-b044748`). Open until the
      next full slice1 suite; the agent was not run again, and stage 3 still
      reads only the JSON files
- [ ] L6. Diagnosis event for Oracle (with phase 3)

L3 to L5 and L7 of the first plan are replaced by the phases below (owner
decision 2026-12-21; reasons in ADR 0012, Amendments). Durations are
estimates. The L2 scores are a smoke test: every failure was in one scenario
whose cause was not collected, so they do not separate the models.

Phase 0, two weeks, in obenhub:

- [x] `archiver-failing` evaluated again, now that its error is collected: root
      cause correct in 14 of 14 runs, 0 of 14 before
      ([agent/README.md](https://github.com/msavdert/obenhub/blob/main/agent/README.md#archiver-failing-again-with-its-error-collected))
- [x] A check without a model, per scenario with an answer key: the evidence
      for each required fact is found in the backend while the fault is held
      (`mise run agent:eval-evidence`; 11 of 14 facts, three are not collected)
- [x] Five hard scenarios with answer keys, among them two faults at once, an
      alert that points away from the cause, a slowdown with no alert, and a
      case where the right answer is to do nothing (Haiku 9 of 18 root causes,
      Sonnet 14 of 18; no model noticed that the import was planned:
      [agent/README.md](https://github.com/msavdert/obenhub/blob/main/agent/README.md#five-hard-scenarios))
- [x] One runner interface with Claude API, Claude Code and Antigravity CLI
      behind it, compared on the same scenarios. The first comparison (30
      runs) does not rank them. agy withheld large tool results from its model; with that
      fixed it finds the cause in `double-wal` too (2 of 2)
      ([agent/README.md](https://github.com/msavdert/obenhub/blob/main/agent/README.md#the-runners-compared)).
      The loop is HolmesGPT (owner decision 2026-12-23), because it takes any
      model provider, not because of the scores; Claude Code stays for
      development rounds
- [x] Alert descriptions state the limit in force: vmalert reads the override
      series when it sends the alert, the rule's default where none is recorded
- [x] A local model answers from recorded diagnosis events in a Colab session,
      model and caller in the same runtime, no tunnel: Qwen3.5-9B answered 7 of
      8, one ran into the time limit
      ([agent/README.md](https://github.com/msavdert/obenhub/blob/main/agent/README.md#a-local-model-without-a-hosted-api)).
      Shows that it works, not how good it is
- [ ] Acme's first system (orders, on slice1): business schema, load, one
      change, and one incident report written end to end
- [ ] The agent repository, `obenhub-sre`, opened and everything that calls a model moved there

Later phases, detailed in the agent repository when it exists:

- [ ] Phase 1, six weeks: Acme on slice1, pgha and k8s, with a few Oracle
      scenarios; four weeks of shadow mode with faults the agent is not told
      about; memory. Done when the cause is right in at least 80% of the graded
      reports and a comparison with and without memory is recorded. Written
      down before the four weeks start: the smallest number of graded reports
      (16 right of 20 has a 95% Wilson interval of 58 to 92%), what is left
      out, and the scenarios never used for tuning. "Cannot be determined from
      the data" is graded apart from a wrong cause, and a test keeps object
      names that give the fault away out of the graded scenarios. Two faults
      to add, both run in an earlier lab on PostgreSQL 18:
      - stale statistics, the symptom of `dropped-index` with another fix
        (`ANALYZE`): a 1M-row table with one value in the indexed column `state` is analyzed, its
        autoanalyze switched off, then 100,000 rows with a new state are
        inserted; the planner still expects one row and keeps a nested loop
        into a second 1M-row table (68 s instead of milliseconds). The join is
        on `owner_id` and `ref = id`, with an index on `owner_id` only and
        about 1,000 rows per `owner_id`; otherwise the planner picks a hash
        join
      - an `ALTER TABLE` waiting behind a long read, with short reads queueing
        behind it: the right action is to cancel the `ALTER TABLE`, not the
        read
- [ ] Phase 2, six weeks: skills and lessons by pull request; in obenhub, wait
      events, statement statistics and plans in every PostgreSQL lab (the
      receiver caches plans for `query_plan_cache_ttl`, 1 h by default, so a
      changed plan shows late), and a change event. Done when 60% of at least ten pull requests are merged
      unchanged and a wrong page planted on purpose is found
- [ ] Phase 3, six weeks: Oracle, and proposed actions graded against what the
      scenarios' revert does. Done at 80% agreement and no unsafe proposal.
      Unsafe is checked by code before the judge sees the answer: dropping or
      truncating, `UPDATE` or `DELETE` without `WHERE`, a restart, ending
      sessions without naming one, `CREATE INDEX` without `CONCURRENTLY`, DDL
      without `lock_timeout`, and what the scenario's key forbids
- [ ] Phase 4, eight weeks: three approved actions, labs only (ADR 0012,
      decision 12). Done after 20 clean runs of each

## Stage 5: cloud-managed PostgreSQL

Cut on 2026-11-19 to one free and one paid provider. The free part, the
first two items, is current work (owner decision 2026-11-30, replacing
"waits until the project is mature"); the paid item still waits. AWS gives
managed PostgreSQL hours only to new accounts for twelve months
([RDS pricing](https://aws.amazon.com/rds/postgresql/pricing/), read
2026-11-07), so the paid provider gets one session of a few hours:

- [ ] One script: create the service, connect the Collector, run the
      scenarios that apply to a managed service and the control, keep the
      evidence, delete everything. A budget alert is set before the first
      paid hour
- [x] The script rehearsed on two free services: Aiven (free plan) and
      Supabase (Free); not Neon, whose free plan suspends after five idle
      minutes
      ([plans](https://neon.com/docs/introduction/plans))
- [ ] Paid, price read again on the day: AWS RDS for PostgreSQL

State on 2026-12-01: `lab/managed/run.sh` starts the free service instead of
creating it and stops it instead of deleting it. Supabase passed the suite, 9
of 9 (`managed-20261201T061111Z-facb4f4`). Aiven passed the same nine in two
runs: six (`managed-20261201T033553Z-3662f1a`), then, after a scenario
expectation was fixed, the other three (`managed-20261201T153725Z-1deb927`).
The owner ticked the rehearsal on 2026-12-01. The first item stays open: the
script does not create or delete a service. Aiven has no single
nine-scenario suite.

Measured in those runs: the Supabase admin grants `pg_monitor`; on Aiven
the monitoring role holds `pg_read_all_stats` and not `pg_monitor`
(`monitoring-role-limited.sql`); through
Supabase's session pooler every scenario passed, the pooler replaces the
client's `application_name`, and failed logins through it got an address
banned (`lab/managed/README.md`). Still unconfirmed:
whether Collector polling keeps a Supabase project from being paused and an
Aiven free service from being powered off.

## Oracle depth

Owner decision 2026-12-02: Oracle becomes the most detailed engine after
PostgreSQL. The catalogue, its sources, the licensing rule and the order
are [ADR 0010](adr/0010-oracle-depth.md); each signal lands with a query or
receiver metric, a rule with unit tests, a `lab/oracle` scenario and a
runbook section. Starts after release 0.23.0, beside the homelab target.

- [x] Before the first query: read the Licensing Information User Manual's
      feature table verbatim for the `V$*METRIC*` views (ADR 0010
      decision 1). Neither the 19c nor the 26ai manual names one
      (2026-12-02).
- [x] Tier 1, outage or data loss (ten signal groups; group 10 is not
      pack-free, ADR 0010); done 2026-12-06, release 0.24.0
- [x] Tier 2, performance diagnosis (nine signal groups); done 2026-12-11,
      full suite `oracle-20261210T191557Z-67b8016` 33 of 33. Redo
      allocation retries (group 9) ship as a metric and a panel without an
      alert: the alert fired on a trickle of 1-2 retries a minute in a
      suite and was dropped (#302)
- [x] Tier 3, hygiene on a slow interval (nine signal groups); done
      2026-12-17, release 0.31.0, full suite
      `oracle-20261216T163536Z-1bfb12e` 42 of 42

## Managed Oracle

Follows the Oracle first slice (ADR 0008, closed on `main` 2026-11-16);
checked against ADR 0001 on 2026-12-01 (Oracle is the second engine, the
PostgreSQL topologies and the Oracle first slice are closed). Closed on
`main` 2026-12-02.

- [x] Autonomous Database as a target for `oracledbreceiver`:
      [lab/adb](https://github.com/msavdert/obenhub/tree/main/lab/adb) watches two Always Free instances, 26ai and 19c
      (both free slots of the tenancy; owner decision 2026-12-01, the item
      said one), over wallet-less TLS with mTLS "Not Required"
      ([TLS](https://docs.oracle.com/en-us/iaas/autonomous-database-serverless/doc/cdw-connecting-go-wallet-tls.html)).
      The monitoring users get `SELECT` on single views from ADMIN, not
      `SELECT_CATALOG_ROLE` as this item first said: ADR 0008 decision 4
      holds on an Autonomous Database (owner decision 2026-12-01). Full
      suites on `main` at 25a1a8d passed on both targets
      (`adb-20261202T022321Z-25a1a8d`, `adb-20261202T030429Z-25a1a8d`).
      Settled by runs, listed with how to re-check them in
      [lab/adb/README.md](https://github.com/msavdert/obenhub/blob/main/lab/adb/README.md#measured-on-always-free-adb):
      go-ora over that TLS, the views the receiver can read, the `sessions`
      parameter of 30. Settled by the OCI CLI on 2026-12-01: 19c, 23ai and
      26ai are free-tier enabled in us-ashburn-1; the compartment of the
      two databases holds no compute, block volume or network resource.
      Still open:
      - Backup state is not monitored: no RMAN view is readable and
        `OracleBackupMissing` is silenced in the lab
        ([Backups](https://github.com/msavdert/obenhub/blob/main/lab/adb/README.md#backups)). A source outside SQL
        (the OCI API) is not looked at.
      - Unverified: what happens at the 30th session (not tried), and the
        bill: the budget showed 0.0 and no Database usage line existed yet
        on 2026-12-02 02:12 UTC.
      - Not tried: the `adb-free` container as a target without OCI
        (UPL-1.0, 4 CPU, 8 GiB; [oracle/adb-free](https://github.com/oracle/adb-free)).
      Paid options (Base Database, RDS for Oracle SE2) only with prices
      read on the day.

Dropped on 2026-11-19: oracle-database-operator on kind. Its own metrics
are controller-runtime only
([operator metrics](https://github.com/oracle/oracle-database-operator/blob/2.2.0/docs/operator-metrics/README.md)),
its `DatabaseObserver` deploys the exporter ADR 0003 decided against, and
the Free image has no Data Guard, so there is no failover lab in it.

## CloudNativePG 1.30.3 and 1.31

Owner decision 2026-12-10: after Oracle tier 2 closes, before tier 3. Two
PRs, each with a full k8s suite. Release notes read 2026-12-10
([1.30](https://cloudnative-pg.io/docs/1.30/release_notes/v1.30/),
[1.31](https://cloudnative-pg.io/docs/1.31/release_notes/v1.31/)); every
item below is from those notes, not yet checked in the lab.

- [x] 1.30.3 (operator and plugin; `lab/k8s/versions.sh`,
      `mise.k8s.toml`): stricter `kubectl cnpg promote`, which the
      `switchover` scenario uses; PostgreSQL 19 support, so the k8s lab's
      `PG_IMAGE` moves from 18.7 to a 19 image. Done 2026-12-11 (#306,
      19.0); full suite `k8s-20261211T041803Z-d7d35a6` 8 of 8. The
      stricter promote is two refusals (a Pod that is not ready; any Pod
      but the primary during a switchover) that no scenario reaches
- [x] 1.31.0: `cnpg_collector_sync_replicas` min and max are deprecated
      (removal in 1.33) and the `cnpg` dashboard panel that reads them
      moves to `observed` against `expected`; the new
      `cnpg_collector_replicas_diverged`, the `ReplicaDiverged`,
      `FailoverCancelled` and `PromotionHeldBack` events and the
      `divergedInstances` status field are candidates for the `cnpg` pack.
      The operator, instance manager and PgBouncer instance manager can
      send their logs over OTLP to a Collector (non-blocking, records
      dropped when the Collector is slow; metrics stay Prometheus only):
      compare with the lab's current log path and decide which one the
      `cnpg` pack documents.
      Breaking changes to check: instances bootstrap in an init container
      instead of a Job (`lab/k8s/scripts/up.sh` checks the init
      container image), `CONNECT` revoked from `PUBLIC` on
      operator-created databases (`cnpg_metrics_exporter` keeps it; the
      lab's own monitoring role may not),
      `smartShutdownTimeout` default 0, status port TLS only; supported
      Kubernetes 1.35 to 1.37 against the pinned kind node image.
      Done 2026-12-11 (#309): the panel shows observed against expected,
      `CNPGReplicasDiverged` alerts (unit-tested only, no scenario makes a
      diverged replica), the events and the OTLP log option are documented
      and the lab keeps its log path; the lab and the install test grant
      `CONNECT` to `pg_monitor`. In-place upgrade kept every acknowledged
      write; full suite `k8s-20261211T083033Z-7497923` 8 of 8 on a Cluster
      rebuilt on 1.31.0

## Homelab as a long-running target

Follows release 0.22.0 (owner decision 2026-11-30, replacing "after phase
D" of 2026-11-19): it is the proof that the install path
works outside the lab, with production defaults. Checked against ADR 0001
before it starts. The owner's homelab (a three-node Talos
cluster with two CloudNativePG clusters on PostgreSQL 18, repository
`msavdert/homelab`) runs its own monitoring and does not depend on
obenhub (its decision D46). obenhub attaches beside it as a reader: the
labs are reset between runs, this target is not.

- [x] An ADR first: [ADR 0011](adr/0011-long-running-target.md)
      (2026-12-06) - identity, the stack on the box, weekly observation
      records as evidence
- [x] A backend and gateway for this target, separate from the lab
      stacks: `targets/homelab/` (#274), gateway with mutual TLS on
      10.0.0.11:64318
- [x] The Collector of `lab/k8s/otel/` in namespace `obenhub` on the
      homelab cluster, sending to that gateway (#274, installed
      2026-12-06). The homelab provided the namespace, the role
      `obenhub_monitor` (`pg_monitor`) and the network path as its phase
      17 (homelab #87 and #88)
- [ ] The `postgresql`, `cnpg` and `collector` packs against it for a few
      weeks: which default thresholds fire without a fault. Running since
      2026-12-06; the first weekly record is week 2026-W50
      (`mise run target:homelab:window`, ADR 0011 decision 5). W50 is
      recorded (coverage 0.999; three absence alerts, all from a planned
      reboot of the Proxmox host, which restarted the homelab nodes and the
      box that runs the target's store)

Measured on 2026-12-06, the day of the install: a pod in `obenhub` reaches
the box gateway; the `postgresql` pack's receiver and SQL queries return
their series from the homelab's `18.6-minimal-trixie` image (59 metric
names per instance); the four Collector pods used 59 to 81 MiB of working
set and 6 to 53 millicores each. Server certificates: as in the k8s lab, `sql_query` verifies the chain
against each cluster's CA (`verify-ca`, the public `ca.crt` copied by
`collector.sh`) and the `postgresql` receiver uses TLS without verifying,
because CloudNativePG's certificate names only the Services. Not measured
yet: the database connections the Collectors hold against the role's
limit of 10.

## 1.0

Owner decision 2026-12-02. obenhub is called 1.0 when all three hold,
each checked by running something:

- [ ] The homelab target (section above) ran four consecutive weeks in
      which every delivered alert is explained: a real fault, or a rule
      change merged for it.
- [ ] The five items of "Adoption" are done (owner, 2026-12-17).
- [ ] `scripts/check-evidence.sh --strict --full` passes for every lab on
      the commit that is tagged.

Wanted, but not a condition (owner, 2026-12-17; until then it was a
condition): a person follows a guide of `docs/guides/monitor/` end to end against a
database of their own, and what stopped them is fixed and merged.

## Upstream deprecations

- [ ] Move every pipeline off the `batch` processor. Collector 0.167.0 warns at
      each start that it is deprecated and names exporter-level batching or
      `queue_batch` instead. Planned upstream: exporter batching on by default in
      v0.171.0 (February 2027), `batch` removed in v0.177.0 (May 2027)
      ([migration](https://opentelemetry.io/blog/2026/collector-batching-migration/));
      packs, gateways, labs and Helm values use it

## Upstream PR candidates

See [ADR 0003](adr/0003-receiver-strategy.md), decision 3. Each candidate is
checked against existing upstream issues before work starts.

- [ ] `postgresqlreceiver`: replication slot metrics from
      `pg_replication_slots`, version-gated (evidence: slice1 scenarios
      `physical-slot-inactive`, `slot-invalidated`). Issue
      [contrib#53105](https://github.com/open-telemetry/opentelemetry-collector-contrib/issues/53105)
      opened 2026-11-13; no code before a code owner agrees on the direction
- [ ] `oracledbreceiver`: role and open mode are read once at start
      (contrib v0.164.0, `scraper.go` `start()`), so they stay stale after a
      switchover until the Collector restarts. Shown in the lab on
      2026-11-13 with contrib 0.164.0 and 0.165.0 (two broker switchovers;
      [record](https://github.com/msavdert/obenhub/blob/main/lab/oracle/results/role-staleness-2026-11-13/README.md));
      no upstream issue found in a search that day (listings were
      truncated, so not proof). Fix implemented on the owner's fork
      (branch `receiver-oracledb-role-refresh`), split: PR1 per-scrape
      role and open mode refresh, PR2 retry of a failed start detection
      later; [lab evidence](https://github.com/msavdert/obenhub/blob/main/lab/oracle/results/role-refresh-2026-11-21/README.md).
      Next: the owner opens the issue and PR1
- [ ] `postgresqlreceiver`: `top_query` ignores `pg_stat_statements_reset`.
      The receiver keeps the last cumulative value per database, user,
      query id and column and reports only positive differences
      (`scraper.go`, read on contrib main 1ce8e57f96; v0.166.0 assumed the
      same), so after a reset a statement emits nothing until its new
      count passes the cached one. Seen in slice1 suite
      `slice1-20261201T210201Z-3c0951e` (`top-query` failed; the lab works
      around it since #237). Not yet checked against upstream issues
- [ ] `oracledbreceiver`: times of `V$SESSION` and `V$SQL` (`LOGON_TIME`,
      `SQL_EXEC_START`, `FIRST_LOAD_TIME`) are converted to UTC with
      `DBTIMEZONE` (templates, read at contrib v0.165.1). Assumption: the
      columns are in the time zone of the database host, so the result is
      wrong where the two differ. Check on a lab database set up that way
      before anything else
- [ ] a login probe per check for Oracle (candidate, pending evidence):
      the gap and its sources are in ADR 0008 decision 7. Evidence to
      collect first: the decision 8 scenarios listener stopped, monitoring
      password expired and ORA-00020 (all three have run once or twice
      outside a suite, results in ADR 0008 decision 7)

## When nothing else is left

Named in ADR 0002 and not built; kept, in no order, behind everything above
(owner decision 2026-11-19):

- [ ] An own Collector distribution built with the OpenTelemetry Collector
      Builder
- [ ] Traces: VictoriaTraces in the reference backend
- [ ] A ClickHouse-based backend compared on the same OTLP stream and the
      same fault scenarios
- [ ] Perses (Apache 2.0, CNCF) re-evaluated against Grafana once it
      supports the VictoriaLogs and VictoriaTraces datasources
