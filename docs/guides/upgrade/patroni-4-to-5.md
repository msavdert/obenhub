# Upgrading Patroni 4 to 5

This page takes a running Patroni 4.1 cluster to 5.0.0 without stopping
PostgreSQL. It is written to be followed by a person at a terminal: every step
says what to type, what you should see, and when to stop.

If you read only one paragraph, read this one. The upgrade itself is a package
installation on each node in maintenance mode, and it went through without a
failed write. The dangerous moment is the end: **never run `patronictl resume`
unless the node that accepts writes is the listed `Leader`, its own Patroni is working,
and no other node accepts writes.** The list alone does not tell you: it shows a leader
whose Patroni has just died for up to 30 more seconds. Ask on the nodes themselves:
`systemctl is-active patroni` and a `dcs_last_seen` of the last 30 seconds
([step 5](#step-5-maintenance-mode-off)) on the leader, and `select pg_is_in_recovery()` on every
node, where only the leader may say `f`. In our rehearsal that one command produced two writable primaries, and 294
commits that clients had been told were safe were thrown away. A node that you cannot
reach counts as writable until you have proved the opposite.

## What this page is based on

| Source | What it was | Used for |
|---|---|---|
| Live upgrade, 2026-12-22 | The [pgha lab](https://github.com/msavdert/obenhub/tree/main/lab/pgha): three Debian 13 VMs, PostgreSQL 18.7, three etcd nodes with TLS, hardware watchdog in `required` mode, under write load. 4.1.5 to 5.0.0 | Timings, outputs |
| Rehearsal, 2026-12-22 | Three throwaway containers with systemd, one etcd, no TLS, no watchdog | Rollback, failure cases, upgrade without a pause, strict synchronous mode |
| Recovery rehearsal, 2026-12-22 | The same kind of containers, new clusters, asynchronous replication, no WAL archiving | The recovery procedures of [section 8](#8-when-something-goes-wrong) |
| Second recovery rehearsal, 2026-12-22 | As above, with a separate WAL directory, a tablespace, WAL archiving, `pg_cron` and password authentication. The commands of the three procedures named on the right were taken from this page and run as they stand, with plain HTTP for the REST API | Two primaries, with and without a working Patroni on the old one; the return of a dead primary; resume with a replica missing |
| Patroni source and documentation at `v4.1.5` and `v5.0.0` | [Release notes](https://github.com/patroni/patroni/blob/v5.0.0/docs/releases.rst), [upgrade section](https://github.com/patroni/patroni/blob/v5.0.0/docs/installation.rst) | What changed, watchdog behaviour |

The host of the rehearsals was busy, so their durations are upper bounds.

Not tested, so check these yourself if they apply to you: RPM systems, pip
installations, Kubernetes, Consul, ZooKeeper, Citus, standby clusters, a real
load balancer, and a start from a version older than 4.1.5. What the recovery
procedures leave open is listed at the [end of section 8](#what-we-did-not-rehearse).

## 1. Does 5.0.0 affect you?

The 4.1.5 configuration of the lab ran unchanged on 5.0.0. Whether yours does
depends on what you use, so go through this table before you plan a date.

| If you use | What changes | What to do |
|---|---|---|
| `synchronous_mode_strict` | With no standby left, Patroni no longer sets `synchronous_standby_names` to `*`. See [section 6](#6-if-you-use-synchronous-replication) | Read section 6. `pg_receivewal --synchronous`, members tagged `nosync` and lagging replicas no longer unblock commits, so none of them can be your emergency exit any more |
| Logical slots with `failover = true` (PostgreSQL 17 and later) | A standby **drops** inactive ones that are not synced, right after the upgrade, even in maintenance mode and even if they are in `ignore_slots` | Run the slot check in [step 2.4](#24-logical-failover-slots) |
| Scripts or dashboards that look for the role `leader` | During a promotion the new leader is listed as `promoted` | Treat "no leader" as "wait", and never pick "any member that is not the leader" as a replica. `patronictl dsn --role primary` ends with an error in that moment |
| A script that parses "switchover failed" | An unknown outcome is now reported as `result unknown` | Check the cluster instead of assuming a failure |
| Watchdog `mode: required` | Since 4.1.6 a node refuses promotion when it cannot set a safe timeout. If all nodes share the cause, no node can become primary | Do the check in [2.7](#27-the-watchdog) on every node |
| A configuration directory that the `postgres` user cannot write to | Since 4.1.6 Patroni writes PostgreSQL's configuration files through a temporary file in the same directory | Check the permissions if you keep these files outside the data directory |
| Slow clients of the REST API | Since 4.1.6 the handshake times out after 2 s and a request after 5 s | Usually nothing. `restapi.handshake_timeout` and `restapi.request_timeout` change it |
| Citus, ZooKeeper with X.509 ACLs, `site` | Special order or prefix needed | Read the warning at the top of the release notes. Not covered here |

The new features (`site`, role-specific parameters,
`manage_synchronized_standby_slots`, `primary_race_backoff`) are off until you
configure them. Do not switch any of them on during the upgrade. Run 5.0.0 for
a while first: going back is simple only while the configuration is one that
4.1 understands.

## 2. Before the day

All commands on this page are typed in a **root shell** (`sudo -i`), in bash.
Define these three helpers in every shell you open, with your own values, and
use a `tmux` or `screen` session so that a lost connection does not end it:

```bash
CLUSTER=pgha                                  # your cluster name (scope)
pctl() { sudo -u postgres patronictl -c /etc/patroni/config.yml "$@"; }
sql()  { sudo -u postgres psql -XAtc "$1"; }
rest() { curl -sS --max-time 5 --cacert /etc/patroni/tls/ca.crt https://127.0.0.1:8008/patroni | python3 -m json.tool; }
```

`rest` asks the Patroni on the node you are on. Take the address and port from
`restapi.connect_address` in your configuration, and your own CA file. The
address must be one that the certificate names; without TLS use
`curl -sS --max-time 5 http://...`. **Run all three on every node now.** You
depend on them later, and this is the moment to find a typing error. If you type
`patronictl` without `-c` and the file name, it may answer `No cluster names were
provided` and still exit with 0.

### 2.1 The cluster is healthy

```console
$ pctl list
+ Cluster: pgha (7711098800239166546) -----+----+-------------+-----+-------------+-----+
| Member | Host      | Role    | State     | TL | Receive LSN | Lag |  Replay LSN | Lag |
+--------+-----------+---------+-----------+----+-------------+-----+-------------+-----+
| pgha-1 | 10.0.0.16 | Replica | streaming | 70 | A4/91D68878 |   0 | A4/91D68878 |   0 |
| pgha-2 | 10.0.0.17 | Replica | streaming | 70 | A4/91D68878 |   0 | A4/91D68878 |   0 |
| pgha-3 | 10.0.0.18 | Leader  | running   | 70 |             |     |             |     |
+--------+-----------+---------+-----------+----+-------------+-----+-------------+-----+
```

Continue only if all of this is true:

- **Every member you expect is in the list.** Count them. A member whose
  Patroni is dead is not shown as "down"; it is simply absent.
- One `Leader` in state `running`, every other member `streaming`.
- The same timeline (`TL`) everywhere, and a lag near 0.
- No `Pending restart` column, and no line `Maintenance mode: on`.

Write down the leader and the timeline. Also note, on each node, when
PostgreSQL started. These values prove afterwards that nothing restarted:

```bash
sql 'select pg_postmaster_start_time()'
```

### 2.2 The versions you have and the one you will get

```bash
pctl version "$CLUSTER"                 # the version each member is RUNNING
dpkg-query -W patroni python3-etcd      # the version that is INSTALLED
apt-get update && apt-cache policy patroni   # on every node
```

`5.0.0-1.pgdg13+1` (Debian 13) must be offered by `apt.postgresql.org`. Always
name the exact version when you install. Several versions are on offer at the
same time, and Debian's own archive has an old one.

The official instructions say `apt-get install patroni patroni-etcd`. On PGDG
for Debian 13 there is no package `patroni-etcd` and that command fails with
`Unable to locate package`. The etcd client is `python3-etcd`; it stays
installed and does not need an upgrade.

### 2.3 The way back

Do this before the upgrade, on **every** node. PGDG may stop offering the old
version one day, and you want the file when you need it:

```bash
install -d -m 0755 /var/cache/patroni-rollback && cd /var/cache/patroni-rollback
apt-get download "patroni=$(dpkg-query -W -f '${Version}' patroni)"   # what is installed now
ls -l                                         # the .deb must be there
cp -a /etc/patroni /root/patroni-config-before-5
```

Once, on any node, save the dynamic configuration that lives in etcd:

```bash
pctl show-config > /root/patroni-dynamic-config-before-5.yml
```

Have a recent, tested backup of the database, as before any change.

### 2.4 Logical failover slots

Only for PostgreSQL 17 and later. Run on **every standby**, and only there: on the
primary the same query lists every failover slot, which means nothing.

```bash
sql "select slot_name, active, failover, synced, temporary from pg_replication_slots
     where slot_type = 'logical' and failover and not synced and not temporary"
```

No output: nothing to do. Every inactive slot listed here is removed within
seconds of 5.0.0 starting on that standby. Such a slot is typically a leftover
on a former primary. In the rehearsal two of them disappeared, one although it
was in `ignore_slots`. If a consumer still needs a slot, sort that out first.

### 2.5 The configuration passes the new version

You can test a file with 5.0.0 without installing it. Do this on every node,
because the local files differ. Type it as one command; the `&&` make sure that
nothing is unpacked anywhere but in a new, empty directory:

```bash
d=$(mktemp -d) && chmod 755 "$d" && cd "$d" &&
  apt-get download patroni=5.0.0-1.pgdg13+1 && dpkg-deb -x patroni_5.0.0*.deb "$d" &&
  sudo -u postgres env PYTHONPATH="$d/usr/lib/python3/dist-packages" \
    python3 -m patroni --validate-config /etc/patroni/config.yml
```

On a node where Patroni runs, this ends with `Port 8008 is already in use` and
`Port 5432 is already in use`. Those two messages are expected, and 4.1.5 prints
them too. To get a clean pass, validate a copy of the file with two unused port
numbers. Any other message is a real problem. The check covers the local file
only, not the configuration in etcd.

### 2.6 Your load balancer

When the package restarts Patroni on the leader, its REST API is gone for a few
seconds: 4.4 s in the live upgrade, 2.1 s in the rehearsal. PostgreSQL accepts
writes the whole time, but a load balancer that asks `/primary` gets no answer.

Find out how long your check tolerates that (for HAProxy: `inter` times `fall`,
and whether `on-marked-down shutdown-sessions` cuts connections). If it is less
than about 10 s, raise it for the upgrade. Otherwise your load balancer causes
the outage that PostgreSQL did not have. We ran no load balancer, so this
follows from the measured gap and is not a test of your setup.

### 2.7 The watchdog

Only if your configuration has a `watchdog` section with `mode: required`. On
every node:

```bash
ls -l /dev/watchdog                              # writable for the postgres user
journalctl -u patroni | grep -i watchdog | tail  # no complaints
```

While the cluster is paused the watchdog is off. After `resume` the leader opens
it again, and if that fails it **demotes itself**. This is also the one case where
stopping Patroni can reset a machine: a driver that cannot be disabled
(`nowayout`) keeps counting. Patroni logs `Watchdog implementation can't be
disabled` for a driver that says so. Test on a replica first.

### 2.8 Tell the monitoring

In maintenance mode there is no automatic failover, so an alert about paused
Patroni is correct and expected. The live upgrade spent two minutes in this
mode. Pick a quiet time in which someone can watch, and do not combine the
upgrade with a PostgreSQL or operating system update.

## 3. The upgrade

The order is: pause, replicas one by one, the leader last, check, resume.

Why pause? The Debian package restarts Patroni while it installs. An unpaused
Patroni takes PostgreSQL down with it, and on the leader that means a failover.
A paused one leaves PostgreSQL running and keeps the leader key.

### Step 1: maintenance mode on

```bash
pctl pause "$CLUSTER" --wait
pctl list          # must now end with: Maintenance mode: on
```

`patronictl` can report a refused request and still exit with 0, so look at the
list. **Stop** if the line is not there. From now on a dead primary is not
replaced automatically, so do not take a break before step 5. If the primary's
host dies in this phase, go to
[The primary's host dies while the cluster is paused](#the-primarys-host-dies-while-the-cluster-is-paused).

### Step 2: the first replica

On one replica:

```bash
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y \
  -o Dpkg::Options::=--force-confold patroni=5.0.0-1.pgdg13+1
```

`--force-confold` keeps your configuration files. A separate
`systemctl restart patroni` is not needed; the package has done it.

Now check this node:

```bash
systemctl is-active patroni
rest
sql 'select pg_postmaster_start_time()'
```

| Check | Expected |
|---|---|
| `systemctl is-active patroni` | `active` |
| `patroni.version` in the answer | `5.0.0` |
| `pause` in the answer | `true` |
| `dcs_last_seen` | within the last 30 seconds (compare with `date +%s`) |
| Start time of PostgreSQL | the value you wrote down |
| `patronictl list` | all members, this one `streaming` |

**The journal looks alarming and is fine.** systemd prints dozens of lines like
these, because PostgreSQL deliberately keeps running while its service restarts:

```text
patroni.service: Unit process 793 (postgres) remains running after unit stopped.
patroni.service: Found left-over process 793 (postgres) in control group while starting unit. Ignoring.
patroni.service: This usually indicates unclean termination of a previous run, or service implementation deficiencies.
```

The line that matters, on the leader, is this one from Patroni:

```text
INFO: Leader key is not deleted and Postgresql is not stopped due paused state
```

If a check fails, do not go to the next node. Go to
[section 8](#8-when-something-goes-wrong). The cluster is safe as it is.

### Step 3: the other replicas

Repeat step 2 on each, one at a time, with all checks in between. A cluster
with both versions works: old and new `patronictl` both ran against it, and
switchovers went through in both directions. It is still a state to pass
through, not one to stay in.

### Step 4: the leader

The same command and the same checks on the leader. Afterwards `patronictl list`
must show the **same leader and the same timeline** as before. The journal may
contain `I am the leader but not owner of the lease` once; that refers to the
lease of the previous process and has no consequence.

### Step 5: maintenance mode off

This is the step that can do harm, so it has its own checklist.

**First wait 35 seconds after the last restart.** The member list comes from
etcd, and etcd keeps a member for `ttl` seconds (30 by default) after its
Patroni has died. During that time a dead node looks perfectly healthy. If your
`ttl` is larger, wait longer than that.

Then all of these must be true at the same moment:

- [ ] `pctl list` shows every member, one `Leader` in state `running`, all
      others `streaming`.
- [ ] On **every node**, `systemctl is-active patroni` says `active`.
- [ ] On **every node**, `rest` answers with the version you intend for that node
      (`5.0.0`, or the old one after a rollback) and a `dcs_last_seen` of the
      last 30 seconds. An old value means that this Patroni runs but has lost
      etcd, which is as dangerous as a dead one.
- [ ] On **every node**, `sql 'select pg_is_in_recovery()'` says `f` on the leader and
      `t` everywhere else. The list alone does not prove this: while paused, a
      writable old primary can have a working Patroni and be listed as `Replica`.
      `resume` would rewind it and delete what only it has. If you find one, go to
      [two primaries](#someone-resumed-too-early-and-there-are-two-primaries).

Only then:

```bash
pctl resume "$CLUSTER" --wait
pctl list          # the line "Maintenance mode: on" must be gone
```

If one of these is not true, leave the cluster paused and repair that node first. A
paused cluster without failover is an inconvenience. A resumed cluster with a
primary that nobody controls is data loss.

If a **replica** cannot be repaired soon, you do not have to stay paused for it. See
[A replica stays away](#a-replica-stays-away-can-i-resume-without-it) for the
conditions. If the **leader** is the missing member, do not resume; see
[Patroni does not start on the leader](#patroni-does-not-start-on-the-leader).

## 4. What it looks like

The live upgrade, measured on every node about every 0.7 s, with a real commit on
the primary each time:

| Time (UTC) | Event | Patroni not answering |
|---|---|---|
| 17:22:02 | Maintenance mode on | |
| 17:22:22 | pgha-1 (replica) restarts on 5.0.0 | 2.5 s |
| 17:22:43 | pgha-2 (replica) restarts on 5.0.0 | 1.9 s |
| 17:23:06 | pgha-3 (leader) restarts on 5.0.0 | 4.4 s |
| 17:24:04 | Checks passed, maintenance mode off | |

- Every commit succeeded: 796 in the ten minutes of the measurement, 172 of them
  between 17:22:00 and 17:24:10. The slowest took 1.5 s, while the package was
  being unpacked on the leader; the median in those two minutes was 0.17 s.
- PostgreSQL did not restart on any node. Leader and timeline did not change.
- The new Patroni on the leader opened the hardware watchdog again.

## 5. Check the result

Right after `resume`:

```bash
pctl version "$CLUSTER"                          # 5.0.0 for every member
pctl list                                        # same leader, same timeline
journalctl -u patroni --since -10min | grep -E 'WARNING|ERROR'
```

With a watchdog in `required` mode, look at the leader in particular. While the
cluster is paused the watchdog is off; after `resume` the leader has to open it
again, and if it cannot (device permissions, for example) it demotes itself. On
the leader, this should print one line:

```bash
ls -l /proc/$(systemctl show -p MainPID --value patroni)/fd | grep watchdog
```

Then prove that failover still works, on the same day, at a time that suits you.
A planned switchover is enough:

```bash
pctl switchover "$CLUSTER"
```

In the lab the switchover after the upgrade interrupted writes for 2.5 s and lost
nothing. We also ran two unplanned failures on 5.0.0. When Patroni on the leader
was frozen, the watchdog reset the machine, and nothing was lost. When the leader
was cut off from the network, another node took over and there were never two
writable primaries, but 19 acknowledged commits were lost: that is the price of
asynchronous replication in an unplanned failover, on 4.1 as on 5.0.

### The new role during a promotion

You may see this for a second or so. It is new in 5.0.0 and normal (condensed from
one sample of `GET /patroni` and `GET /primary` per node and moment):

```text
17:27:12.8  pgha-1=leader/TL70    pgha-3=replica/stopped     GET /primary on pgha-1: 200
17:27:13.3  pgha-1=promoted/TL70  pgha-3=replica/stopped     GET /primary on pgha-1: 200
17:27:14.4  pgha-1=leader/TL71    pgha-3=replica/starting    GET /primary on pgha-1: 200
```

`promoted` means: this node has won and is on its way to being the primary.
`/primary` answers 200 already in that phase, so a load balancer can send
clients there a moment before PostgreSQL accepts writes. That is not new; 4.1.5
did the same. Clients need a retry, as they always did during a switchover.

## 6. If you use synchronous replication

Skip this section if `synchronous_mode` is off.

The normal case is unchanged. What changed is strict mode
(`synchronous_mode_strict: true`) when **no** synchronous standby is left. In
both versions commits wait, as strict mode promises. The way out differs:

| Situation | 4.1.5 | 5.0.0 |
|---|---|---|
| All standbys lost: `synchronous_standby_names` | `*` | keeps the name of the last synchronous standby |
| The standby that is named returns | commits run | commits run |
| A different standby returns | commits run as soon as it streams | commits run after the leader has chosen it, up to one `loop_wait` later |
| `pg_receivewal --synchronous` connects | commits run | **commits still wait** |
| Only a `nosync` member or a lagging replica is connected (release notes, not tested) | commits run | **commits still wait** |
| No standby is known at all | `*` | `__patroni_strict_sync_replica_placeholder__` |

The last row is a name that nobody has, chosen so that commits block. If you see
it, Patroni is telling you that it knows no standby that could confirm a commit.
**Do not edit `synchronous_standby_names` by hand.** Bring a standby back;
Patroni replaces the value itself.

Monitoring that looks for `*` to detect this state goes blind. Alert on the fact
instead: synchronous replication is required and no connected standby has
`sync_state` `sync` or `quorum` in `pg_stat_replication`. The rule
`PostgresSynchronousStandbyMissing` of this project does that and fired in the
lab on 5.0.0.

For the upgrade itself: make sure that all standbys are connected before you
start, and upgrade the standby that is not synchronous first.

A trap for later: cancelling a commit that waits for a standby
(`pg_cancel_backend`) returns success to the client, with the warning that the
transaction was only committed locally. If a failover follows, that row is gone.
`statement_timeout` does not end the wait.

## 7. Going back to 4.1

Patroni does not document a downgrade. We tried it: twice on a whole cluster
with strict synchronous mode, without a restart of PostgreSQL and without a
failed write, and once while the placeholder of section 6 was set and commits
were waiting anyway. 4.1.5 read everything that 5.0.0 had written to etcd.

This holds as long as you have not configured a 5.0 feature. If you have, remove
it first and check with `patronictl show-config`.

The order is the same as for the upgrade, with the same checks: pause, replicas
one by one, leader last, wait 35 s, checklist, resume. The command per node, with
the version you came from:

```bash
DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-downgrades \
  -o Dpkg::Options::=--force-confold patroni=4.1.5-3.pgdg13+1
```

Without `--allow-downgrades` apt refuses. If the repository no longer has the
version, use the file you saved in step 2.3, with `apt-get` and not `dpkg -i`, so
that dependencies are resolved:

```bash
apt-get install -y --allow-downgrades \
  -o Dpkg::Options::=--force-confold /var/cache/patroni-rollback/patroni_4.1.5*.deb
```

Then keep the next routine update from bringing 5.0.0 back:

```bash
apt-mark hold patroni        # later: apt-mark unhold patroni
```

Logical slots that 5.0.0 removed (step 2.4) do not come back.

**When to go back?** If one node has a problem, repair that node. If 5.0.0 does not
start there, put only that node back to the old version, still paused; this works on
the leader too ([section 8](#patroni-does-not-start-on-the-leader)), and the mixed
cluster keeps working. Take the whole cluster back only if 5.0.0 itself misbehaves
on several nodes, and only when all members are present.

## 8. When something goes wrong

**Stay paused, find out which PostgreSQL accepts writes, repair, resume last.**
While the cluster is paused, a running PostgreSQL does not need Patroni, so you have
time. The one exception is a primary whose host is dead: then nothing accepts writes,
and `resume` is part of the repair.

Start every case with these two questions:

```bash
pctl list                            # on a node with a working Patroni
sql 'select pg_is_in_recovery()'     # on every node: f = accepts writes, t = standby
```

Trust the second answer more than the first. `patronictl list` shows a dead member as
healthy for up to `ttl` seconds, then not at all, and while paused it can call a
writable old primary a `Replica`.

| What you find | Go to |
|---|---|
| One `f`, on the leader; a replica is missing | [Patroni does not start on a replica](#patroni-does-not-start-on-a-replica) |
| One `f`, on a node that is missing from the list | [Patroni does not start on the leader](#patroni-does-not-start-on-the-leader) |
| No `f`; the primary's host is dead | [The primary's host dies](#the-primarys-host-dies-while-the-cluster-is-paused) |
| Two `f`, whatever the list says | [Two primaries](#someone-resumed-too-early-and-there-are-two-primaries) |

### Patroni does not start on a replica

`apt-get` ends with an error (exit code 100), `systemctl status patroni` says
`failed`, and after 30 seconds the member is missing from `patronictl list`.
PostgreSQL on it keeps running and streaming.

1. `journalctl -u patroni -n 50` shows the reason. In our case it was a syntax
   error in the configuration file.
2. Fix it, then:

   ```bash
   systemctl reset-failed patroni && systemctl start patroni
   dpkg --configure -a        # finishes the installation, restarts Patroni once more
   ```

3. Do all checks of step 2 again.

### A replica stays away: can I resume without it?

Yes, if all of this is true. We rehearsed it with both replicas gone, one with its
host and one with Patroni and PostgreSQL stopped, and with one replica whose
PostgreSQL went on streaming without Patroni. After `resume` the leader kept its role,
its timeline and its running PostgreSQL. No acknowledged commit was lost in the first
case; in the second we did not count.

- [ ] On the leader, Patroni is active, `rest` shows a `dcs_last_seen` of the last 30
      seconds, it holds the leader key, and PostgreSQL is not in recovery:

  ```bash
  systemctl is-active patroni                                       # active
  curl -sS -o /dev/null -w '%{http_code}\n' --cacert /etc/patroni/tls/ca.crt \
    https://127.0.0.1:8008/leader                                   # 200
  sql 'select pg_is_in_recovery()'                                  # f
  ```

- [ ] Every other member that is still listed answers `t` to
      `pg_is_in_recovery()`. A writable one goes to
      [two primaries](#someone-resumed-too-early-and-there-are-two-primaries).
- [ ] For **each** missing member you know one of these for certain: its host is off
      and stays off, its PostgreSQL is stopped, or `pg_is_in_recovery()` on it says `t`.
      "It does not answer" is not enough.
- [ ] You accept that a missing replica cannot take over. With no replica left there
      is no failover at all.

```bash
pctl resume "$CLUSTER"
pctl list
```

The replication slot of a missing member can keep WAL on the leader, so watch the
disk until the member is back:

```bash
sql 'select slot_name, active, wal_status from pg_replication_slots'
```

### Patroni does not start on the leader

This one looks like an emergency and is not, as long as you stay calm. What you
see:

- For up to 30 seconds everything looks normal, and `patronictl list` still
  shows the leader as `running`. This is the stale entry in etcd.
- Then the leader disappears and only replicas are listed.
- Applications that are connected to PostgreSQL directly go on writing. No
  commit failed in the rehearsal.
- `/primary` answers on no node, so a load balancer will have no write target.

**What you must not do is `patronictl resume`.** It looks like the obvious way to
get a leader back, and the command succeeds. Within seconds a replica is promoted,
while the old primary keeps accepting writes because its Patroni is not there to
stop it. In the first rehearsal the clients went on writing to the old primary. When
its Patroni was repaired, `pg_rewind` turned it into a replica and discarded 294
acknowledged commits.

What to do:

1. Do not touch PostgreSQL. It is healthy.
2. Read `journalctl -u patroni -n 50` on the leader and fix the cause.
3. `systemctl reset-failed patroni && systemctl start patroni`. The journal says
   `PAUSE: acquired session lock as a leader`, and the leader is back in the
   list with the same timeline.
4. `dpkg --configure -a`, still paused.
5. The checklist of step 5, then `resume`.

**If 5.0.0 does not start there and you cannot find out why**, put this node back on
the version you saved in step 2.3, still paused:

```bash
DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-downgrades \
  -o Dpkg::Options::=--force-confold /var/cache/patroni-rollback/patroni_4.1.5*.deb
```

It also repairs the half-installed package, and `reset-failed` was not needed. In
the rehearsal the leader was back with the same timeline and without a restart of
PostgreSQL, the cluster was resumed with the replicas on 5.0.0 and the leader on
4.1.5, and of 1534 commits none failed or was lost. We simulated a fault that only
5.0.0 has. If the cause is your configuration or etcd, 4.1.5 will fail as well.

### The primary's host dies while the cluster is paused

Nothing accepts writes, and nothing will be promoted as long as the cluster is paused.
`pctl list` shows only replicas, in state `running` instead of `streaming`.

1. **Make sure that the old host is off and stays off**: power it off through its
   management interface or your hypervisor. If it is only cut off from you,
   PostgreSQL on it may still accept writes, and the next step creates a second
   primary.
2. Resume. This alone promotes a replica:

   ```bash
   pctl resume "$CLUSTER" --wait
   pctl list
   ```

   Warnings that the dead member cannot be resolved or is `not accessible` are
   expected. In the rehearsal one replica was behind the other. Patroni chose the
   more advanced one, 29 seconds after the death of the host, and no acknowledged
   commit was lost. Asynchronous replication does not promise that. Commits that no
   replica had received are missing now, but **they are still on the disk of the dead
   host**, so step 5 matters.
3. Check that there is one leader on a new timeline and that the other replicas
   stream from it. Then pause again, and upgrade the remaining nodes from step 2 on,
   the new leader last.
4. Resume again without the dead member, under the conditions of
   [the section above](#a-replica-stays-away-can-i-resume-without-it).
5. **Do not let the repaired host rejoin yet.** Its Patroni would rewind it and delete
   the commits that only it has. Boot it where it cannot reach etcd or the other
   members, for example with its network port disabled, and work on its console:

   ```bash
   systemctl stop patroni; systemctl mask patroni
   sql 'select pg_is_in_recovery()'          # must fail: PostgreSQL is not running
   ```

   In the rehearsal Patroni logged `waiting on etcd` and had not started PostgreSQL.
   If PostgreSQL does answer, something else started it (another systemd unit, for
   example): stop it with `pg_ctl stop -m fast` as in step 2 of the next section, and
   do not connect the network while it runs.

   Only then connect the network. Set the variables of step 2 of the
   [next section](#someone-resumed-too-early-and-there-are-two-primaries) without
   stopping anything, do its steps 3 to 5 to save the rows, and then its steps 6
   and 7 to let the host rejoin. Upgrade it afterwards like any other replica, in
   maintenance mode.

If you have a reason to stay paused, you can promote one replica by hand **instead of
step 2, never instead of step 1**: the old host must be off here too. You then choose
the candidate, so first compare how far each replica got and take the highest value:

```bash
sql 'select pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn()'    # on each replica
pctl failover "$CLUSTER" --candidate <member> --force
```

This worked too: the other replica followed the new leader, no acknowledged commit
was lost, and the new leader was upgraded while still paused.

### Someone resumed too early and there are two primaries

`pg_is_in_recovery()` is `f` on two nodes. **New primary** means the node that
`pctl list` shows as `Leader`, **old primary** the other one. The old primary may be
missing from the list, or, while the cluster is paused, be listed as `Replica` with a
working Patroni. The transactions that exist only there are lost when it rejoins, so
the work is to save them first. **Until the copy of step 3 exists, do not run `resume`
and do not start Patroni on the old primary.** Both can rewind it.

**1. Keep Patroni off on the old primary.**

```bash
systemctl stop patroni; systemctl mask patroni
```

Two commands on purpose. `systemctl mask --now` on a running service also stopped
PostgreSQL in our test, even in maintenance mode. The two commands left it running, both
with a working Patroni and with one that failed to start.

**2. Stop the old primary.** From here on there is one place to write. Clients that
were connected to it get errors, and must reconnect to the new primary. Set the paths
to your own `bin_dir` and `data_dir`:

```bash
PGBIN=/usr/lib/postgresql/18/bin
PGDATA=/var/lib/postgresql/18/patroni
COPY=/var/lib/postgresql/18/diverged          # must not exist yet

sudo -u postgres "$PGBIN/pg_ctl" -D "$PGDATA" stop -m fast
```

**3. Copy the data directory.** Check the free space first; the size includes a
separate WAL directory and all tablespaces. The copy is the only place where the lost
transactions survive, so keep it until everybody agrees that nothing is missing.

```bash
du -shL "$PGDATA"; df -h "$(dirname "$COPY")"
test ! -e "$COPY" && sudo -u postgres cp -aL "$PGDATA" "$COPY" && echo copied
find "$COPY" -type l                          # must print nothing
```

**Stop if `copied` does not appear, if `cp` prints an error, or if `find` prints a
line.** The `-L` matters: with plain `cp -a`, `pg_wal` and tablespaces that are
symbolic links still point to the original, and starting the copy changes it.

**4. Find out what only the old primary has.** First the timeline that it was on:

```bash
sudo -u postgres "$PGBIN/pg_controldata" "$COPY" | grep 'checkpoint.s TimeLineID'
```

On the **new** primary, the newest `.history` file in `pg_wal` names the points where
histories part (the file name is the new timeline in hexadecimal). Each line starts
with the timeline that ended there. Take the line with the old primary's timeline;
there are several lines if there were several promotions.

```console
$ cat /var/lib/postgresql/18/patroni/pg_wal/00000002.history
1    0/503DE68    no recovery target specified
```

Here the old timeline is `1` and the switch point is `0/503DE68`. Back on the old
primary, put your two values in and count what was written after that point:

```bash
OLD_TL=1
SWITCH=0/503DE68
sudo -u postgres "$PGBIN/pg_waldump" -p "$COPY/pg_wal" -t "$OLD_TL" -s "$SWITCH" |
  awk '/Transaction.*desc: COMMIT/ {c++}
       /desc: (INSERT|UPDATE|DELETE|HOT_UPDATE|MULTI_INSERT)/ && /rmgr: Heap/ {
         match($0, /rel [0-9\/]+/); rel = substr($0, RSTART, RLENGTH); n = 1
         kind = $0 ~ /desc: DELETE/ ? "delete" : $0 ~ /desc: (HOT_)?UPDATE/ ? "update" : "insert"
         if (match($0, /ntuples: [0-9]+/)) n = substr($0, RSTART + 9, RLENGTH - 9)
         r[rel " " kind] += n}
       END {print "commits after switch point:", c + 0; for (k in r) print k, r[k]}'
```

```text
pg_waldump: error: error in WAL record at 0/50471E8: invalid record length at 0/5047218: expected at least 24, got 0
commits after switch point: 66
rel 16386/16385/16397 delete 1
rel 1663/16385/16464 insert 2
rel 1663/16385/16436 insert 2
rel 1663/16385/16387 insert 54
rel 1663/16385/16436 update 4
rel 16386/16385/16397 insert 53
```

The first line is normal: `invalid record length ... got 0` is how `pg_waldump` reports
the end of the WAL. **Any other error, or a count of 0 when you know that there were
writes, means that this step failed**, for example because of a wrong timeline.

The three numbers of a line are tablespace, database and file. File numbers below
16384 belong to system tables. `select pg_relation_filenode('<table>')` on the new
primary, in the right database, gives the number of a table.

**Take this list as a hint, not as the full answer.** It does not show `TRUNCATE`,
changes to the schema, or sequences.

**5. Read the rows from the copy.** Start it alone: another port, read only, without
connection to the cluster, without archiving, and without background jobs.

```bash
install -d -o postgres -m 0700 /tmp/diverged-sock
sudo -u postgres "$PGBIN/pg_ctl" -D "$COPY" -l /tmp/diverged.log -w start -o "-p 5499 \
  -c listen_addresses='' -c unix_socket_directories=/tmp/diverged-sock \
  -c primary_conninfo='' -c default_transaction_read_only=on \
  -c archive_mode=off -c max_logical_replication_workers=0 -c max_worker_processes=0 \
  -c hba_file=$COPY/pg_hba.conf -c ident_file=$COPY/pg_ident.conf"
```

`listen_addresses=''` only keeps others from connecting to the copy. The copy itself
could still reach out: subscriptions would go on consuming from their publisher, and a
scheduler such as `pg_cron` would run its jobs a second time.
`max_logical_replication_workers=0` and `max_worker_processes=0` prevent that. In the
rehearsal `pg_cron` was loaded, and the copy started without its scheduler: the log
said `too many background workers`. If the old primary had crashed, `pg_ctl` also
prints `another server might be running; trying to start server anyway`, and the copy
runs crash recovery first.

Now compare **every table that clients write to**, not only those of step 4. The new
primary is asked over the network, so its `pg_hba.conf` must allow it, and the
password goes into `~postgres/.pgpass` (mode 0600, line
`<new-primary>:5432:<database>:postgres:<password>`; remove it afterwards):

```bash
DB=<database>
NEW=<new-primary>
only_old() {      # only_old '<table>' '<columns>'
  local d q="copy (select $2 from $1) to stdout"
  d=$(mktemp -d) &&
  sudo -u postgres psql -h /tmp/diverged-sock -p 5499 -d "$DB" -XqAtc "$q" > "$d/old.raw" &&
  sudo -u postgres psql -w -h "$NEW" -d "$DB" -XqAtc "$q" > "$d/new.raw" &&
  sort "$d/old.raw" > "$d/old" && sort "$d/new.raw" > "$d/new" &&
  comm -23 "$d/old" "$d/new" > "$d/only-old" && wc -l "$d/only-old"
}
sudo -u postgres psql -h /tmp/diverged-sock -p 5499 -d "$DB" -XAtc \
  "select schemaname, relname from pg_stat_user_tables order by 1, 2"     # the tables
only_old '<table>' '*'
```

It prints the number of rows and the file that holds them. If it prints an error and
no number, the comparison did not happen. Do it for every database that has data.

We ran it three times, with rows from `INSERT` and `COPY`, a tablespace, a separate WAL
directory and password authentication. It found every commit that clients had been told
was safe and that the new primary did not have: 54, 539 and 691 in the table under
load, and 53, 53 and 54 in a second table. The original directories were unchanged
after the copy had run.

The comparison finds inserted rows and the new version of updated ones. A row
that was changed on the new primary since then shows up as well. **It does not find
deletes or a `TRUNCATE`**; the `delete` lines of step 4 are a hint for the first.
Which rows go back into the new primary is a decision for the owner of the data, not
for this page. Then stop the copy:

```bash
sudo -u postgres "$PGBIN/pg_ctl" -D "$COPY" stop -m fast
```

**6. Let the old primary rejoin.** On the new primary, look whether the cluster is
paused. While it is, the stopped node stays stopped. If `pctl list` says
`Maintenance mode: on`, run `resume` now: the old primary is stopped and masked, so it
is safe as soon as the
[conditions for a missing member](#a-replica-stays-away-can-i-resume-without-it) are
true.

Then, on the old primary, repair the cause and go in this order:

```bash
dpkg --configure -a                  # while still masked: this must not start Patroni
dpkg -l patroni                      # ii
systemctl unmask patroni
systemctl reset-failed patroni; systemctl start patroni
```

The order matters. When we started Patroni first, `dpkg --configure -a` restarted it
and killed the `pg_rewind` that was running. The node recovered from that, but do not
count on it.

**7. Check.** Within 20 to 40 seconds in the rehearsal (longer with more data)
`pctl list` shows the node as `Replica`, `streaming`, on the new timeline, and
`pg_is_in_recovery()` is `f` on one node only. Remove the copy only when the rows are
settled.

### What we did not rehearse

- Two primaries or a dead primary **with synchronous replication**, strict or not.
- Real fencing. Our dead host was a killed container, and we isolated it by taking its
  network away before it started.
- The leader's host rebooting while paused and coming back within the `ttl`.
- A large database: ours had about 110 MB. Copying and comparing take longer with more
  data, and the old primary's WAL from the switch point on must still be there.
- Putting the saved rows back into the new primary, and restoring deletes, `TRUNCATE`
  and schema changes.
- Subscriptions on the old primary. The option that stops them on the copy was set, but
  there was none.

### etcd goes away during the upgrade

A running Patroni logs `PAUSE: DCS is not accessible` and leaves PostgreSQL
alone. In an outage of 140 seconds no write failed.

Do not upgrade a node while etcd is down: the new Patroni waits for etcd, the
service start times out, and the package stays half configured. If it has
happened, repair etcd. The services then started by themselves in the rehearsal.
Finish the packages with `dpkg --configure -a` on the affected nodes (we ran this
after a configuration error, not after an etcd outage), and continue where you
stopped.

`patronictl` does not return on a node that cannot reach etcd. Interrupt it and
use another node, or put `timeout 30` in front of it.

### Your SSH session or your script was interrupted

The cluster is still paused, which is the safe state. Find out how far you got:

```bash
pctl list                           # Maintenance mode: on ?
pctl version "$CLUSTER"             # which members already run 5.0.0
pgrep -a 'apt-get|dpkg'             # on the node you were on: still installing?
dpkg -l patroni                     # on each node: ii is good, anything else is unfinished
systemctl is-active patroni         # on each node
```

**Finish the node you were on first.** Wait for a running `apt-get`. If the
package state is not `ii`, run `dpkg --configure -a`. Then do all checks of step 2
on this node again, and only then go to the next one.

### The package is new, but the old version still runs

`dpkg-query` says 5.0.0 while `GET /patroni` says 4.1.5. This happens where a
`policy-rc.d` file forbids packages to restart services. While paused, run
`systemctl restart patroni` on that node.

### The leader demotes itself right after `resume`

Look for `Demoting self because watchdog could not be activated` in the journal.
The device `/dev/watchdog` is missing, not writable for the `postgres` user, or
does not accept a safe timeout. As long as this is true on every node, no node
becomes primary.

Repair the device or its permissions. If you cannot do that quickly, set
`watchdog.mode` to `automatic` in the local configuration on every node and run
`systemctl reload patroni`. You then run without the protection that `required`
promises, so put it back later. This section comes from the source; the lab's
device worked, and we did not test the way out.

## 9. Without maintenance mode

It works, but each restart of Patroni then also restarts PostgreSQL. Use it only
if your rules forbid a phase without automatic failover.

1. Upgrade the replicas one by one. Each PostgreSQL restarts; wait for
   `streaming` before the next one.
2. `patronictl switchover` to an upgraded replica.
3. Upgrade the former leader, which is now a replica.

With synchronous replication, restarting the only synchronous standby makes
commits wait until it or another one is back. We tested this way with
asynchronous replication only.

| Way | Longest write interruption (rehearsal) | Failed commits | PostgreSQL restarts |
|---|---|---|---|
| Paused, leader last | 0.8 s (0.4 s when idle) | 0 | none |
| Not paused, with a switchover | 3.3 s | 1 | every node |
| Not paused, leader upgraded directly | 4.4 s | 1 | every node, with a failover |

## 10. What is new for monitoring

`/metrics` stays in the Prometheus format, and no metric of 4.1.5 was renamed or
removed. There is no OpenTelemetry export in Patroni 5. Four metrics are new:

| Metric | Use |
|---|---|
| `patroni_restapi_certificate_expiry` | Unix time at which the REST API certificate expires. Worth an alert |
| `patroni_failsafe_mode_enabled` | Whether failsafe mode is configured. `patroni_failsafe_mode_is_active`, which says whether it is in use now, existed before |
| `patroni_failsafe_member` | Whether this node belongs to the failsafe members |
| `patroni_failover_priority` | The failover priority of the node |

`/replica`, `/read-only`, `/sync`, `/async` and `/quorum` accept a new parameter
`replication_state`, with which a load balancer can ask for streaming replicas
only.

## 11. The upgrade on one page

For the day itself, when you have read the rest:

- [ ] Helpers `pctl`, `sql` and `rest` work on every node; `tmux` is running
- [ ] All members listed, one leader, all others streaming, not paused
- [ ] Leader, timeline and PostgreSQL start times written down
- [ ] 5.0.0 offered by apt on every node; every configuration file validated
- [ ] Old package, `/etc/patroni` and `show-config` saved on the nodes
- [ ] No unsynced failover slots on the standbys that anyone needs
- [ ] Watchdog device writable, if `required`
- [ ] Load balancer tolerates 10 s without an answer from the REST API
- [ ] `pctl pause "$CLUSTER" --wait`, and the list says `Maintenance mode: on`
- [ ] Each replica: install, version 5.0.0, start time unchanged, streaming
- [ ] Leader: install, version 5.0.0, start time unchanged, same leader, same
      timeline
- [ ] 35 s waited, longer if `ttl` is larger
- [ ] All members listed, one leader `running`, all others `streaming`
- [ ] `pg_is_in_recovery()` asked on **every** node: `f` on the leader, `t` on all
      others. Never resume otherwise, and never while the leader's Patroni is down
- [ ] On **every** node: Patroni `active`, version 5.0.0, `dcs_last_seen` of the
      last 30 seconds
- [ ] `pctl resume "$CLUSTER" --wait`, and the maintenance line is gone
- [ ] Journal read, watchdog open on the leader
- [ ] A switchover on the same day

In the lab, `lab/pgha/scripts/provision.sh` runs the pause, the upgrade of each
node, the checks before the resume and the resume. After any failure it leaves
the cluster paused. It does not do the preparation of section 2.
