# PostgreSQL pack runbook

One section for each alert of `packs/postgresql/rules.yml` and `log-rules.yml` that a lab scenario fires; the other alerts are only in the [generated reference](../reference/postgresql-pack-alerts.md). Each section gives what the alert means, the query or command to run first with the file it comes from, and the scenarios that fire it (scripts in `lab/<lab>/scenarios/`) with the latest passing run, named by its `suite` field in `lab/<lab>/results/runs.jsonl`.

Query several sections use, the slot query of `packs/postgresql/queries.yaml` with the columns unaggregated:

```sql
SELECT slot_name, slot_type, active, wal_status, invalidation_reason, inactive_since, restart_lsn,
       pg_wal_lsn_diff(CASE WHEN pg_is_in_recovery() THEN greatest(pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn())
                           ELSE pg_current_wal_lsn() END, restart_lsn) AS retained_wal
FROM pg_replication_slots;
```

`invalidation_reason` and `inactive_since` exist from PostgreSQL 17; drop them on 15 and 16 (catalog-diff 16 17).

## PostgresTargetAbsent

The Collector is alive but the PostgreSQL target has sent no heartbeat for a minute: PostgreSQL is down or the monitoring role cannot connect. Reference: [PostgresTargetAbsent](../reference/postgresql-pack-alerts.md#postgrestargetabsent).

Look first: Run the heartbeat query as the monitoring role.

```sql
SELECT 1 AS collection_heartbeat;
```

The first query of `packs/postgresql/queries.yaml`; if it fails, its error is the cause.

Look first: Errors of the monitoring role in the PostgreSQL log.

```logsql
service.name:=postgresql user:=otel_monitor error_severity:in(ERROR,FATAL,PANIC) _time:>$T_START | sort by (_time desc) | limit 20 | fields _time,_msg
```

Form from `lab/slice1/scenarios/control.sh` (the k8s lab names the field `user_name`, `lab/k8s/scenarios/control.sh`) and `lab/pgha/scenarios/leader-killed.sh` (sort, limit, fields); run through the VictoriaLogs query endpoint `/select/logsql/query`, as `vl` in `lab/scenarios/lib-core.sh`. `$T_START` is an RFC 3339 time.

Named: the target that sent no heartbeat.
When collection fails: the signal is the missing heartbeat. A silent Collector is [CollectorAbsent](../reference/collector-pack-alerts.md#collectorabsent); one that sends its own metrics less often than every 20 s switches this alert off and is [CollectorSelfMetricsIntervalTooLong](../reference/collector-pack-alerts.md#collectorselfmetricsintervaltoolong).

Seen in the lab:

- slice1: `standby-stopped` (suite `slice1-20261225T014831Z-376a357`)

## PostgresRestarted

A PostgreSQL server that was monitored before started its processes less than 5 minutes ago, and every session was cut. Reference: [PostgresRestarted](../reference/postgresql-pack-alerts.md#postgresrestarted).

Look first: whether the whole server started or one process crashed.

```sql
SELECT pg_postmaster_start_time(), backend_start AS processes_start
FROM pg_stat_activity WHERE backend_type = 'checkpointer';
```

- Both times are the same to within seconds: the server was started. Someone restarted it, a failover brought it back as a standby, or the host, container or postmaster was killed.
- `processes_start` is later: one process died abnormally, and the postmaster ended the others and recovered from the WAL. The server log names it.

```logsql
service.name:=postgresql service.instance.id:="<instance>" _time:15m ("was terminated by signal" or "exited with exit code" or "shutdown request" or "was interrupted" or "not properly shut down" or "ready to accept") | sort by (_time) | fields _time,_msg,detail
```

- `terminated by signal 9`: usually the kernel's OOM killer; look for [HostOOMKill](host.md#hostoomkill) or the memory limit of the container.
- `terminated by signal 11` or `6`: a bug in PostgreSQL or an extension; the DETAIL of the line has the statement the process ran.
- `received fast shutdown request` and no `not properly shut down`: a clean, wanted stop.

A crash also discards the cumulative statistics (`pg_stat_*` counters start at 0), so autovacuum has forgotten the dead rows it had counted: run `ANALYZE` on the busiest tables.

Seen in the lab:

- slice1: `backend-killed` (suite `slice1-20261227T054803Z-515af38`)

## PostgresStatisticsReset

The statistics of a database on a primary were reset less than 5 minutes ago while the server ran on. Autovacuum decides by those counters, so after `pg_stat_reset()` tables wait longer for vacuum and analyze until the counts have grown again. Reference: [PostgresStatisticsReset](../reference/postgresql-pack-alerts.md#postgresstatisticsreset).

Look first: how much was reset. In the database the alert names.

```sql
SELECT stats_reset FROM pg_stat_database WHERE datname = current_database();
SELECT relname, n_dead_tup, n_mod_since_analyze, last_autovacuum, last_autoanalyze
FROM pg_stat_user_tables ORDER BY pg_total_relation_size(relid) DESC LIMIT 10;
```

A reset of one table, index or function sets `stats_reset` of its database too, so the alert does not say which it was: the whole database has its counters and times empty on every table, a single reset only on one object. After a reset of the whole database run `ANALYZE` in it, as the [documentation of the function](https://www.postgresql.org/docs/18/monitoring-stats.html#MONITORING-STATS-FUNCTIONS) recommends; after that of one table, `ANALYZE` of that table.

Find out who runs it: the functions are for superusers and those granted `EXECUTE`. Where `pg_stat_statements` is installed, the call is among its entries (`query ~ 'pg_stat_reset'`) with the user that made it. A tool or a job that resets on purpose fires every time it runs.

Not this alert: a crash, a restore from a backup and a new database leave `stats_reset` empty ([PostgresRestarted](#postgresrestarted) says the crash), and `pg_stat_reset_shared()` resets cluster-wide counters that no database's `stats_reset` shows. The series is `postgresql.database.stats_reset_age` of `packs/postgresql/queries.yaml`; the dashboard panel "Time since the statistics of a database were last reset" shows it.

Seen in the lab:

- slice1: `statistics-reset` (suite `slice1-20261229T121440Z-a903a53`: `pg_stat_reset()` in a scratch database, delivered 33 s after the start)

## PostgresPendingRestart

A parameter that only a start of the server applies has a new value in the configuration, and the server still runs with the old one. Reference: [PostgresPendingRestart](../reference/postgresql-pack-alerts.md#postgrespendingrestart).

Look first: On the instance named in the alert, as a superuser (`pg_file_settings` is closed to `pg_monitor`).

```sql
SELECT DISTINCT ON (s.name) s.name, s.setting AS runs_with, s.unit, f.setting AS configured, f.sourcefile, f.sourceline
FROM pg_settings s LEFT JOIN pg_file_settings f USING (name)
WHERE s.pending_restart ORDER BY s.name, f.seqno DESC;
```

- The change is wanted: restart the server in a maintenance window. On a primary with standbys, a raised `max_connections`, `max_worker_processes`, `max_wal_senders`, `max_prepared_transactions` or `max_locks_per_transaction` goes to the standbys first, a lowered one to the primary first.
- It is not: take it out of the file named in `sourcefile` (`ALTER SYSTEM RESET <name>` for `postgresql.auto.conf`) and reload. The flag goes away when another line of the configuration still sets the parameter to the value the server runs with. When none does (seen with `shared_preload_libraries` on 15 to 19) it stays until the next restart. Run the query again then: a `configured` other than `runs_with` is what that restart brings, and `ALTER SYSTEM SET <name> = <runs_with>` keeps the present value; an empty `configured` means the built-in default.

Where Patroni manages the server, a change through it is [PatroniPendingRestart](patroni.md#patronipendingrestart). This alert there means that somebody changed the parameter past Patroni.

Named: the instance and the parameter.
When collection fails: a failing settings query is [PostgresSeriesVanished](#postgresseriesvanished) through `postgresql.setting.value`, which it also returns. A role without `pg_read_all_settings` (part of `pg_monitor`; `monitoring-role-limited.sql` grants it only where the caller may) does not see the parameters that `pg_settings` shows to such members only, and nothing reports that: of those that need a restart `shared_preload_libraries`, `config_file`, `data_directory`, `external_pid_file`, `hba_file`, `hosts_file`, `ident_file`, `jit_provider` and `unix_socket_directories` (19.0, 2026-12-29).

Seen in the lab:

- slice1: `settings-pending-restart` (suite `slice1-20261228T134638Z-c7fc9c2`)

## PostgresStandbySettingDiffers

A standby runs with another value of a parameter than the primary of its cluster. Reference: [PostgresStandbySettingDiffers](../reference/postgresql-pack-alerts.md#postgresstandbysettingdiffers).

Look first: On both servers, with the parameter the alert names.

```sql
SELECT name, setting, unit, source, sourcefile, sourceline, pending_restart FROM pg_settings WHERE name = '<parameter>';
```

`source` and `sourcefile` say where the value comes from: `ALTER SYSTEM` writes `postgresql.auto.conf`, which a base backup copies and nothing keeps the same afterwards; a value on the command line wins over both. `sourcefile` is empty without `pg_read_all_settings`. With `pending_restart` true the server already has the other value in its configuration and waits for its restart.

The alert names the standby and gives both values; the one that was changed may be the primary, so compare both. A difference that is meant (a smaller standby that never takes over) is left out by a record: [Parameters that differ on purpose](https://github.com/msavdert/obenhub/blob/main/packs/postgresql/README.md#parameters-that-differ-on-purpose).

The query over `pg_settings` in `packs/postgresql/queries.yaml` lists the parameters that are compared.

Named: the standby, the parameter and both values.
When collection fails: a failing settings query is [PostgresSeriesVanished](#postgresseriesvanished); while no primary of the cluster is collected nothing is compared, and the primary is [PostgresTargetAbsent](#postgrestargetabsent).

Seen in the lab:

- slice1: `standby-settings-differ` (suite `slice1-20261228T134638Z-c7fc9c2`)

## PostgresStandbyVersionDiffers

A standby has run another minor release than the primary of its cluster for 10 minutes. Reference: [PostgresStandbyVersionDiffers](../reference/postgresql-pack-alerts.md#postgresstandbyversiondiffers).

Look first: On both servers.

```sql
SELECT current_setting('server_version') AS version, pg_is_in_recovery() AS standby, pg_postmaster_start_time();
```

This is the server that runs, not the package on disk: a host whose package was upgraded keeps the old release until the server is restarted, so compare with `postgres --version` on the host. Minor releases need no dump: replace the executables, restart. Upgrade the standbys first ([warm standby, "Planning"](https://www.postgresql.org/docs/18/warm-standby.html)) and read the release notes of every release in between for steps after the upgrade. An upgrade member by member that takes longer than 10 minutes per cluster fires too: silence the alert for it.

The series is `postgresql.server.version` of `packs/postgresql/queries.yaml`; the dashboard table "Versions: server and extensions" shows it per member.

Related, `PostgresMajorVersionEndOfLife` (info): the community support of a major that members run ends in less than 180 days (the limit `obenhub.postgresql.end_of_life.limit`) or has ended. There is one alert per cluster and major, two while an upgrade leaves members on both, and the shipped Alertmanager configuration repeats it once a day. It names the cluster and the major and counts the members collected in the last 10 minutes; the dashboard table "Community support of the major version" names them. A member that is not collected leaves the count, and with none left the alert resolves although nothing was upgraded; `PostgresTargetAbsent` or `PostgresSeriesVanished` then says what stopped. It has no section of its own because no lab runs a major near its end, so it has unit tests only; see its [reference entry](../reference/postgresql-pack-alerts.md#postgresmajorversionendoflife).

Seen in the lab:

- stage3: `minor-version-differs` (suite `stage3-20261229T104233Z-1764fdc`: replica pg-1 on 18.6 under a leader on 18.7, delivered 640 s after the start)

## PostgresStandbyExtensionDiffers

The extension files on the host of a standby offer another version of an installed extension than those on the primary's host, or there are none. The catalog is replicated, the files are not. Reference: [PostgresStandbyExtensionDiffers](../reference/postgresql-pack-alerts.md#postgresstandbyextensiondiffers).

Look first: On both servers, in the database the alert names.

```sql
SELECT e.extname, e.extversion AS installed, a.default_version AS files_offer
FROM pg_extension e LEFT JOIN pg_available_extensions a ON a.name = e.extname
ORDER BY 1;
```

This is the query of `packs/postgresql/queries-slow.yaml` without its attribute names. `files_offer` empty means that the host has no control file of the extension: its package is not installed there. Put the same package version on both hosts. After a switchover the older host can be the one that was the primary before, and after a package upgrade `installed` stays behind `files_offer` until `ALTER EXTENSION <name> UPDATE` runs on the primary (no alert: the owner of the database decides when; run it when every member has the new files).

Silence can be a fault: a control file that does not parse, of any extension on the primary's host, installed or not, fails the whole query there, and the alert is then silent for the whole cluster. `PostgresSlowTierStalled` stays quiet, because the slow tier's heartbeat is a query of its own. To see it: the Collector logs the failed query, and `SELECT * FROM pg_available_extensions` on the server names the file.

Not seen by this alert: extensions of other databases than the one the slow tier reads, and the library a session has loaded. PostgreSQL 18 has [`pg_get_loaded_modules()`](https://www.postgresql.org/docs/18/functions-info.html), which lists the modules of the current session only; the pack does not read it.

Seen in the lab:

- slice1: `extension-files-differ` (suite `slice1-20261229T101047Z-1764fdc`: the standby's files offer `plpgsql` 0.9, the primary's 1.0; delivered 776 s after the start)

## PostgresStandbyNotStreaming

A standby is in recovery without a streaming WAL receiver while another member is writable. Reference: [PostgresStandbyNotStreaming](../reference/postgresql-pack-alerts.md#postgresstandbynotstreaming).

Look first: On the standby, then on the primary.

```sql
SELECT pg_is_in_recovery() AS recovery_active,
       (EXISTS (SELECT 1 FROM pg_stat_wal_receiver WHERE status = 'streaming'))::int AS wal_receiver_streaming;
SELECT * FROM pg_stat_wal_receiver;      -- standby
SELECT * FROM pg_stat_replication;       -- primary
```

The first statement is the recovery and receiver part of the second query of `packs/postgresql/queries.yaml`; the views are those the description names.

Seen in the lab:

- k8s: `replica-cut`, `slot-retaining-wal` (suite `k8s-20261118T194429Z-37e22f2`)
- pgha: `network-partition-replica`, `replica-not-eligible`, `synchronous-standby-cut` (suite `pgha-20261118T225346Z-e47dc14`)
- slice1: `repl-cut` (suite `slice1-20261118T134118Z-37e22f2`)
- stage3: `replica-not-eligible` (suite `stage3-20261118T214721Z-e47dc14`)

## PostgresSynchronousStandbyMissing

The primary lists fewer synchronous standbys than `synchronous_standby_names` requires, so commits wait. Reference: [PostgresSynchronousStandbyMissing](../reference/postgresql-pack-alerts.md#postgressynchronousstandbymissing).

Look first: On the primary.

```sql
SELECT current_setting('synchronous_standby_names') AS synchronous_standby_names,
       (SELECT count(*) FROM pg_stat_replication WHERE sync_state IN ('sync', 'quorum')) AS synchronous_standby_count;
```

The synchronous replication query of `packs/postgresql/queries.yaml`, without the parsing of the setting.

Seen in the lab:

- pgha: `synchronous-standby-cut` (suite `pgha-20261118T225346Z-e47dc14`)

## PostgresReplayBacklog

A standby has received WAL that it has not replayed. Reference: [PostgresReplayBacklog](../reference/postgresql-pack-alerts.md#postgresreplaybacklog).

Look first: On the standby.

```sql
SELECT pg_wal_lsn_diff(pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn()) AS replay_backlog,
       pg_get_wal_replay_pause_state() AS replay_pause_state;
```

The replay backlog and pause columns of the second query of `packs/postgresql/queries.yaml`; a state other than `not paused` is the paused case.

Seen in the lab:

- pgha: `replay-paused` (suite `pgha-20261118T225346Z-e47dc14`)
- slice1: `replay-paused` (suite `slice1-20261118T134118Z-37e22f2`)
- stage3: `replay-paused` (suite `stage3-20261118T214721Z-e47dc14`)

## PostgresReplicationDelay

A standby is behind in time by more than the limit (300 s unless the lab sets `obenhub.postgresql.replication_delay.limit`). Reference: [PostgresReplicationDelay](../reference/postgresql-pack-alerts.md#postgresreplicationdelay).

Look first: `postgresql.replication.application_name` and `.client_address` name the standby or subscriber, `service.instance.id` the server that sends the WAL. On that server:

```sql
SELECT client_addr, application_name, state, write_lag, flush_lag, replay_lag FROM pg_stat_replication;
```

A `replay_lag` far above `flush_lag` means the standby has the WAL and does not replay it: go on with [PostgresReplayBacklog](#postgresreplaybacklog). When all three are high, the network or the standby's disk is slow. A standby delayed on purpose (`recovery_min_apply_delay` above the limit) fires all the time: silence it or raise the limit, which holds for all servers.

`replay_lag` counts from the connection: a standby that has just come back shows less than it is behind, and the alert can resolve and fire again while it catches up. The query below shows how old its data is; on an idle primary that is more than the delay.

On the standby:

```sql
SELECT clock_timestamp() - pg_last_xact_replay_timestamp() AS transaction_age;
```

Seen in the lab:

- slice1: `replay-paused` (suite `slice1-20261226T210312Z-f2cb1d0`: delivered 418 s after the pause)

## PostgresSnapshotHeldTooLong

A client transaction or prepared transaction has held a snapshot or an xid for longer than its limit (1800 s unless the lab sets `obenhub.postgresql.snapshot_age.limit`), which holds back the xmin horizon. Reference: [PostgresSnapshotHeldTooLong](../reference/postgresql-pack-alerts.md#postgressnapshotheldtoolong).

Look first: On the instance named in the alert.

```sql
SELECT pid, state, xact_start, clock_timestamp() - xact_start AS age, backend_xmin, backend_xid
FROM pg_stat_activity
WHERE (backend_xmin IS NOT NULL OR backend_xid IS NOT NULL)
  AND backend_type = 'client backend' AND pid <> pg_backend_pid()
ORDER BY xact_start;
SELECT * FROM pg_prepared_xacts;
```

A row of `pg_prepared_xacts` is a two-phase commit whose second half has not come. No session holds it, so ending sessions changes nothing, and it survives a restart. It also keeps its locks. The application or transaction manager that owns the `gid` decides between commit and rollback; when it is gone for good, the owner of the transaction or a superuser runs `COMMIT PREPARED '<gid>'` or `ROLLBACK PREPARED '<gid>'` in the same `database`.

The `snapshot_oldest_age` part of the session query of `packs/postgresql/queries.yaml`, listing sessions instead of taking the maximum.

Named: the instance and, in `postgresql.snapshot.holder`, whether a client transaction (`session`) or a prepared transaction (`prepared_transaction`) holds the oldest one; the other may be over the limit too. When the named one ends and the other is still over it, this alert resolves and a new one names the other about 30 s later: the horizon was held all the time.
When collection fails: the two series vanish and [PostgresSeriesVanished](#postgresseriesvanished) says so.

Seen in the lab:

- managed: `snapshot-held` (suite `managed-20261201T061111Z-facb4f4`)
- slice1: `lock-blocked`, `snapshot-held` (suite `slice1-20261118T134118Z-37e22f2`)
- slice1: `prepared-transaction-orphaned` (suite `slice1-20261228T121606Z-8f2b4fa`)
- slice1: `xmin-horizon-held`, on the standby (trial 2026-12-17, no suite yet)
- stage3: `lock-blocked` (suite `stage3-20261226T094426Z-f75d571`)
- pgha: `lock-blocked` (suite `pgha-20261226T101720Z-f75d571`)
- k8s: `lock-blocked` (suite `k8s-20261226T104833Z-f75d571`)

## PostgresXminHorizonHeld

The oldest xmin or xid held on the instance is older than its limit in transactions (50 million unless the lab sets `obenhub.postgresql.xmin_horizon_age.limit`) and no client snapshot is over its own limit, so vacuum cannot remove row versions because of something a session list on this instance does not show. Reference: [PostgresXminHorizonHeld](../reference/postgresql-pack-alerts.md#postgresxminhorizonheld).

Look first: On the instance named in the alert.

```sql
SELECT 'slot ' || slot_name AS holder, age(xmin) AS xmin_age, age(catalog_xmin) AS catalog_xmin_age
  FROM pg_replication_slots
UNION ALL
SELECT 'walsender ' || application_name, age(backend_xmin), NULL FROM pg_stat_replication
UNION ALL
SELECT 'prepared ' || gid, age(transaction), NULL FROM pg_prepared_xacts
ORDER BY 2 DESC NULLS LAST;
```

The parts of `xmin_horizon_age` in `packs/postgresql/queries.yaml` that are not client sessions. A physical slot with an old `xmin` means the standby behind it runs with `hot_standby_feedback`: run the query of [PostgresSnapshotHeldTooLong](#postgressnapshotheldtoolong) on that standby, the session that holds the horizon is there. An old `catalog_xmin` is a logical slot whose consumer does not confirm; an old prepared transaction has to be committed or rolled back.

Seen in the lab:

- slice1: `xmin-horizon-held` (trial 2026-12-17, no suite yet)

## PostgresConnectionSaturation

Client connections use more than 85 % of the connection limit (critical at 95 %). Reference: [PostgresConnectionSaturation](../reference/postgresql-pack-alerts.md#postgresconnectionsaturation).

Look first: On the instance named in the alert.

```sql
SELECT state, count(*) FROM pg_stat_activity
WHERE backend_type = 'client backend' GROUP BY state ORDER BY count(*) DESC;
SELECT current_setting('max_connections')::int
     - current_setting('superuser_reserved_connections')::int
     - coalesce(current_setting('reserved_connections', true), '0')::int AS client_connection_limit;
SELECT usename, application_name, client_addr, state, count(*)
FROM pg_stat_activity WHERE backend_type = 'client backend'
GROUP BY 1, 2, 3, 4 ORDER BY 5 DESC;
```

The count and the limit of the session query of `packs/postgresql/queries.yaml`; the last statement shows who holds the connections.

Seen in the lab:

- slice1: `connections-exhausted` (suite `slice1-20261118T134118Z-37e22f2`)
- slice1: `connections-ramp` (suite `slice1-20261202T134151Z-08c5c32`): the warning 83 s before the first rejection

## PostgresConnectionStorm

New sessions are opened more than 20 times a second, and more than five times as often as usual. Usual is the largest of three values of the cluster's busiest instance: its highest 5 minute rate in the hour around this time yesterday, the same a week ago, and its average of the day that ended 10 minutes ago. Reference: [PostgresConnectionStorm](../reference/postgresql-pack-alerts.md#postgresconnectionstorm).

Look first: On the instance named in the alert. Short sessions are easy to miss in `pg_stat_activity`, so count first by database, twice, some seconds apart, and then see who is connected.

```sql
SELECT datname, sessions, clock_timestamp() FROM pg_stat_database
WHERE datname IS NOT NULL ORDER BY sessions DESC;
SELECT datname, usename, application_name, client_addr, count(*), max(clock_timestamp() - backend_start) AS oldest
FROM pg_stat_activity WHERE backend_type = 'client backend'
GROUP BY 1, 2, 3, 4 ORDER BY 5 DESC;
```

The count of the `pg_stat_database.sessions` query of `packs/postgresql/queries.yaml`. When the second query does not show the client, `log_connections` writes one line per connection to the server log; switch it off again afterwards.

- The application lost its pool: fix or restart it. A pooler in front of the server keeps the server's sessions open while clients come and go.
- A new job's first night, or the first hours of a working day that neither yesterday nor a week ago had (after a weekend in the first week, or a week after a holiday that followed a weekend): the same load at the same hour is silent from the next day, and one at shifting hours once the day's average carries it. A load that is meant to be this high and fits neither: raise `obenhub.postgresql.session_rate.limit`.

A storm on a quiet replica stays silent below five times what a busy primary of the cluster does. A storm up to five times the usual rate stays silent too, so one that comes back the next day at the same hour is not reported again. The alert resolving does not prove that the storm ended: one that goes on enters the day's average and resolves by itself, after about five hours on a server that rarely gets new sessions. A login that fails (a wrong password, an unknown role) does not count here; see the ERROR and FATAL lines of the server log for those.

Named: the instance, and in the description the database with the most new sessions of the last minute.
When collection fails: `postgresql.session.established` vanishes and [PostgresSeriesVanished](#postgresseriesvanished) says so.

Seen in the lab:

- slice1: `connection-storm` (suite `slice1-20261229T034319Z-f9b6dbb`: 59 new sessions a second while at most 19 were open; delivered 126 s after the start)

## PostgresIdleInTransaction

A client session has been idle in a transaction for more than 300 seconds (critical over 1800 s) unless the lab sets `obenhub.postgresql.idle_in_transaction_age.limit` per severity. Reference: [PostgresIdleInTransaction](../reference/postgresql-pack-alerts.md#postgresidleintransaction).

Look first: On the instance named in the alert.

```sql
SELECT pid, state, state_change, clock_timestamp() - state_change AS idle_for
FROM pg_stat_activity
WHERE backend_type = 'client backend'
  AND state IN ('idle in transaction', 'idle in transaction (aborted)')
  AND pid <> pg_backend_pid()
ORDER BY state_change;
```

The idle-age query of `packs/postgresql/queries.yaml`, listing sessions instead of taking the maximum.

Seen in the lab:

- managed: `idle-in-transaction` (suite `managed-20261201T061111Z-facb4f4`)
- slice1: `idle-in-transaction`, `lock-blocked`, `pgbouncer-pool-saturated` (suite `slice1-20261118T134118Z-37e22f2`)

## PostgresBlockedSessions

A session has waited more than its limit (120 s unless the lab sets `obenhub.postgresql.lock_wait_age.limit`) for a lock. Reference: [PostgresBlockedSessions](../reference/postgresql-pack-alerts.md#postgresblockedsessions).

Look first: the lock records in VictoriaLogs (LogsQL), where the Collector reads them. The alert may come from another target than the blocker's (PgBouncer), so filter by cluster:

```text
_time:15m obenhub.cluster.name:="<cluster>" postgresql.lock.role:* | sort by (_time desc) | fields _time, service.instance.id, _msg, db.query.text
```

One run of the query writes its rows with one `_time`, every 30 s and only while a wait is older than 10 s (`packs/postgresql/queries-locks.yaml`); `blocker` rows wait for nobody, at most 10 of them and 10 `waiter` rows. `postgresql.lock.truncated:="true"` means the run left sessions out: the counts are lower bounds, and a waiter whose blockers were not looked up says so. Then on the instance:

```sql
SELECT pid, locktype, mode, clock_timestamp() - waitstart AS waiting
FROM pg_locks WHERE NOT granted ORDER BY waitstart;
SELECT pid, pg_blocking_pids(pid) AS blockers FROM pg_stat_activity
WHERE cardinality(pg_blocking_pids(pid)) > 0;
-- the sessions at the head of the queue: they block others and wait for nobody
WITH w AS MATERIALIZED (
  SELECT pid, unnest(pg_blocking_pids(pid)) AS blocker
  FROM pg_stat_activity WHERE wait_event_type = 'Lock')
SELECT a.pid, a.usename, a.application_name, a.state, a.xact_start,
       count(DISTINCT w.pid) AS blocks_directly, left(a.query, 60) AS last_query
FROM w JOIN pg_stat_activity a ON a.pid = w.blocker
WHERE a.pid NOT IN (SELECT pid FROM w)
GROUP BY a.pid, a.usename, a.application_name, a.state, a.xact_start, a.query;
```

The last statement names the session to look at when sessions wait in a chain; often it is `idle in transaction`. A prepared transaction shows as blocker pid 0 and is missing there: look in `pg_prepared_xacts`. When the head is a long read and an `ALTER TABLE` waits behind it, every later query on the table queues behind the `ALTER TABLE`: cancel that one (its pid is in the second statement), not the read, and run it again with `lock_timeout` set. The statement that finds the head needs `pg_monitor`: without it other users' sessions are missing and it returns no row, without an error. Cancelling needs the role of that session, or `pg_signal_backend` (not enough for a superuser's session). The first statement is the lock-wait query of `packs/postgresql/queries.yaml` per row; the lock records call `pg_blocking_pids()` at most 20 times per run, the second statement here for every one, so a person runs it once.

Seen in the lab:

- managed: `lock-blocked` (suite `managed-20261201T061111Z-facb4f4`)
- slice1: `lock-blocked` (suite `slice1-20261226T210312Z-f2cb1d0`: the diagnosis event named the blocker and the waiter's `FOR UPDATE`)
- stage3: `lock-blocked` (suite `stage3-20261226T094426Z-f75d571`)
- pgha: `lock-blocked` (suite `pgha-20261226T101720Z-f75d571`)
- k8s: `lock-blocked` (suite `k8s-20261226T104833Z-f75d571`)

## PostgresAdvisoryLockHeld

A session that holds an advisory lock has been idle, outside a transaction, for more than the limit (3600 s unless the lab sets `obenhub.postgresql.advisory_lock_idle_age.limit`). Reference: [PostgresAdvisoryLockHeld](../reference/postgresql-pack-alerts.md#postgresadvisorylockheld).

A session-level advisory lock is held until it is released or the session ends (PostgreSQL 19 docs, explicit-locking, "Advisory Locks"), so while the holder stays, others that ask for the key wait, or with `pg_try_advisory_lock` skip their work without waiting. The age is a lower bound: `pg_locks` has no time of the grant, so the alert counts from the end of the session's last statement.

Look first: the holder, on the instance named in the alert. Without `pg_monitor` (or `pg_read_all_stats`) the state and the time of other users' sessions are empty and their statement reads `<insufficient privilege>`.

```sql
SELECT a.pid, d.datname, a.usename, a.application_name, a.client_addr, a.state,
       clock_timestamp() - a.state_change AS since_last_statement,
       CASE l.objsubid WHEN 1 THEN (l.classid::bigint << 32) | l.objid::bigint END AS bigint_key,
       CASE l.objsubid WHEN 2 THEN l.classid::text || ', ' || l.objid::text END AS two_integer_key,
       l.mode, left(a.query, 60) AS last_query
FROM pg_locks l
JOIN pg_stat_activity a ON a.pid = l.pid
LEFT JOIN pg_database d ON d.oid = l.database
WHERE l.locktype = 'advisory' AND l.granted
ORDER BY a.state_change;
```

A key is a bigint or two integers; the two columns follow how the docs of `pg_locks` show each in `classid`, `objid` and `objsubid`. A negative part of a two-integer key shows as its unsigned value, -1 as 4294967295 (seen on 19.0, 2026-12-28). A key means something only in its database, and only to the application that chose it. `last_query` is the last statement, which need not be the one that took the lock.

- The application lost track of the lock (a missed unlock, a task that ended and kept its connection): ask its owner, then end the holder with `SELECT pg_terminate_backend(<pid>);`. Its locks go with the session. That needs the role of the session or `pg_signal_backend`; a superuser's session needs a superuser.
- An application that elects a leader by a session lock and leaves that session idle on purpose: let it send a statement on that connection more often than the limit. The limit is one for the whole installation, not one per instance: a recorded `obenhub.postgresql.advisory_lock_idle_age.limit` with an instance label raises it for every instance, and a second record makes the rule fail. So raise it for all, or silence the alert of that instance in Alertmanager.
- Behind a transaction pooler, session-level advisory locks do not work (PgBouncer, [features](https://www.pgbouncer.org/features.html): "Never" in transaction pooling): use the transaction-level functions (`pg_advisory_xact_lock`), whose locks are released at the end of the transaction.

Not seen by this alert: a holder that is running a statement or is idle in a transaction (see PostgresIdleInTransaction), and a lock leaked into a pooled server connection that keeps getting statements.

Named: the instance, not the session or the key; the query above finds them.
When collection fails: the series vanishes and [PostgresSeriesVanished](#postgresseriesvanished) says so. Without `pg_read_all_stats` the state of other users' sessions is hidden, the value stays 0 and nothing reports it.

Seen in the lab:

- slice1: `advisory-lock-held` (suite `slice1-20261229T075809Z-2b3368f`: delivered 128 s after the start; a second session's `pg_try_advisory_lock` got false)

## PostgresDeadlocks

The deadlock counter of a database rose within 5 minutes; PostgreSQL aborted one session of each deadlock. Reference: [PostgresDeadlocks](../reference/postgresql-pack-alerts.md#postgresdeadlocks).

Look first: On the instance named in the alert.

```sql
SELECT datname, deadlocks FROM pg_stat_database ORDER BY deadlocks DESC;
```

The counter the alert reads (`postgresql.deadlocks` of the stock receiver); query form from `lab/slice1/scenarios/deadlock.sh`.

Seen in the lab:

- managed: `deadlock` (suite `managed-20261201T061111Z-facb4f4`)
- slice1: `deadlock` (suite `slice1-20261118T134118Z-37e22f2`)

## PostgresStatementLatencyRegression

The statements of one database have taken several times their usual mean execution time for 6 minutes; usual is the median of the last day, over the minutes in which the database had load, or the time around the same hour a day or a week ago when that was longer. A nightly or weekly job therefore fires the first time only, and a fault that returns at the same time the next day or a week later, or lasts a day, is silent then. A server with office hours fires with nothing broken on the first Monday after the installation, on the Monday after a free one, and, for less than an hour, at the start or end of the office hours when the clocks have changed. The metrics store must keep eight days of series, or every Monday is a first one. While a fault goes on, the alert can resolve around the time of the job of yesterday or of last week and fire again after it: a resolved notification alone does not say that the statements are fast again. Reference: [PostgresStatementLatencyRegression](../reference/postgresql-pack-alerts.md#postgresstatementlatencyregression).

Look first: On the instance named in the alert, in the database that has the extension.

```sql
SELECT queryid, calls, round(mean_exec_time) AS mean_ms, round(max_exec_time) AS max_ms, round(total_exec_time) AS total_ms, left(query, 120) AS query
FROM pg_stat_statements WHERE dbid = (SELECT oid FROM pg_database WHERE datname = '<database>')
  AND userid <> (SELECT oid FROM pg_roles WHERE rolname = '<monitoring role>')  -- the alert leaves its statements out
ORDER BY total_exec_time DESC LIMIT 10;
```

The totals run since the last reset, so read them twice a minute apart: the statement whose `total_ms` grows most is the load now. Where the Collector has `db.server.top_query` on (slice1, stage3, pgha, k8s), the log records of that event show the same per interval. Then `EXPLAIN` the statement: a sequential scan on a large table where an index was expected means a dropped or invalid index, a badly wrong row estimate means old statistics (`ANALYZE`). When the plan is the usual one, look for lock waits ([PostgresBlockedSessions](#postgresblockedsessions)): waiting counts as execution time. A new or nightly job with many slower statements fires it too, and is no fault. The alert is silent below 1000 statements in 5 minutes, also when the slowdown itself is why there are so few, and it resolves by itself when the slow minutes outnumber the normal ones of the last day: resolved does not prove repaired, and a second fault on the same day may not raise it at all.

Seen in the lab:

- slice1: `dropped-index` (suite `slice1-20261224T091535Z-4fa7779`: both alerts of the scenario delivered within 503 s of the index drop)

## PostgresRollbackRatioHigh

The share of transactions that roll back in one database has been well above the usual share for 6 minutes. Usual is the median under load of the last day, or the share around this hour a day or a week ago when that was higher, with the same false alarms on a server with office hours as for [PostgresStatementLatencyRegression](#postgresstatementlatencyregression). Reference: [PostgresRollbackRatioHigh](../reference/postgresql-pack-alerts.md#postgresrollbackratiohigh).

Look first: in the PostgreSQL log, the ERROR lines of that database; each names the statement and the reason. In VictoriaLogs:

```text
_time:15m service.name:=postgresql service.instance.id:=<instance> error_severity:=ERROR dbname:=<database> | stats by (state_code, _msg) count() errors | sort by (errors desc) | limit 10
```

One message that repeats is the cause: `canceling statement due to statement timeout` means the statement got slow (see [PostgresStatementLatencyRegression](#postgresstatementlatencyregression); a cancelled statement is not in `pg_stat_statements`), a missing relation, column or privilege means a deployment or a migration, a constraint means the data the application sends. No ERROR lines means the application sends ROLLBACK itself. The share understates the failures when statements run in parallel: each parallel worker counts as two commits. The alert is silent below 1000 transactions in 5 minutes and resolves by itself like the one above.

Seen in the lab:

- slice1: `dropped-index` (suite `slice1-20261224T091535Z-4fa7779`: both alerts of the scenario delivered within 503 s of the index drop): the selects in database `app` had a `statement_timeout` of 20 ms

## PostgresStatementsEvicted

More distinct statements arrived than `pg_stat_statements.max` holds within 5 minutes, so the least used entries were evicted and the statement totals of the pack (`postgresql.statement.*`) undercount. Reference: [PostgresStatementsEvicted](../reference/postgresql-pack-alerts.md#postgresstatementsevicted).

Look first: On the instance named in the alert.

```sql
SELECT dealloc, stats_reset FROM pg_stat_statements_info;
SELECT current_setting('pg_stat_statements.max') AS max, count(*) AS entries FROM pg_stat_statements;
```

The first statement is the counter the alert reads (the `instance` row of the `pg_stat_statements` query in `packs/postgresql/queries.yaml`). Raising `pg_stat_statements.max` needs a restart; statements that differ only in literals are one entry, so a flood of entries usually means unparameterised or generated SQL.

Seen in the lab:

- slice1: `statements-evicted` (suite `slice1-20261125T023101Z-c8f22bd`)

## PostgresAutovacuumOff

The `autovacuum` or `track_counts` setting is off (the `setting` label says which), as read by the slow tier every 5 minutes. Without either, dead tuples are cleaned up only to prevent transaction ID wraparound. Reference: [PostgresAutovacuumOff](../reference/postgresql-pack-alerts.md#postgresautovacuumoff).

Look first: On the instance named in the alert.

```sql
SELECT name, setting, source, sourcefile FROM pg_settings WHERE name IN ('autovacuum', 'track_counts');
```

A `source` of `configuration file` with `postgresql.auto.conf` means `ALTER SYSTEM`; `ALTER SYSTEM RESET autovacuum` and `SELECT pg_reload_conf()` undo it. The series are `postgresql.autovacuum.enabled` and `postgresql.track_counts.enabled` of `packs/postgresql/queries-slow.yaml`.

Seen in the lab:

- slice1: `autovacuum-off` (suite `slice1-20261125T023101Z-c8f22bd`)

## PostgresAutovacuumBacklog

Tables of a database have had more dead tuples than their effective autovacuum vacuum threshold, with no vacuum finished on them in the last three `autovacuum_naptime` intervals, at three collections in a row (every 5 minutes). Reference: [PostgresAutovacuumBacklog](../reference/postgresql-pack-alerts.md#postgresautovacuumbacklog).

Look first: In the database named in the alert, on the instance named in the alert.

```sql
SELECT s.relname, s.n_dead_tup, c.reltuples, c.reloptions, s.last_autovacuum, s.last_vacuum
FROM pg_stat_user_tables s JOIN pg_class c ON c.oid = s.relid
ORDER BY s.n_dead_tup DESC LIMIT 20;
SELECT pid, relid::regclass, phase FROM pg_stat_progress_vacuum;
```

The first statement lists the tables the count is made of; the threshold of a table is `autovacuum_vacuum_threshold + autovacuum_vacuum_scale_factor * reltuples` (the storage parameter in `reloptions` when set, else the setting; from PostgreSQL 18 capped by `autovacuum_vacuum_max_threshold`), the condition in the second query of `packs/postgresql/queries-slow.yaml`. A table vacuumed within the last three `autovacuum_naptime` intervals is not counted, even when it is past the threshold again: autovacuum reaches it (a small table with many updates crosses its threshold between rounds), and a table whose dead tuples a VACUUM cannot remove is held by an old snapshot or a replication slot, which `PostgresSnapshotHeldTooLong` and `PostgresXminHorizonHeld` report. A counted table was not vacuumed for longer: autovacuum is off for it (`PostgresAutovacuumOff`), too slow for the write rate (`autovacuum_vacuum_cost_limit`, `autovacuum_max_workers`), or one VACUUM on it runs longer than three rounds (`pg_stat_progress_vacuum`).

Seen in the lab:

- slice1: `autovacuum-backlog` (suite `slice1-20261125T023101Z-c8f22bd`)

## PostgresAutovacuumTableDisabled

Tables of a database have the storage parameter `autovacuum_enabled` set to false. Reference: [PostgresAutovacuumTableDisabled](../reference/postgresql-pack-alerts.md#postgresautovacuumtabledisabled).

Look first: In the database named in the alert, on the instance named in the alert.

```sql
SELECT c.oid::regclass AS tbl, c.reloptions
FROM pg_class c
WHERE c.relkind IN ('r', 'm', 't') AND c.reloptions::text ~ 'autovacuum_enabled=(false|off|0)'
ORDER BY 1;
```

The same condition as the disabled count of `packs/postgresql/queries-slow.yaml` (which reads the user tables of `pg_stat_user_tables`; this query also lists TOAST tables, whose parameters are set through `toast.autovacuum_enabled`). `ALTER TABLE ... RESET (autovacuum_enabled)` undoes it.

Seen in the lab:

- managed: `autovacuum-off` (suite `managed-20261201T061111Z-facb4f4`)
- slice1: `autovacuum-off` (suite `slice1-20261125T023101Z-c8f22bd`)

## PostgresSequenceNearExhaustion

A sequence of a database has used more than 75 % of its range (`obenhub.postgresql.sequence_utilization.limit`); the range ends at the sequence's `max_value` or at the maximum of the integer column that owns it, whichever is lower. Past the end `nextval` fails, and so does every insert that needs it. The names are in the sequence records of `packs/postgresql/queries-sequences.yaml` where the Collector reads them, and in the diagnosis event under `sequences`. Reference: [PostgresSequenceNearExhaustion](../reference/postgresql-pack-alerts.md#postgressequencenearexhaustion).

Look first: The panel "Sequences the monitoring role cannot read": sequences counted there are not in the alert (no grant, no value), so a 0 there means the alert saw every sequence.

Look first: In the database named in the alert, on the primary, as a role that can read the sequences.

```sql
SELECT q.schemaname, q.sequencename, a.attrelid::regclass AS owning_table, a.attname AS owning_column,
       format_type(a.atttypid, NULL) AS column_type, q.data_type, q.last_value, q.max_value,
       CASE WHEN x.span <= 0 THEN 1 ELSE round((q.last_value::numeric - q.min_value) / x.span, 4) END AS used
FROM pg_sequences q
JOIN pg_namespace n ON n.nspname = q.schemaname
JOIN pg_class c ON c.relnamespace = n.oid AND c.relname = q.sequencename
LEFT JOIN pg_depend d ON d.classid = 'pg_class'::regclass AND d.objid = c.oid
  AND d.refclassid = 'pg_class'::regclass AND d.refobjsubid > 0 AND d.deptype IN ('a', 'i')
LEFT JOIN pg_attribute a ON a.attrelid = d.refobjid AND a.attnum = d.refobjsubid
LEFT JOIN pg_type t ON t.oid = a.atttypid
CROSS JOIN LATERAL (
  SELECT least(q.max_value::numeric,
    CASE format_type(coalesce(nullif(t.typbasetype, 0), t.oid), NULL)
      WHEN 'smallint' THEN 32767 WHEN 'integer' THEN 2147483647 END) - q.min_value AS span
) x
WHERE q.increment_by > 0
ORDER BY used DESC NULLS LAST LIMIT 10;
```

The ascending case of the sequence query of `packs/postgresql/queries-slow.yaml` per sequence (a descending sequence is counted from its `max_value` down; this listing leaves it out). A sequence whose `owning_column` is `integer` and `data_type` `bigint` ends at the column's maximum, not its own. Change the column to `bigint` (`ALTER TABLE ... ALTER COLUMN ... TYPE bigint` rewrites the table under an exclusive lock; plan it) and, if the sequence is `integer`, `ALTER SEQUENCE ... AS bigint`. A sequence whose values may be reused can be reset with `ALTER SEQUENCE ... RESTART`.

Seen in the lab:

- managed: `sequence-near-exhaustion` (suite `managed-20261201T061111Z-facb4f4`)
- slice1: `sequence-near-exhaustion` (suite `slice1-20261224T221959Z-02e09ed`: the diagnosis event named the sequence and its column)
- stage3: `sequence-near-exhaustion` (suite `stage3-20261226T094426Z-f75d571`)
- pgha: `sequence-near-exhaustion` (suite `pgha-20261226T101720Z-f75d571`)
- k8s: `sequence-near-exhaustion` (suite `k8s-20261226T104833Z-f75d571`)

## PostgresLockTableSaturation

The shared lock table holds at least 80 % of its capacity (`obenhub.postgresql.lock_table_saturation.limit`), `max_locks_per_transaction` * (`max_connections` + `max_prepared_transactions`), for 2 minutes. When it is full, statements that need another lock fail with out of shared memory. Reference: [PostgresLockTableSaturation](../reference/postgresql-pack-alerts.md#postgreslocktablesaturation).

Look first: On the instance named in the alert.

```sql
SELECT pid, count(DISTINCT (locktype, database, relation, page, tuple, virtualxid, transactionid::text, classid, objid, objsubid)) AS objects,
       count(*) FILTER (WHERE locktype = 'advisory') AS advisory
FROM pg_locks
WHERE NOT fastpath AND mode <> 'SIReadLock'
GROUP BY pid ORDER BY objects DESC LIMIT 10;
```

The count the alert reads (`queries.yaml`, the `pg_locks` query) per session. Join `pid` to `pg_stat_activity` to see what the top session runs. Typical holders: a `pg_dump` of a database with many tables, a query over a partitioned table with thousands of partitions, and advisory-lock use. Raise `max_locks_per_transaction` (restart) if the load is legitimate.

Seen in the lab:

- slice1: `lock-table-saturated` (suite `slice1-20261129T225815Z-a08712a`)

## PostgresInvalidIndex

An index of a database has `pg_index.indisvalid` false and no `CREATE INDEX` or `REINDEX` is building it, as read by the slow tier every 5 minutes. Usually a `CREATE INDEX CONCURRENTLY` that failed (a duplicate in a unique build, a deadlock, a cancel): queries ignore the index but every write still maintains it. Reference: [PostgresInvalidIndex](../reference/postgresql-pack-alerts.md#postgresinvalidindex).

Look first: In the database named in the alert, on the primary.

```sql
SELECT i.indexrelid::regclass AS index, i.indrelid::regclass AS table, i.indisunique, pg_size_pretty(pg_relation_size(i.indexrelid)) AS size
FROM pg_index i
WHERE NOT i.indisvalid
ORDER BY pg_relation_size(i.indexrelid) DESC;
```

The indexes the alert counts, without the exclusion of running builds (check `pg_stat_progress_create_index` for those); add `AND c.relkind <> 'I'` after joining `pg_class c` on `c.oid = i.indexrelid` to leave out partitioned parent indexes, which `CREATE INDEX ... ON ONLY` leaves invalid until the partitions' indexes are attached (a documented online build, not counted). While a build runs on a table, an older failed index of that table is not counted either, and shows again when the build ends. `DROP INDEX CONCURRENTLY` the index and build it again after fixing the cause; for a unique index look for the duplicates first.

Seen in the lab:

- managed: `index-invalid` (suite `managed-20261201T061111Z-facb4f4`)
- slice1: `index-invalid` (suite `slice1-20261129T225815Z-a08712a`)

## PostgresTempFileSpill

A database has written more temporary file bytes per second than the threshold (default 1 MiB/s, averaged over 5 minutes) for 6 minutes. Reference: [PostgresTempFileSpill](../reference/postgresql-pack-alerts.md#postgrestempfilespill).

Look first: on the instance named in the alert, the statements with the most temporary blocks (needs `pg_stat_statements`).

```sql
SELECT d.datname, s.queryid, s.calls, s.temp_blks_written, left(s.query, 200) AS query
FROM pg_stat_statements s JOIN pg_database d ON d.oid = s.dbid
WHERE s.temp_blks_written > 0 ORDER BY s.temp_blks_written DESC LIMIT 10;
```

The view records a statement when it ends successfully, so one that still runs, or was cancelled, is missing. Without the extension, or for those, set `log_temp_files` (for example `ALTER SYSTEM SET log_temp_files = '10MB'; SELECT pg_reload_conf();`): the server then logs each temporary file of at least that size, when it is deleted, with its statement. Then decide between a plan or index that avoids the sort, and a larger `work_mem` for that role or session; `work_mem` applies per sort or hash, not per session, so do not raise it for the whole server without that sum.

Seen in the lab:

- slice1: `temp-spill` (suite `slice1-20261224T194139Z-5b8c212`: delivered 510 s after the load started)

## PostgresCheckpointsRequested

More than 3 requested checkpoints in 5 minutes on a primary. Usually WAL reached `max_wal_size` before `checkpoint_timeout`, but `CHECKPOINT`, `CREATE DATABASE`, base backups, promotion and shutdown also request one (the scenario pauses pgBackRest backups for that reason). Reference: [PostgresCheckpointsRequested](../reference/postgresql-pack-alerts.md#postgrescheckpointsrequested).

Look first: On the primary.

```sql
SELECT num_requested FROM pg_stat_checkpointer;
SHOW max_wal_size;
```

First statement from `requested()` in `lab/slice1/scenarios/checkpoint-pressure.sh`. Assumption: `pg_stat_checkpointer` exists from PostgreSQL 17; slice1 runs 19, the other labs 18.

Seen in the lab:

- slice1: `checkpoint-pressure` (suite `slice1-20261118T134118Z-37e22f2`)

## PostgresWalSpike

The primary has written more than five times the usual WAL of its cluster, and more than 1 MiB/s, for 6 minutes (`obenhub.postgresql.wal_rise.limit`, `obenhub.postgresql.wal_rate.limit`). Usual is the median of the last day, or the time around this hour a day or a week ago when that was more. A bulk load, a job that rewrites rows without changing them, or a new index does this. Reference: [PostgresWalSpike](../reference/postgresql-pack-alerts.md#postgreswalspike).

Look first: which statement writes it. The totals run since the last reset, so read them twice a minute apart.

```sql
SELECT queryid, calls, wal_records, wal_fpi, pg_size_pretty(wal_bytes) AS wal, left(query, 120) AS query
FROM pg_stat_statements ORDER BY wal_bytes DESC LIMIT 10;
```

After the spike, where [WAL records](https://github.com/msavdert/obenhub/blob/main/packs/postgresql/README.md#wal-records) are collected, the records answer: in VictoriaLogs, the largest counter of each statement in the time range minus its smallest (set the range to the spike; `service.instance.id` is the alert's).

```text
service.instance.id:="pg-primary" postgresql.statement.wal.written:*
| stats by (db.namespace, postgresql.queryid, db.query.text) min(postgresql.statement.wal.written) lowest, max(postgresql.statement.wal.written) highest
| math highest - lowest as written
| sort by (written desc) | limit 10
```

A statement that the earlier readings do not have shows too little here, and a counter reset misleads it. The diagnosis event of the alert handles both (`wal_writers`).

For INSERT, UPDATE and DELETE, many `wal_fpi` (full page images) for few records mean that checkpoints come too often for the load (building an index writes full pages anyway): see [PostgresCheckpointsRequested](#postgrescheckpointsrequested). VACUUM and COPY are in the view as well; autovacuum is not.

A planned load ends by itself. Until then watch what the WAL fills: [PostgresArchiveBacklog](#postgresarchivebacklog), [PostgresReplicationSlotNearLoss](#postgresreplicationslotnearloss) and [PostgresReplayBacklog](#postgresreplaybacklog). A load that comes every day or every week at the same hour fires the first time only; for the false alarms on a server with office hours see [PostgresStatementLatencyRegression](#postgresstatementlatencyregression).

Seen in the lab:

- slice1: `wal-spike` (suite `slice1-20261227T162213Z-0883bfd`: delivered 498 s after the start of the load; the rule waits 6 minutes; its diagnosis event has the job's `INSERT` first, with 96.5 % of the WAL)

## PostgresPhysicalSlotInactive

A physical replication slot has had no consumer for more than its limit (900 s unless the lab sets `obenhub.postgresql.physical_slot_inactive_age.limit`) and keeps WAL. Reference: [PostgresPhysicalSlotInactive](../reference/postgresql-pack-alerts.md#postgresphysicalslotinactive).

Look first: On the primary, the slot query (see the top of this page).

Seen in the lab:

- k8s: `fenced`, `replica-cut`, `slot-retaining-wal` (suite `k8s-20261118T194429Z-37e22f2`)
- managed: `physical-slot-inactive` (suite `managed-20261201T061111Z-facb4f4`)
- pgha: `network-partition-replica`, `synchronous-standby-cut` (suite `pgha-20261118T225346Z-e47dc14`)
- slice1: `physical-slot-inactive`, `slot-retaining-wal`, `standby-stopped` (suite `slice1-20261118T134118Z-37e22f2`)
- slice1: `slot-near-loss` (suite `slice1-20261128T051348Z-8b8aa66`)

## PostgresReplicationSlotInvalidated

A replication slot is invalidated and no longer retains WAL; the consumer that depended on it has to be rebuilt. Reference: [PostgresReplicationSlotInvalidated](../reference/postgresql-pack-alerts.md#postgresreplicationslotinvalidated).

Look first: On the primary, the slot query (see the top of this page); `wal_status` and `invalidation_reason` say why.

Seen in the lab:

- slice1: `slot-invalidated` (suite `slice1-20261118T134118Z-37e22f2`)

## PostgresReplicationSlotRetainingWAL

A valid slot holds back more than its limit of WAL (8 GiB unless the lab sets `obenhub.postgresql.slot_retained_wal.limit`), so the WAL volume is filling. Reference: [PostgresReplicationSlotRetainingWAL](../reference/postgresql-pack-alerts.md#postgresreplicationslotretainingwal).

Look first: On the primary, the slot query (see the top of this page); `retained_wal` is the value the alert reads.

Seen in the lab:

- k8s: `slot-retaining-wal` (suite `k8s-20261118T194429Z-37e22f2`)
- slice1: `slot-retaining-wal` (suite `slice1-20261118T134118Z-37e22f2`)

## PostgresReplicationSlotNearLoss

A slot on a primary is falling behind, and at the WAL rate of the last 5 minutes it runs out of `max_slot_wal_keep_size` in less than an hour (`obenhub.postgresql.slot_time_to_loss.limit`). A lost slot cannot be resumed: its standby has to be rebuilt or its subscriber re-synchronised. Reference: [PostgresReplicationSlotNearLoss](../reference/postgresql-pack-alerts.md#postgresreplicationslotnearloss).

Look first: On the primary, `SELECT slot_name, active, wal_status, safe_wal_size FROM pg_replication_slots`; `safe_wal_size` is the number of bytes left to write. The panel "Replication slots: projected time to loss" shows the same figure divided by the WAL rate. Bring the consumer back first; raising `max_slot_wal_keep_size` buys time at the cost of disk. A slot with `max_slot_wal_keep_size = -1` is never evaluated, so it can fill the volume instead: `PostgresReplicationSlotRetainingWAL` is the alert for that.

Seen in the lab:

- k8s: `slot-retaining-wal` (suite `k8s-20261127T232210Z-83782bf`)
- pgha: `replica-not-eligible` (suite `pgha-20261127T213554Z-83782bf`)
- slice1: `slot-near-loss` (suite `slice1-20261128T051348Z-8b8aa66`)
- stage3: `replica-not-eligible` (suite `stage3-20261127T202646Z-83782bf`)

## PostgresArchivingFailing

The `archive_command` ran and failed, and the last failure is newer than the last success. Reference: [PostgresArchivingFailing](../reference/postgresql-pack-alerts.md#postgresarchivingfailing).

Look first: On the primary.

```sql
SELECT * FROM pg_stat_archiver;
```

The view of the archiver query of `packs/postgresql/queries.yaml`; compare `last_failed_time` with `last_archived_time`.

The server log only has the exit code (`archive command failed with exit code ...`). The command's own message goes to the server's standard error: with `logging_collector` on that is the `.log` file in `log_directory`, also when `log_destination` is `jsonlog`.

Seen in the lab:

- slice1: `archiver-failing` (suite `slice1-20261118T134118Z-37e22f2`)

## PostgresArchiveBacklog

More WAL segments than the limit (64 unless the lab sets `obenhub.postgresql.archive_ready_files.limit`) wait for the archiver, so they stay in `pg_wal` and can fill the disk. Reference: [PostgresArchiveBacklog](../reference/postgresql-pack-alerts.md#postgresarchivebacklog).

Look first: On the primary.

```sql
SELECT count(*) AS ready_files FROM pg_ls_archive_statusdir() WHERE name LIKE '%.ready';
SELECT * FROM pg_stat_archiver;
```

The archiver query of `packs/postgresql/queries.yaml`, the `ready_files` subquery first.

Seen in the lab:

- slice1: `archiver-failing` (suite `slice1-20261118T134118Z-37e22f2`)

## PostgresCertificateExpiring

The server certificate has less than 14 days left (critical: under 3 days, or expired), unless the lab sets `obenhub.postgresql.certificate_expiry.limit` per severity. The series exists only with the optional Collector add-on of the [PostgreSQL pack](https://github.com/msavdert/obenhub/blob/main/packs/postgresql/README.md#server-certificate). At the expiry the server goes on and `sslmode=require` still connects; clients with `verify-ca` fail (tried on 19.0), and so do `verify-full` clients and a standby with `verify-full` when it next connects (derived, not tried). Reference: [PostgresCertificateExpiring](../reference/postgresql-pack-alerts.md#postgrescertificateexpiring).

Look first: What the instance named in the alert serves, from a machine that reaches it.

```bash
openssl s_client -starttls postgres -connect db1.example.net:5432 </dev/null 2>/dev/null |
  openssl x509 -noout -subject -issuer -enddate
```

Then the file the server is configured to read: `SHOW ssl_cert_file;` (a relative path is inside the data directory), and `openssl x509 -noout -enddate -in <file>` on the server.

- The file is as old as what is served: renew the certificate, replace the certificate and key files (the key stays readable by the server user only), then `SELECT pg_reload_conf();`. Each member of a cluster has its own.
- The file is newer than what is served: it was never reloaded, so run `SELECT pg_reload_conf();`. When a reload finds an error in these files the old certificate stays in use and the server log says why (PostgreSQL 18 docs, "SSL Server File Usage").
- With a `file_path` target (15 and 16) the alert reads the file, so a renewed file that was never reloaded resolves it: compare with what is served.
- Software that renews late by design (CloudNativePG: 7 days before the expiry by default) needs a lower warning limit.

The alert resolves at the first check after the reload, by default up to one hour later.

Named: the instance and, in `tlscheck.target`, the certificate that expires first.
When collection fails: the alert ends 3 h after the last check that succeeded and [PostgresCertificateCheckStopped](../reference/postgresql-pack-alerts.md#postgrescertificatecheckstopped) takes over, which names the instance and the target and lasts until a check succeeds, for at most 7 days; TLS switched off on purpose is silenced or waited out.

Seen in the lab:

- pgha: `server-certificate-expiring` (suite `pgha-20261229T090518Z-2b3368f`: a certificate with 5 days left, delivered 90 s after the start; `verify-full` still connected)

## PostgresSeriesVanished

A metric of the pack that existed during the last hour is gone on an instance whose heartbeat is still present; the metric name is in the alert. Reference: [PostgresSeriesVanished](../reference/postgresql-pack-alerts.md#postgresseriesvanished).

A `postgresql.replication_slot.*` metric is not reported while `postgresql.replication_slot.count` is 0, as on the new standby after a switchover of two members. When it is reported, the server still has slots, or the count is missing too: the query failed. A slot that was the only one and was dropped by mistake, or a logical slot that the new primary does not have after a switchover, does not fire this alert; look at the consumer (`PostgresStandbyNotStreaming`, and on 17 and later `PostgresLogicalSubscriptionNotStreaming`). No alert of the pack sees it for a subscriber on 15 or 16, for `pg_receivewal` or for a logical consumer that is not PostgreSQL.

Look first: Errors of the monitoring role in the PostgreSQL log.

```logsql
service.name:=postgresql user:=otel_monitor error_severity:in(ERROR,FATAL,PANIC) _time:>$T_START | sort by (_time desc) | limit 20 | fields _time,_msg
```

Form from `lab/slice1/scenarios/control.sh` (the k8s lab names the field `user_name`, `lab/k8s/scenarios/control.sh`) and `lab/pgha/scenarios/leader-killed.sh` (sort, limit, fields); run through the VictoriaLogs query endpoint `/select/logsql/query`, as `vl` in `lab/scenarios/lib-core.sh`. `$T_START` is an RFC 3339 time.

Seen in the lab:

- slice1: `permission-revoked` (suite `slice1-20261225T014831Z-376a357`)

## PostgresLogicalApplyErrors

A logical subscription raised its apply or sync error counter by 2 or more within 3 minutes: the apply worker keeps failing on a change. Reference: [PostgresLogicalApplyErrors](../reference/postgresql-pack-alerts.md#postgreslogicalapplyerrors).

Look first: On the subscriber.

```sql
SELECT * FROM pg_stat_subscription_stats;
```

The subscription query of `packs/postgresql/queries.yaml` (its sync error count is `sync_error_count` below 19 and `sync_table_error_count` plus `sync_seq_error_count` from 19); the `confl_*` columns of the same view are the conflict counters of the query after it.

Seen in the lab:

- slice1: `logical-conflict` (suite `slice1-20261118T134118Z-37e22f2`)

## PostgresLogicalSubscriptionNotStreaming

An enabled subscription has no apply worker, or no message for over its limit (300 s unless the lab sets `obenhub.postgresql.subscription_msg_age.limit`), without errors that `PostgresLogicalApplyErrors` would own. Reference: [PostgresLogicalSubscriptionNotStreaming](../reference/postgresql-pack-alerts.md#postgreslogicalsubscriptionnotstreaming).

Look first: On the subscriber.

```sql
SELECT s.subname, s.subenabled, a.worker_type, a.pid, a.last_msg_receipt_time
FROM pg_subscription s LEFT JOIN pg_stat_subscription a ON a.subid = s.oid;
```

The subscription query of `packs/postgresql/queries.yaml`, columns unaggregated.

Seen in the lab:

- slice1: `logical-cut` (suite `slice1-20261118T134118Z-37e22f2`)

## PostgresLogicalSlotStalled

A logical slot on the publisher has been inactive for over its limit (900 s unless the lab sets `obenhub.postgresql.logical_slot_inactive_age.limit`), or has more WAL unconfirmed than its limit (4 GiB unless the lab sets `obenhub.postgresql.logical_slot_unconfirmed_wal.limit`). Reference: [PostgresLogicalSlotStalled](../reference/postgresql-pack-alerts.md#postgreslogicalslotstalled).

Look first: On the publisher.

```sql
SELECT slot_name, active, inactive_since, confirmed_flush_lsn,
       pg_wal_lsn_diff(pg_current_wal_lsn(), confirmed_flush_lsn) AS unconfirmed_wal
FROM pg_replication_slots WHERE slot_type = 'logical';
```

The slot query of `packs/postgresql/queries.yaml` (`unconfirmed_wal`).

Seen in the lab:

- slice1: `subscription-disabled` (suite `slice1-20261118T134118Z-37e22f2`)

## PostgresDataCorruption

PostgreSQL found damaged data. Two rules share the name: a rise of `pg_stat_database.checksum_failures` and server log lines with SQLSTATE XX001 or XX002 (a failed page verification is logged with XX001). It resolves by itself once 10 minutes pass without a new report, which means only that none arrived, not that the damage is repaired. Reference: [PostgresDataCorruption](../reference/postgresql-pack-alerts.md#postgresdatacorruption).

Look first: Which relation and database.

```logsql
_time:1h service.name:=postgresql service.instance.id:=<instance> (state_code:in(XX001, XX002) or sql_state_code:in(XX001, XX002)) | fields _time, _msg, database_name, dbname
```

Then stop writing to the relation and find the cause (disk, controller, memory) before repairing. An index can be rebuilt (REINDEX). A damaged heap page is restored from a backup or a standby that has it intact; `pg_amcheck` finds further damage. `zero_damaged_pages` and `ignore_checksum_failure` lose data and are a last resort after a copy of the files (PostgreSQL 18 docs, runtime-config-developer). Run a pgBackRest backup only when the damage is understood: it reads the files and flags the backup.

Seen in the lab:

- slice1: `data-corrupted` (suite `slice1-20261224T194139Z-5b8c212`: delivered 104 s after the start; both rules fired)

## PostgresRecoveryConflicts

A standby cancelled queries or ended sessions because they held up the replay of WAL for longer than `max_standby_streaming_delay` (30 s by default). The client gets SQLSTATE 40001, "canceling statement due to conflict with recovery", or loses its connection when it sat idle in a transaction. Reference: [PostgresRecoveryConflicts](../reference/postgresql-pack-alerts.md#postgresrecoveryconflicts).

Look first: on the standby, which kind it is; the server log has the statement. The alert covers the databases the Collector's receiver lists.

```sql
SELECT * FROM pg_stat_database_conflicts WHERE datname = '<database>';
```

- `confl_snapshot`: vacuum on the primary removed row versions that the query could still see. Shorten the query, or turn on `hot_standby_feedback` on the standby, which makes the primary keep those rows for as long as the query runs: bloat there, and [PostgresXminHorizonHeld](#postgresxminhorizonheld) when it lasts.
- `confl_lock`: a statement on the primary took ACCESS EXCLUSIVE on a table the query reads (DDL, TRUNCATE, or vacuum cutting off the empty end of a table). Move the DDL out of the reporting hours.
- `confl_bufferpin`, `confl_deadlock`, `confl_tablespace`: rare; the log line's DETAIL says what was held.

A higher `max_standby_streaming_delay` lets queries finish at the price of a standby that falls behind for that long ([PostgresReplicationDelay](#postgresreplicationdelay)); a standby kept for failover should not have it.

Every conflict fires, because each one is a failed query of a client. On a standby for reports, where that is accepted, silence the alert for that instance in Alertmanager (matchers `alertname="PostgresRecoveryConflicts"`, `obenhub_cluster_name="<cluster>"` and `service_instance_id="<instance>"`; a silence has an end, so renew it or put a route for these labels in the configuration): a recorded `obenhub.postgresql.recovery_conflicts.limit` holds for all servers.

Seen in the lab:

- slice1: `recovery-conflict` (suite `slice1-20261226T210312Z-f2cb1d0`: delivered 90 s after the start; 7 sessions ended, 1 query cancelled)

## PostgresFatalErrors

More than 5 FATAL server log lines on one instance in 5 minutes with a SQLSTATE that no other alert explains. FATAL ends one session or process, so something keeps being ended: a client that asks for a database that does not exist, or a process that fails each time it starts. A LogsQL rule, evaluated by vmalert-logs against VictoriaLogs. Reference: [PostgresFatalErrors](../reference/postgresql-pack-alerts.md#postgresfatalerrors).

Look first: the lines the alert counts, by SQLSTATE and message, in VictoriaLogs (Grafana, Explore, the VictoriaLogs data source).

```text
_time:15m service.name:=postgresql service.instance.id:=<instance> error_severity:=FATAL -state_code:in(28P01, 28000, 53300, 57P01, 57P03, 57P05, 25P03, 25P04, 40001, 57P04, 08006, XX001, XX002) | stats by (state_code, _msg, user, dbname, remote_host) count() lines | sort by (lines desc) | limit 10
```

The codes left out are normal, such as a shutdown, or have an alert of their own. On CloudNativePG the fields are `sql_state_code`, `user_name` and `database_name`; its `connection_from` holds the client's port as well, so group without it and read it from single lines.

- 3D000, "database ... does not exist": the client passed authentication, so its credential is right and the name is wrong. `SELECT datname FROM pg_database` lists the names that exist: look for a typing error or a new name of the same database. Whether it was renamed, dropped or never created here is in the server log only where DDL is logged (`log_statement = ddl`, set on slice1): the query below lists the DDL of the cluster. A line is written before the statement runs, so look for an ERROR of the same `session_id` before you take one as done. Give it its name back or correct the client's connection string; PgBouncer has the name in its `[databases]` section as well.
- 53100 or 53200: the disk is full or memory ran out. Look at the host first.
- 58P01, 58030 and XX000: a missing file, an I/O error or an internal error. Read the lines around it before restarting anything.

DDL of the cluster in the last day (VictoriaLogs):

```text
_time:24h obenhub.cluster.name:=<cluster> error_severity:=LOG _msg:~"^(statement: |execute )" _msg:~"(?i)\\b(create|alter|drop|grant|revoke|comment|security|import|cluster|repack|refresh|reassign|into)\\b|\\*\\*\\*\\[cut\\]" | fields _time, service.instance.id, user, dbname, session_id, _msg | sort by (_time desc) | limit 30
```

Seen in the lab:

- slice1: `database-renamed` (suite `slice1-20261227T133208Z-677b2d5`: delivered 57 s after the start; its diagnosis event lists the `ALTER DATABASE ... RENAME`)

## PostgresAuthenticationFailures

More than 10 failed logins on one instance in 5 minutes: FATAL server log lines with SQLSTATE 28P01 (wrong password, or a role that does not exist) or 28000 (no `pg_hba.conf` entry, a rejected role). A client holds a wrong credential, or someone is guessing one. A LogsQL rule, evaluated by vmalert-logs against VictoriaLogs. Reference: [PostgresAuthenticationFailures](../reference/postgresql-pack-alerts.md#postgresauthenticationfailures).

Look first: The failed attempts in VictoriaLogs (Grafana, Explore, the VictoriaLogs data source), per user, database and client address.

```text
_time:15m service.name:=postgresql service.instance.id:=<instance> error_severity:=FATAL (state_code:in(28P01, 28000) or sql_state_code:in(28P01, 28000)) | stats by (user, dbname, remote_host, state_code) count() attempts
```

The filter of the rule in `packs/postgresql/log-rules.yml`, grouped by the jsonlog fields that name the client (`user_name`, `database_name` and `connection_from` on CloudNativePG, as a FATAL record of the k8s lab in VictoriaLogs names them, pg-1, 2026-11-27). One user from one address that keeps failing is a client with a stale password: fix the client, not the server. Many users, or one address trying many, is guessing: block the address in `pg_hba.conf` or the firewall. A 28000 for the replication user from a member's own address is a cluster manager whose replication connection `pg_hba.conf` does not allow.

Seen in the lab:

- slice1: `auth-failures` (suite `slice1-20261128T180430Z-bcbd739`)
