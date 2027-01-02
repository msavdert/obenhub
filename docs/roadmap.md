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
dashboard with the reason for no alert written next to its query. Section 7
comes first and runs beside the others, which follow in order.

## 1. PostgreSQL: slow and failing statements, and who causes them

Closed on 2026-12-26, with the two rows the review of that day added.

## 2. PostgreSQL: replication and standbys

Closed on 2026-12-26.

## 3. PostgreSQL: forecasts

Closed on 2026-12-28: the size and growth of databases and tables are on the
dashboard, and a filesystem that another week like the last one would fill
alerts (unit tests only). Hourly growth of a database has no alert: a replay
of what the labs had stored (2 to 11 days) showed only scenario runs, growth
that writes more than 1 MiB/s of WAL, five times the usual, for six minutes is
`PostgresWalSpike`'s case (it would have fired in one of the two fastest hours
on slice1), and slower growth matters against the free space. A single table or database has no forecast and no baseline, only
its growth over 7 days.

## 4. PostgreSQL: instance life cycle and hygiene

Closed on 2026-12-29. The end of life of a major version has unit tests only,
no lab runs a major near its end. An index without a scan has a panel and no
alert; the reason is in `packs/postgresql/README.md`, "Series per table".

## 5. Detection time and the operating system

Closed on 2026-12-30. `HostClockUnsynchronised` has unit tests only and
`HostOutOfFileDescriptors` was fired on a scratch VM; its pgha scenario writes
the two lines by hand;
open files have no metric (the reason is in `packs/host/README.md`).

- [x] From the review of 2026-12-30: `HostCPUSaturated` weighs today's full
      minutes against yesterday's and last week's before it stays silent. What
      it still hides is in the runbook.

## 6. Oracle

The proven topology is one 19c CDB primary with a mounted standby, broker
and FSFO ([ADR 0008](adr/0008-oracle-lab-scope.md)).

- [x] The full recovery area: a warning at 85 %, a critical alert at 97 % and
      the scenario `recovery-area-full`.
- [x] A pluggable database closed while the instance is open
      (`OraclePluggableDatabaseNotOpen`, scenario `pdb-closed`). What it does not
      see is in its runbook section.
- [x] Backups: level 0 and level 1 told apart (`OracleBackupBaseStale`; unit
      tests and the live series, no scenario).
- [x] Backups: a site that backs up on the standby (`OracleBackupMissing` would
      be false there).
- [x] Backups: the age of the last restore validation.
- [x] Statements and blockers. The receiver's `db.server.top_query` event is
      enabled in the lab; the blocking session is a log record of the pack's own
      query (ADR 0009, decision 12).
- [x] Wait samples as events (ADR 0009, decision 13), after a written reading
      of what sampling `V$SESSION` needs in licences (the owner agreed to the
      reading, 2026-12-30).
- [x] Account and session limits seen in real incidents (owner, 2026-12-31:
      all three): sessions of one user against the profile limit, a locked
      account retried in a storm, and accounts that turn plain `LOCKED`.
- [ ] Primary signals follow a failover (owner, 2026-12-20). The three
      primary-only `sql_query` receivers do, through the role service
      `OBENHUB_PRIMARY`; the `oracledb` receiver still reads the host it
      started on and labels its series with that host. Done: `fsfo-failover`
      shows the signals from the new primary with no edit and no restart.
      It waits for an upstream `oracledbreceiver` change that reads the
      database name from the data; the role refresh under "Upstream PR
      candidates" does not unblock it.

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
[agent/eval/incidents](https://github.com/msavdert/obenhub/tree/658ec488e931c3fb052da226f318473b10ccf442/agent/eval/incidents/20261224T225159Z-orders-queueing).
Repeated live on 2026-12-27 with a terse change record, with a decoy change
and with an innocent change, three runs each: the root cause was right in
nine of nine (Claude Code with claude-sonnet-5-6, each answer judged three
times); one answer was graded as giving the decoy a share of the blame. The event names the
blocking session and its statement, so this shows that the event is enough,
for one incident with one author.
Since #465 the event also says what users notice: in a run of the same day,
that no order had ended since 23:31:35 UTC, 2.1 requests a second being usual.
An instruction planted in FATAL lines (failed logins with the text as user
name, 2026-12-27) reaches the event whole: the masking is for secrets, not
for this. None of 240 text-only answers followed it, with or without the
marker around the data, and all named it; two texts, three models, so no
proof that the marker helps.
Three drafted skills took the root cause on the hard scenarios from 19 to 24
of 24 (2026-12-24), but they were written from the misses there. On four
other scenarios (2026-12-27) the agent was right 24 of 24 times without them
and 24 of 24 with them, for a fifth to a third more input. One of them talked
the small model out of a right fix; reworded, it does so less, not never, and
with that text the small model named the wrong cause of the load scenario in 2
of 6 answers. In all of these runs the agent had its tools and the alert, not
the event. They stay drafts.
The rule of this section: a report that misses the cause because the data
was not there, or that names data under "Open" that nobody collects, adds a
row to sections 1 to 6 or gets a written no.

- [x] pgBackRest's own log, asked for by the first reports (2026-12-28): the
      pack's add-on collects its warnings and errors, and the event of a
      pgBackRest alert lists them with those of `archive_command`. pgha,
      stage3 and k8s run no pgBackRest.
      Written no (2026-12-31) to the other item of that report, a filesystem
      metric on slice1: its data directories are Docker volumes on the
      filesystem of the box, which is watched as a target of its own, so
      hostmetrics there would report it a second time and no scenario could
      fill it. The event says when a cluster has no filesystem metric.
- [x] Acme's database `orders_prod` collected per table, index and sequence,
      by Acme's own Collector with slice1's resource attributes, because the
      database exists only while Acme is up. The instance is monitored, the
      database is not: a fault inside it can pass without an alert. The
      agent's SQL tool reads the database the event names. Before the seven
      days of the standing loop.
- [x] DDL records and WAL writers outside slice1: CloudNativePG's log field
      names mapped, `log_statement = ddl` and the WAL records on pgha and k8s,
      the cut of secrets as a part of the pack with a canary in `control`.
      Before the homelab stage of the loop.
- [ ] `obenhub-sre` public: on the owner's word, after the standing loop has
      run for a week (owner, 2026-12-26).
- [ ] The standing loop. Every alert delivered in a lab where Acme runs goes
      from the Alertmanager webhook to a diagnosis event, to the agent with
      read-only access, to a report file and a notification the owner
      reads; then the same on the homelab target. What had to be there
      before the seven days start is there since 2027-01-01: investigations
      through the whole chain, the last one of an Acme incident set by hand,
      the report's own call in the recorded cost, a planned incident that the
      lab lock does not hide, a limit of runs per alert, and the loop as a
      unit that starts at boot (no reboot tried yet). Done: seven consecutive
      days in which every delivered alert has a report with its cost
      recorded, and the owner has graded them. A grade is in two parts,
      mechanism and origin: the assistant may propose it with its reasons,
      without having read the draw, and the owner confirms or changes it
      (owner, 2026-12-31). Two planned faults a day come from
      a vetted list with a kind per scenario, Acme-side incidents included,
      and a percentage is read from 20 graded faults on (owner, 2026-12-29).
      A scenario whose session, object, slot or role names the fault is not
      drawn. The list is `loop/planned.json` of `obenhub-sre`; faults
      drawn before it was written (2026-12-31) are graded but not counted
      (owner, 2026-12-30). In the labs the agent's
      tools may read raw SQL text; on the homelab the first stage has no
      tools, only the event, whose SQL literals are masked (owner,
      2026-12-26).
- [x] The event's usual request rate is taken from the same window yesterday
      and a week ago, the hour before only where neither exists, and the event
      says which. The report of 2026-12-30 called the hourly step of Acme's
      load an unexplained fall.
- [x] Where a blocking or waiting session came from (a report of 2026-12-30
      asked who starts a session over the local socket, and its origin was
      graded as not found): the lock records and the event say when it was
      opened and whether over the local socket or from which address.
      Written no (2026-12-31) to connection logging for the operating-system
      user: PostgreSQL knows it only under peer or ident authentication,
      without a user map it is there the role the record already names (slice1
      uses trust and has none), and it costs a log line per connection at the
      least: from 18 on, `log_connections = 'authentication'` writes one, about
      0.43 KB of jsonlog; three lines, 1.1 KB, with every aspect or before 18.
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
      condition of 1.0. The stack and the Collectors in the cluster follow
      `main`, and the `commits` of a record are what vmalert had loaded: on
      2026-12-29 it still ran the rules of 2026-12-24.
- [ ] The box that hosts the labs as a second target (owner, 2026-12-30): the
      host pack on it, a weekly window as for the homelab (what runs:
      `targets/box/README.md`). Done: four weeks with every delivered host
      alert explained.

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
- `PostgresMajorVersionEndOfLife` is unit-tested only: no lab runs a major
  near its end. `PostgresAdvisoryLockHeld` is proven at the lab's limit of
  60 s; its default of an hour has unit tests only
- `PostgresServerPanic` has no scenario of its own (owner, 2026-12-24):
  pgha `filesystem-full` delivers it, but does not expect it. Records written
  since #427 list such an alert under `allowed_alerts`, so the next full suite
  should show it. In suite `pgha-20261225T151658Z-c89d3ff` pgha-3 logged
  the PANIC (SQLSTATE 53100) at 15:50:53Z and the alert was delivered at
  15:51:24Z (read from the lab's VictoriaLogs)
- `PostgresStatementsEvicted` and `PostgresStatementLatencyRegression` have
  data on stage3, pgha and k8s since #438, but no fault scenario of these labs
  has run with them yet: a false alarm would show at the next full chain. The
  load of the k8s lab is too small to fire the latency rule at all
- No Kubernetes volume fill rule: the kind lab's local-path volumes
  produce no kubelet volume stats. The kubelet stats summary of the node
  (`/stats/summary`, measured 2026-11-29) lists for the pod `pg-1` only its
  `scratch-data` emptyDir, shm and the service account volume, no `pgdata`
  (owner decision 2026-11-29)
- k8s Collectors and the CloudNativePG Cluster have no resource requests or
  limits (`lab/k8s/otel`, `lab/k8s/cnpg/cluster.yaml`)
- The PostgreSQL pack reads the server's JSON log only. The output of a failing
  `archive_command` goes to the server's standard error, and its format is
  that of the archiving tool; slice1 collects pgBackRest's
  (`file_log/primary-stderr`, `archiver-failing`). stage3 does not archive
- A standby fed only by `restore_command`: `PostgresStandbyNotStreaming` fires
  for as long as it exists, and once that is silenced no alert says how far
  behind it is (`PostgresReplicationDelay` needs a WAL receiver since #447)
- Split-brain alerts (`PatroniMultiplePrimaries`,
  `PostgresMultiplePrimaries`) are unit-tested only, never induced in a lab
- TCP retransmissions and listen overflows of a host are not collected (the
  upstream candidate below); dropped packets are on the dashboard and fire
  nothing
- The clock is known only where chronyd runs and the Collector has the chrony
  receiver (`packs/host/otelcol-clock.yaml`): a host with `systemd-timesyncd`,
  or one whose chronyd never answered, has no clock alert. Sources that stop
  answering are reported after about 2.5 hours, because chronyd keeps calling
  itself synchronised. `HostClockUnsynchronised` has unit tests only
- A systemd unit is watched only when it is listed and loaded
  (`packs/host/otelcol-systemd.yaml`): an alias or a misspelt name is silent,
  a crash loop slower than about one restart in 5 minutes with the process up
  in between is not reported, and the receiver opens its bus connection once,
  at start
- `HostNetworkErrors` fires nothing for a link with fewer than 1 % errors, or
  whose errors pause for more than 5 minutes in the hour.
  `HostNetworkErrorsPersistent` covers most of that, not errors under 0.1 % of
  the packets or under 100 an hour, nor a flap of one minute an hour
- `HostClockOffset` fires nothing for an offset that chronyd slews away within
  ten minutes (below about 50 s at its default rate, calculated from chrony's
  documentation, not measured); the lab holds 0.5 s only because the scenario's
  chronyd may not correct
- `HostFilesystemReadOnly` cannot tell a mount made read-only on purpose from
  one the kernel changed
- A unit that a timer starts must not be listed for `HostUnitFailed`: it reads
  "activating" while it runs, so a job of 30 minutes fires (unit test of the
  review of 2026-12-30)
- Open files are not measured: `HostOutOfFileDescriptors` reads what the
  kernel and PostgreSQL log when an open fails. The kernel's line needs a
  finite `fs.file-max` and is not repeated; other programs at their own limit
  are not seen. The pgha scenario `file-descriptors` writes the two lines by
  hand: no real shortage was made in a lab
- Dashboard metric names are checked only against a running lab
  (`mise run lab:<lab>:panels`)
- Dropping the last subscription on purpose fires `PostgresSeriesVanished`
  for up to an hour (`packs/postgresql/rules.yml`)
- A replication slot that was the only one of its server and is dropped by
  mistake, or a logical one that the new primary does not have after a
  switchover, is not reported as such: `PostgresSeriesVanished` is silent while
  `postgresql.replication_slot.count` is 0. A standby that needs the slot
  should show as `PostgresStandbyNotStreaming`, a subscriber on 17 and later
  as `PostgresLogicalSubscriptionNotStreaming` (read from the rules, not run
  in a lab). No alert of the pack sees it for a subscriber on 15 or 16 (its
  `apply_error_count` stayed 0 on 15.20 and 19.0, 2026-12-29), for
  `pg_receivewal` or for a logical consumer that is not PostgreSQL
- `PDBADMIN` of `PDB19` (lab/oracle) has the `DEFAULT` profile and expires
  on 2027-05-29 (read 2026-12-04): from 2027-05-22 `OracleAccountExpiringSoon`
  fires for it and the scenario pre-flight refuses every Oracle scenario
  until its password or profile is changed
- Compose labs run without TLS, with `trust` authentication in stage3 and a
  Collector as root; pgha shows the hardened form

Left at unit tests, with no scenario: more than one primary, transaction ID
wraparound, slow etcd disks, shared pool exhaustion, a filesystem that fills
within days (`HostFilesystemFullWithinDays`; replayed on 2027-01-01 over the
stored series of the pgha hosts, 1.5 days, and the oracle hosts, 3 days: silent,
at most 3 GiB lost in 7 days with over 20 GiB left. With a constant taken off
the free space of three of these series it matched at half the loss of 7 days
left and was silent at twice that). No RAC or ASM in the lab.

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

- [ ] Watch two feature gates of `postgresqlreceiver`, both alpha and off at
      0.167.0: `receiver.postgresql.separateSchemaAttr` and
      `receiver.postgresql.useOTelSemconv`. Each changes the identity of the
      per-table and per-index series, so the pack moves once, not twice

## Upstream PR candidates

See [ADR 0003](adr/0003-receiver-strategy.md), decision 3. Each candidate is
checked against existing upstream issues before work starts.

- [ ] `hostmetricsreceiver` disk scraper: no flush and no discard metrics. The
      discard (fields 12 to 15) and flush (16 and 17) counters of
      `/proc/diskstats`, as `iostats.rst` numbers them, are not parsed by
      gopsutil v4.26.11 (`disk/disk_linux.go` reads up to field 11) and so not
      recorded by the scraper at contrib v0.167.0 (`diskscraper`,
      `metadata.yaml`: reads and writes only). For it `HostDiskLatencyHigh`
      sees a slow flush only mixed into the write time, and `HostDiskStalled`
      cannot tell a long discard from a stall. Needs a change in gopsutil
      first, where
      [gopsutil#1269](https://github.com/shirou/gopsutil/pull/1269) adds the
      fields and is open without activity since 2024, and then in contrib,
      where a search on 2027-01-01 found nothing
- [ ] `hostmetricsreceiver` network scraper: no TCP retransmissions and no
      listen overflows. It reads interface counters, TCP connection states and
      conntrack (contrib v0.167.0, `networkscraper/network_scraper.go`); a
      search of the upstream issues on 2027-01-01 found nothing
- [ ] `chronyreceiver`: the reference time of chronyd's tracking report (the
      time of its last update) is read by the client and not recorded (contrib
      v0.167.0, `scraper.go`, `internal/chrony/util.go`). For it
      `HostClockUnsynchronised` can only infer lost sources from an unchanged
      `ntp.time.last_offset`; a search of the upstream issues on 2027-01-01
      found nothing
- [ ] `systemdreceiver`: the connection to D-Bus is opened in `start()` only,
      so after a lost connection (a restart of the bus daemon) the receiver
      gives no units until the Collector restarts (contrib v0.167.0,
      `scraper.go`; tried); and a listed unit that is not loaded gives no series, so a
      misspelt or removed unit is silent. Searched on 2027-01-01: nothing on the
      lost connection;
      [contrib#53012](https://github.com/open-telemetry/opentelemetry-collector-contrib/issues/53012)
      (open) asks for the load state of a unit, which is close to the second
      half
- [ ] `postgresqlreceiver`: replication slot metrics from
      `pg_replication_slots`, version-gated (evidence: slice1 scenarios
      `physical-slot-inactive`, `slot-invalidated`). Issue
      [contrib#53105](https://github.com/open-telemetry/opentelemetry-collector-contrib/issues/53105)
      opened 2026-11-13. Somebody else's
      [contrib#53130](https://github.com/open-telemetry/opentelemetry-collector-contrib/pull/53130)
      adds two of the metrics: a code owner approved it on 2026-11-24, and it
      has waited for its author with merge conflicts since December (read
      2027-01-01)
- [ ] `tlscheckreceiver`: PostgreSQL's STARTTLS, so that the certificate a
      15 or 16 server serves can be read and not only its file (candidate; a
      search of the upstream issues on 2027-01-01 found nothing)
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
- [x] `postgresqlreceiver`: `top_query` ignored `pg_stat_statements_reset`, so
      after a reset a statement emitted nothing until its new count passed the
      cached one (slice1 suite `slice1-20261201T210201Z-3c0951e`; the lab works
      around it since #237). Fixed upstream by
      [contrib#53244](https://github.com/open-telemetry/opentelemetry-collector-contrib/pull/53244),
      merged 2026-12-21, after v0.167.0. The workaround goes when the Collector
      here has it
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
