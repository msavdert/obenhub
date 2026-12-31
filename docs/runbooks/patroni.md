# Patroni pack runbook

One section for each alert of `packs/patroni/rules.yml` that a lab scenario fires; the other alerts are only in the [generated reference](../reference/patroni-pack-alerts.md). Each section gives what the alert means, the query or command to run first with the file it comes from, and the scenarios that fire it (scripts in `lab/<lab>/scenarios/`) with the latest passing run, named by its `suite` field in `lab/<lab>/results/runs.jsonl`.

Commands several sections use:

`patronictl list` shows the members with role, timeline, lag, the `Maintenance mode` line and the pending-restart flag.

```bash
patronictl -c /etc/patroni/config.yml list
```

From `ptl` in `lab/pgha/scenarios/lib.sh` (as the postgres user on a node; the stage3 lab runs `patronictl list` inside the container, `lab/stage3/scenarios/lib.sh`).

## PatroniNoWritablePrimary

No member of the cluster reports `patroni_primary` 1, so the cluster cannot take writes. Reference: [PatroniNoWritablePrimary](../reference/patroni-pack-alerts.md#patroninowritableprimary).

How long it takes, by what the members report (`packs/patroni/rules.yml`; times as its unit tests pin them, `packs/patroni/tests/no-writable-primary.yml`):

- Every member reports, runs PostgreSQL and none is primary, as when etcd loses quorum: no failover comes to end it, the alert fires after 45 s and arrives within 120 s of the fault (in the lab, counted from when the second of the two etcd members has stopped).
- A member is missing, so a failover can be running: about 90 s after the first scrape without a primary, so it arrives some 121 to 147 s after the fault (the recorded `quorum-lost` runs replayed with a member's PostgreSQL made to look stopped; no scenario runs it). Missing means an expected member of the inventory (`obenhub.expected_scrape`) without `patroni_primary` for 30 s, or a member, of the inventory or not, whose `patroni_postgres_running` is 0 in every sample of the last 30 s (normally two). Quorum lost together with a database node, where etcd runs on the same machines, is this case; so is a demoted leader whose PostgreSQL does not come back as a standby within a scrape or two.
- A member that has been gone, or whose PostgreSQL has been down, for days keeps its cluster at 90 s, a quorum loss included: bring it back, or, if it was removed on purpose, take it out of the inventory and stop its Patroni or its scraping (a stopped PostgreSQL counts whether the inventory names the member or not). A name in the inventory that no member reports under does the same.
- A missing member that comes back without the primary role ends the longer hold: the alert fires 45 s after its return, at 90 s at the latest.
- A stopped PostgreSQL holds the alert back only while it is stopped. In a switchover or failover where every member reports, the alert fires 45 s after the stopped PostgreSQL runs again if there is still no primary (at about 90 s at the latest). Where none was stopped for 30 s, as when the old leader is back as a standby at once and the promotion is slow, it fires after 45 s without a primary.
- A primary that is lost again and again: after two losses of about a minute or more in 10 minutes the longer hold ends, a member missing or not. The third loss fires if it lasts about 90 s, and each later one after 45 s while the earlier ones are still within the 10 minutes (one long outage counts as one loss). On made-up series with a primary that came back for one scrape between losses of 60 to 90 s, the first alert came about 5 minutes after the first loss.
- With a member missing, losses that come less often never fire: losses of 60 s that are 3.5 minutes or more apart, or of 90 s that are 5 minutes apart. Look at the panel of roles and at `PatroniFailoverHappened`.
- A cluster with no `obenhub.expected_scrape` series has no silent member, only one whose PostgreSQL is stopped: a failover in which a member's Patroni is gone pages after 45 s unless a PostgreSQL is seen stopped.

Look first: Members and roles, with `patronictl list` (see the top of this page).

Look first: The DCS behind it.

```bash
etcdctl --endpoints=<all member client URLs> \
  --cacert=/etc/etcd/tls/ca.crt --cert=/etc/etcd/tls/etcdctl.crt --key=/etc/etcd/tls/etcdctl.key \
  endpoint status
```

From `etcd_status` and `ETCD_TLS` in `lab/pgha/scenarios/lib.sh` (run as root on a node; the stage3 lab runs the same `etcdctl endpoint status` without TLS flags, `lab/stage3/scenarios/lib.sh`).

Seen in the lab:

- pgha: `quorum-lost` (suite `pgha-20261118T225346Z-e47dc14`)
- stage3: `quorum-lost` (suite `stage3-20261118T214721Z-e47dc14`)

## PatroniPrimaryNotRunning

A member reports itself as the primary while its PostgreSQL is not running: it keeps the leader key while PostgreSQL crashes, restarts or recovers, so writes fail and no other member takes over until Patroni gives the key up (`primary_start_timeout`, 300 s by default). `PatroniNoWritablePrimary` stays quiet then, one member still says primary. It also fires on a cluster paused on purpose (`patronictl pause`) whose leader's PostgreSQL was stopped, since Patroni keeps the key and the role then and starts nothing (unverified: reasoning from the rule, not seen in a lab run). Reference: [PatroniPrimaryNotRunning](../reference/patroni-pack-alerts.md#patroniprimarynotrunning).

Look first: Members and states, with `patronictl list` (see the top of this page): the leader in state `starting`, `stopped`, `crashed` or `start failed`.

Look first: The PostgreSQL log of the member and the space on its data directory's filesystem.

```bash
df -h /var/lib/postgresql
ls -lt /var/log/postgresql | head -3
journalctl -u patroni --since "-15 min"
```

The data directory and the Patroni unit as in `lab/pgha/scenarios/filesystem-full.sh` (`DATA_DIR`, `UNITS`), the log directory as in `lab/pgha/files/patroni.yml.tmpl` (`log_directory`). A full filesystem also holds back the PostgreSQL log, so lines of the fault can be missing from it.

Seen in the lab:

- pgha: `filesystem-full`, when the leader keeps its key (suite `pgha-20261227T085935Z-00895a0`)

## PatroniFailoverHappened

The highest PostgreSQL timeline of the cluster rose within the last hour: a switchover or a failover, which the metrics cannot tell apart. Reference: [PatroniFailoverHappened](../reference/patroni-pack-alerts.md#patronifailoverhappened).

Look first: Leader and timeline, with `patronictl list` (see the top of this page). The harness reads the leader's `TL` from `patronictl list -f json`, `timeline()` in `lab/scenarios/lib-core.sh`.

Seen in the lab:

- pgha: `leader-killed`, `network-partition`, `switchover` (suite `pgha-20261118T225346Z-e47dc14`)
- pgha: `filesystem-full`, when Patroni hands over (suite `pgha-20261227T085935Z-00895a0`)
- stage3: `leader-killed`, `switchover` (suite `stage3-20261118T214721Z-e47dc14`)

## PatroniFailsafeActive

A member reports failsafe mode: the DCS is unreachable and, with `failsafe_mode` on, the leader keeps the primary because every member of the failsafe topology accepts its call. The leader and the members that accepted report it. One member that does not accept makes the leader demote itself (Patroni 5.0.0, `patroni/ha.py`, `check_failsafe_topology` and `_handle_dcs_error`, read from the installed package), so do not stop or isolate members while it fires. Reference: [PatroniFailsafeActive](../reference/patroni-pack-alerts.md#patronifailsafeactive).

Look first: The DCS, with `etcdctl endpoint status` (see the [etcd pack runbook](etcd.md)); `patronictl list` reads the DCS and is no help here.

Look first: The members the leader must reach, on any node.

```bash
curl -s --cacert /etc/patroni/tls/ca.crt https://<node>:8008/failsafe
```

From `do_GET_failsafe` in `patroni/api.py` (Patroni 5.0.0) and the `restapi` block of `lab/pgha/files/patroni.yml.tmpl`; the stage3 lab's REST API is plain http. Not run in a lab.

Seen in the lab:

- pgha: `failsafe-active` (run 2026-12-23, no suite yet)
- stage3: `failsafe-active` (trial 2026-12-23, no suite yet)

## PatroniReplicaNotEligible

A replica's WAL position is more than 16 MiB behind the leader's, so Patroni will not promote it. Reference: [PatroniReplicaNotEligible](../reference/patroni-pack-alerts.md#patronireplicanoteligible).

Look first: Members and their lag, with `patronictl list` (see the top of this page).

Seen in the lab:

- pgha: `network-partition-replica`, `replica-not-eligible` (suite `pgha-20261118T225346Z-e47dc14`)
- stage3: `replica-not-eligible` (suite `stage3-20261118T214721Z-e47dc14`)

## PatroniClusterPaused

The cluster has been in maintenance mode for 3 minutes, which disables automatic failover. Reference: [PatroniClusterPaused](../reference/patroni-pack-alerts.md#patroniclusterpaused).

Look first: `patronictl list` (see the top of this page) shows `Maintenance mode: on`; end it with resume.

```bash
patronictl -c /etc/patroni/config.yml resume --wait
```

The `Maintenance mode: on` line is what `cluster_paused` greps in `lab/scenarios/lib-core.sh`; `resume --wait` is the revert of `lab/scenarios/patroni/cluster-paused.sh`.

Seen in the lab:

- pgha: `cluster-paused` (suite `pgha-20261118T225346Z-e47dc14`)
- stage3: `cluster-paused` (suite `stage3-20261118T214721Z-e47dc14`)

## PatroniPendingRestart

A PostgreSQL parameter changed on a member needs a restart to take effect. Reference: [PatroniPendingRestart](../reference/patroni-pack-alerts.md#patronipendingrestart).

Look first: The member flagged as pending restart, with `patronictl list` (see the top of this page). The flag shows in the `patronictl list` output (comment in `lab/pgha/scripts/provision.sh`).

Seen in the lab:

- pgha: `pending-restart` (suite `pgha-20261118T225346Z-e47dc14`)
- stage3: `pending-restart` (suite `stage3-20261118T214721Z-e47dc14`)

## PatroniTargetAbsent

Patroni's REST endpoint of a member has not answered for 2 minutes while that node's PostgreSQL heartbeat is present: no failover logic runs there. Reference: [PatroniTargetAbsent](../reference/patroni-pack-alerts.md#patronitargetabsent).

Look first: Patroni's log on the node.

```logsql
host.name:=<node> syslog.identifier:=patroni _time:>$T_START | sort by (_time desc) | limit 20 | fields _time,_msg
```

Field names from `lab/pgha/scenarios/leader-killed.sh` (pgha lab, Patroni under systemd); run through the VictoriaLogs query endpoint `/select/logsql/query`, as `vl` in `lab/scenarios/lib-core.sh`. The stage3 lab runs Patroni in a container and has no such log source (assumption, not checked).

Seen in the lab:

- pgha: `patroni-down` (suite `pgha-20261118T225346Z-e47dc14`)
- stage3: `patroni-down` (suite `stage3-20261118T214721Z-e47dc14`)
