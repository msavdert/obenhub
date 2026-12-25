# Roadmap

The only place for plans, open items only: what runs is described in
`lab/README.md` and each lab's README. Scope is decided in
[ADR 0001](adr/0001-goal-and-scope.md).

Direction (owner, 2026-12-23; ADR 0001, amendment of 2026-12-24): two
layers. The first collects, alerts on and proves with a fault every signal a
DBA needs from PostgreSQL and Oracle. The second is an agent that reads those
signals and reports ([ADR 0012](adr/0012-llm-layer.md)). Work whose only
purpose is adoption by teams outside is postponed; the list is at the end.
The roadmap before this decision, with every closed item, is this file at
commit `fa8ac37`.

How an item closes is a working rule in `AGENTS.md`: the scenarios that fire
its signals and `control` pass as one suite on `main`. A section is closed
when each of its items is. The gaps in sections 1 to 6 were found on
2026-12-23 by reading the packs, the rules and the series the labs had
stored, so an item starts by reproducing its gap. A row closes in one of two
ways: an alert that a scenario fires, or a signal that is stored and on a
dashboard with the reason for no alert written next to its query. Sections 1
and 7 come first and run side by side; the others follow in order.

## First: close 0.32.0

- [ ] One full chain over every lab, the last one before the monthly rhythm
      of `AGENTS.md`, after #385 (database images). #404 (Grafana 13.4.1,
      VictoriaMetrics 1.159.0) follows the release (owner, 2026-12-24).
      The chain is the evidence for everything
      merged since 0.31.0, for Collector 0.167.0 on the Oracle lab, for the
      standard error of `archive_command` in slice1 (`archiver-failing`) and
      for seven suite scenarios that have no passing suite record yet:
      `failsafe-active` (`PatroniFailsafeActive`), `filesystem-full` (the
      data filesystem really full, with recovery), `xmin-horizon-held`
      (`PostgresXminHorizonHeld`), and on Oracle `redo-gap`
      (`OracleRedoGap`), `pair-down` (`OracleNoPrimary`,
      `OracleTargetAbsent`), `planned-switchover` and
      `primary-corrupt-block`. Done: `scripts/check-evidence.sh --strict
      --full` passes and the owner is told that the release pull request is
      ready.

## 1. PostgreSQL: slow and failing statements, and who causes them

- [ ] `PostgresFatalErrors` fired by a slice1 scenario with `control`.
      `PostgresServerPanic` gets no scenario of its own if pgha
      `filesystem-full` in the next chain delivers it: it is then a known
      gap (owner, 2026-12-24); otherwise the owner decides. The record does
      not show an allowed alert: read it from the lab's VictoriaLogs within
      seven days of the chain and write it here. Neither has
      fired in a lab yet, and vmalert-tool cannot unit-test log rules: only
      their syntax is checked (`packs/postgresql/log-rules.yml`).
- [ ] `PostgresStatementLatencyRegression` against a change of statement
      mix. It fired without a fault during `pgbouncer-queueing`
      (2026-12-24T10:01:07Z, suite `slice1-20261224T091535Z-4fa7779`),
      tolerated by an `ALLOW` and not visible in the record. Done: the
      baseline also compares with the same time on the previous day where
      that history exists (owner, 2026-12-24), a unit test holds a nightly
      batch, and `runs.jsonl` records the allowed alerts that were
      delivered.
- [ ] Top statements (`db.server.top_query`, enabled in slice1 only) in
      every PostgreSQL lab, with a dashboard of the load.
- [ ] Lock and sequence records in stage3, pgha and k8s (slice1 only now),
      with a dashboard of the blocking chain.
- [ ] Activity samples and wait events (`db.server.query_sample`, enabled
      nowhere): the amendment of ADR 0009 first, then a dashboard of the
      load by wait event.

## 2. PostgreSQL: replication and standbys

- [ ] Replication lag in time. slice1 and pgha stored no
      `postgresql.wal.lag` or `postgresql.wal.delay` series in 14 days; the
      only lag alert compares bytes on the standby. Collected on the primary
      and on the standby, with a rule that `replay-paused` and `repl-cut`
      fire.
- [ ] Recovery conflicts on standbys (not collected).
- [ ] WAL generation spikes: stored, no rule.
- [ ] The standard error of `archive_command` in stage3, which still reads
      only the JSON log files.

## 3. PostgreSQL: forecasts

Only `PostgresReplicationSlotNearLoss` projects forward today; no pack uses
`predict_linear`, and the labs keep seven days of series.

- [ ] Disk. `HostFilesystemSpaceLow` is one fixed warning at 10 %. A
      time-to-full forecast and a critical tier, fired by the filesystem
      scenarios on pgha.
- [ ] Growth of tables and databases: a forecast and a baseline, which need
      more than seven days of series or a recording rule.

## 4. PostgreSQL: instance life cycle and hygiene

- [ ] Crash and restart of the PostgreSQL process. The postmaster's start
      time is not collected, so a crash that recovers within three minutes
      is invisible.
- [ ] Statistics resets, extension and minor-version drift between the
      members of a cluster, end of life of the major version (none is
      collected).
- [ ] Pending restart and configuration drift without Patroni (collected
      only through Patroni today).
- [ ] Long-held advisory locks, and connection storms (no connection rate;
      `log_connections` is off).
- [ ] Unused indexes: `postgresql.index.scans` is stored per index and
      nothing reads it. A dashboard panel, and the reason for no alert
      written down.
- [ ] Expiry of the PostgreSQL server certificate (today only Patroni's REST
      API certificate, unit test only).
- [ ] Orphaned prepared transactions: the alert has a branch that no
      scenario fires.

## 5. Detection time and the operating system

- [ ] Detection time per alert printed from `runs.jsonl`
      (`seconds_to_detect` is recorded and nothing reads it), with an upper
      bound for critical alerts that a check enforces. Read on 2026-12-23: an
      instance crash is reported after about 3.5 minutes by construction;
      `PatroniNoWritablePrimary` arrives 170 to 181 s after the fault while
      the measured failovers take 14 to 43 s; the connection exhaustion
      alert fires 115 s after the first client error.
- [ ] Operating system. Five alerts today: filesystem space, available
      memory, disk queue, reboot, out-of-memory kill. Rules for CPU
      saturation, swap, inodes, I/O latency, network errors and a read-only
      remount; clock offset, systemd unit state and file descriptors
      collected.

## 6. Oracle

The proven topology is one 19c CDB primary with a mounted standby, broker
and FSFO ([ADR 0008](adr/0008-oracle-lab-scope.md)).

- [ ] The full recovery area. `OracleRecoveryAreaFull` is one warning at a
      fixed 85 %: a critical tier, a scenario that expects it and a runbook
      section.
- [ ] A pluggable database closed while the instance is open. No query reads
      `V$PDBS`, sessions get ORA-01109 and no alert fires (seen on 26ai
      Free, 2026-11-02). To settle: 19c, the monitoring account's access, no
      alert for `PDB$SEED`, a mounted standby, a database closed on purpose.
- [ ] Statements, waits and blockers. The receiver's `db.server.top_query`
      event is enabled in the lab, `db.server.query_sample` is not. Wait
      samples and the blocking session as events, after an amendment of
      ADR 0009 and a written reading of what sampling `V$SESSION` needs in
      licences.
- [ ] Account and session limits seen in real incidents: sessions of one
      user against the profile limit, a locked account retried in a storm,
      accounts in plain `LOCKED` state (`OracleApplicationAccountNotOpen`
      leaves that state out on purpose). The owner picks which before one is
      built.
- [ ] Backups: level 0 and level 1 told apart, a site that backs up on the
      standby (`OracleBackupMissing` would be false there), the age of the
      last restore validation.
- [ ] Primary signals follow a failover (owner, 2026-12-20). The three
      primary-only `sql_query` receivers do, through the role service
      `OBENHUB_PRIMARY`; the `oracledb` receiver still reads the host it
      started on and labels its series with that host. Done: `fsfo-failover`
      shows the signals from the new primary with no edit and no restart.
      It waits for an upstream `oracledbreceiver` change that reads the
      database name from the data; the role refresh under "Upstream PR
      candidates" does not unblock it.
- [ ] RAC. The Oracle guide says RAC and ASM are not covered; it does not
      say that the pack can mislead there: every query reads instance-local
      `V$` views, no metric carries the instance, and
      `OracleStandbyApplyStopped` can raise a false critical on a RAC
      standby instance that does not apply (read from the SQL, not run).
      Done: `docs/guides/monitor/oracle.md` states it.

## 7. The agent

[ADR 0012](adr/0012-llm-layer.md). Spend is capped by the workspace limit
(30 USD a month). The first incident ran end to end on 2026-12-23
(HolmesGPT on Acme's order system on slice1): the blocker was right and the
root cause was missed, because `recent_changes` covered configuration
changes only, was empty, and the agent read that as "nothing changed".
Repeated on 2026-12-24 with the change log in the event (#414), it was
graded "root cause met" (score 0.8, one run; the fact `change` was still
graded not met). Acme's change record all but describes the fault; real
records will often say less. Key, event as the agent got it, answer and grade of that run:
[agent/eval/incidents](https://github.com/msavdert/obenhub/tree/main/agent/eval/incidents/20261224T225159Z-orders-queueing).
The rule of this section: a report that misses the cause because the data
was not there adds a row to sections 1 to 6.

- [ ] L1. Diagnosis event for PostgreSQL: a versioned schema and a builder.
      Done: every slice1 scenario's expected alert yields an event and a
      unit test checks the schema.
- [ ] The agent repository, `obenhub-sre`, opened with Acme's first incident
      report, and everything that calls a model moved there. Done: the
      repository is public with its checks passing, and `agent/` here keeps
      the event, `evidence.py`, `evidence.json`, `answers/` and their tests.
- [ ] Variants of the incident `orders-queueing`: a terse change record, a
      decoy change, and the same symptom with an innocent change; three
      runs each from a quiet window with a clean change history, each
      answer judged three times. Done: one table of root-cause grades per
      variant.
- [ ] Before the standing loop: literals in statement text are replaced by
      `?` in the event (owner, 2026-12-24), every list of the event says what was searched, the prompt
      marks the event as data, change records carry the previous version,
      and each report records its cost. Done: a unit test for each.
- [ ] The standing loop. Every alert delivered in a lab where Acme runs goes
      from the Alertmanager webhook to a diagnosis event, to the agent with
      read-only access, to a report file and a notification the owner
      reads; then the same on the homelab target. Done: seven consecutive
      days in which every delivered alert has a report with its cost
      recorded, and the owner has graded them.
- [ ] The three drafted skills run once on slice1 under the agent's role.
      Done: the hard scenarios graded with and without them, in one table.
- [ ] L6. Diagnosis event for Oracle. Done: every Oracle suite scenario's
      expected alert yields an event and a unit test checks the schema.
- [ ] Later, in the order the owner set on 2026-12-21, each with the details
      written under "LLM layer" at `fa8ac37`: shadow mode with memory on
      slice1, pgha and k8s (cause right in at least 80 % of the graded
      reports); skills and lessons by pull request (60 % of at least ten
      merged unchanged, and a planted wrong page found); Oracle, with
      proposed actions graded against the scenarios' revert (80 %
      agreement, no unsafe proposal); three approved actions, labs only
      (ADR 0012 decision 12; 20 clean runs of each).

## 8. Homelab target

- [ ] The `postgresql`, `cnpg` and `collector` packs against it for a few
      weeks, to see which default thresholds fire without a fault (since
      2026-12-06; `mise run target:homelab:window` records each week,
      [ADR 0011](adr/0011-long-running-target.md) decision 5). The running
      gateway and Collectors were still on 0.166.0 on 2026-12-23; their
      upgrade gets a line in the window record. Done: four consecutive
      weeks that count by ADR 0011 decision 5, which is also the first
      condition of 1.0.

## 1.0

Not scheduled. The three conditions the owner set (2026-12-02 and
2026-12-17) stand: the homelab target ran four consecutive weeks with every
delivered alert explained (section 8); the Oracle signals follow a failover
(section 6, the last open one of the five adoption items);
`scripts/check-evidence.sh --strict --full` passes for every lab, stage3
included (owner, 2026-11-19), on the commit that is tagged. Wanted, but not
a condition: a person follows a guide of `docs/guides/monitor/` end to end.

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

Left at unit tests, with no scenario: more than one primary, transaction ID
wraparound, slow etcd disks, shared pool exhaustion. No RAC or ASM in the
lab.

Considered and left out (2026-11-19), and reopened only by the owner: a
composite health score, an index advisor, schema linting, continuous bloat
estimation and plan comparison from `auto_explain` logs, which are per-object
diagnostics for a user interface, not signals for a metrics pipeline.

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

## Postponed

Taken up again when someone outside asks for it, or when sections 1 to 7 are
closed. The first five were open in this file at `fa8ac37`; the last is from
the review of 2026-12-23.

- Stage 5, cloud-managed PostgreSQL: one script that creates the service,
  runs the applicable scenarios and `control`, keeps the evidence and deletes
  everything; the paid run on AWS RDS for PostgreSQL.
- Managed Oracle: backup state on Autonomous Database (`OracleBackupMissing`
  is silenced there), the bill still to verify, `adb-free`.
- MySQL and SQL Server: not before the agent's skills phase is done, then
  one at a time, each starting with an ADR.
- An own Collector distribution, traces in VictoriaTraces, a
  ClickHouse-based backend compared on the same stream, Perses.
- Several databases per instance; namespaces without root or hostPath.
- A PromQL edition of the rules, release attachments, checks for security
  and patch lag.
