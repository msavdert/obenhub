#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""One diagnosis event file per notification with new alerts, without a model (roadmap, section 7).

watch.py --lab slice1 --dir DIR [--delay SECONDS]

Alertmanager's webhook stores every notification in VictoriaLogs (lab/mon/alertmanager.yml). This program reads the
firing ones of the last 24 hours every 15 seconds and builds an event (build.py) for the alerts it has not seen, DELAY
seconds after the notification, when the logs and metrics around it have arrived. An alert is one fingerprint and
startsAt, so repeats make no file; new alerts of one notification share an event, as they share one group.
DIR/events/<time>-<alert>-<id>.json is the event, DIR/deliveries.jsonl has one line per event. A build that fails is
tried again for about two and a half hours, then its line has the error and no file. The line names the builder: the git
blob of each of its files (`git log --find-object=<blob>` finds the commit). Notifications before the first start
(DIR/since) are left out; those stored while the program was down are read later, up to 24 hours. While VictoriaLogs is
down nothing is stored: an alert that fires and resolves in that time has no event.
Endpoints: VM, VL, VMALERT, VMALERT_LOGS, as in build.py. Standard library only.
"""

import argparse
import datetime as dt
import hashlib
import json
import os
import re
import signal
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))  # -I leaves the script's directory out
import build  # noqa: E402

POLL = 15
BUILDER = {  # read once, with the import: a file replaced later is not what runs
    path.name: hashlib.sha1(b"blob %d\0" % len(data) + data, usedforsecurity=False).hexdigest()
    for path in (Path(m.__file__) for m in (build, build.sqlmask, build.packalerts))
    for data in [path.read_bytes()]
}
ATTEMPTS = 20  # the n-th failure waits n minutes, at most 10
# no incidents: the heartbeat, and the synthetic alert of the scenario harness
QUERY = (
    '{{status="firing"}} _time:[{}, {}] commonLabels.alertname:* -commonLabels.alertname:=Watchdog '
    "-commonLabels.alertname:=ObenhubSinkProbe | fields _time, alerts"
)


def say(text):
    print(f"watch.py: {text}", file=sys.stderr, flush=True)


def write_atomic(path, text):
    tmp = path.with_name(path.name + ".tmp")
    with tmp.open("w", encoding="utf-8") as f:
        f.write(text)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


class Watch:
    def __init__(self, ep, lab, root, delay=60, clock=lambda: dt.datetime.now(dt.UTC)):
        self.ep, self.lab, self.root, self.delay, self.clock = ep, lab, root, delay, clock
        self.log = root / "deliveries.jsonl"
        self.failures = {}  # {id: (count, not before)}
        (root / "events").mkdir(parents=True, exist_ok=True)
        since = root / "since"
        if not since.exists():
            write_atomic(since, clock().isoformat() + "\n")
        self.since = dt.datetime.fromisoformat(since.read_text(encoding="utf-8").strip())
        self.seen = set()
        if self.log.exists():
            text = self.log.read_text(encoding="utf-8")
            good = []
            for line in text.splitlines():
                try:
                    self.seen.update(json.loads(line)["alerts"])
                    good.append(line + "\n")
                except (ValueError, KeyError, TypeError):
                    # cut by a crash or a full disk; its events are built again under the same names
                    say(f"unreadable line left out of {self.log.name}: {line[:200]}")
            if "".join(good) != text:
                write_atomic(self.log, "".join(good))

    def new_groups(self, now):
        """(id, time, alertname, instance, cluster, keys) of each notification with alerts that have no line yet,
        oldest first."""
        lo = max(self.since, now - dt.timedelta(hours=24))
        rows = self.ep.vl_rows(QUERY.format(build.fmt_time(lo), build.fmt_time(build.ceil_second(now))))
        taken = set()
        for row in sorted(rows, key=lambda r: r["_time"]):
            by_target = {}  # one alertname, cluster and instance per notification with the group_by of the labs
            try:
                at = build.parse_time(row["_time"])
                for a in json.loads(row["alerts"]):
                    key = f"{a['fingerprint']} {a['startsAt']}"
                    if a["status"] == "firing" and at >= self.since and key not in self.seen and key not in taken:
                        labels = a["labels"]
                        target = (labels["alertname"], labels.get("service_instance_id", ""))
                        target += (labels.get("obenhub_cluster_name", ""),)
                        by_target.setdefault(target, []).append(key)
                        taken.add(key)
            except (ValueError, KeyError, TypeError) as e:  # the other notifications still count
                say(f"unreadable notification at {row['_time']}: {type(e).__name__}: {e}")
                continue
            for (name, instance, cluster), keys in by_target.items():
                ident = hashlib.sha256("\n".join(sorted(keys)).encode()).hexdigest()[:12]
                yield ident, at, name, instance, cluster, sorted(keys)

    def deliver(self, ident, at, name, instance, cluster, keys):
        t0, event, error = time.monotonic(), None, None
        build.underscored_names.cache_clear()  # the rule files can have changed since the last event
        try:
            event = build.build_event(self.ep, self.lab, name, instance, at, self.clock(), cluster=cluster)
        except Exception as e:  # noqa: BLE001  the next alert must still get its event
            error = f"{type(e).__name__}: {e}"[:500]
            count = self.failures.get(ident, (0, None))[0] + 1
            say(f"{name} {cluster} {instance}: attempt {count}: {error}")
            if count < ATTEMPTS:
                self.failures[ident] = (count, self.clock() + dt.timedelta(minutes=min(count, 10)))
                return
        self.failures.pop(ident, None)
        line = {"alertname": name, "instance": instance, "cluster": cluster}
        line |= {"notified_at": at.isoformat(), "alerts": keys}
        line |= {"file": None, "bytes": 0, "build_seconds": round(time.monotonic() - t0, 1), "error": error}
        line["builder"] = BUILDER
        if event is not None:
            file = f"events/{at:%Y%m%dT%H%M%SZ}-{re.sub(r'[^A-Za-z0-9_]', '_', name)[:80]}-{ident}.json"
            text = json.dumps(event, indent=2) + "\n"
            write_atomic(self.root / file, text)
            line |= {"file": file, "bytes": len(text.encode())}
        old = self.log.read_text(encoding="utf-8") if self.log.exists() else ""
        write_atomic(self.log, old + json.dumps(line) + "\n")  # whole or not at all, also on a full disk
        self.seen.update(keys)
        say(f"{name} {cluster} {instance}: {line['file'] or 'given up'}")

    def poll(self):
        now = self.clock()
        for ident, at, name, instance, cluster, keys in list(self.new_groups(now)):
            wait_until = self.failures.get(ident, (0, at + dt.timedelta(seconds=self.delay)))[1]
            if now >= wait_until:
                self.deliver(ident, at, name, instance, cluster, keys)
            self.alive()

    def alive(self):
        (self.root / "alive").touch()  # the container's health check reads its age


def stop(*_):
    raise SystemExit(0)


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("--lab", required=True)
    p.add_argument("--dir", required=True, type=Path)
    p.add_argument("--delay", type=float, default=60)
    args = p.parse_args(argv)
    signal.signal(signal.SIGTERM, stop)  # PID 1 of a container ignores it otherwise
    watch = Watch(build.Endpoints(), args.lab, args.dir, args.delay)
    say(f"notifications since {watch.since.isoformat()}, {len(watch.seen)} alerts seen")
    while True:
        try:
            watch.poll()
        except (build.BuildError, OSError, ValueError, KeyError, TypeError) as e:
            say(f"poll failed: {type(e).__name__}: {e}")
        watch.alive()
        time.sleep(POLL)


if __name__ == "__main__":
    main()
