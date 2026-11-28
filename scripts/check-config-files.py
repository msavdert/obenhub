#!/usr/bin/env python3
"""Check that each lab's config_hash reads the same rule files on both sides.

lib-core.sh compares a hash of the repository files in CONFIG_FILES (each lab's
scenarios/lib.sh) with a hash of what the vmalert container prints for
VMALERT_LOADED_CAT, and the same for LOG_CONFIG_FILES and the vmalert-logs
container (VMALERT_LOGS_LOADED_CAT). A rule file added to one list and not the
other makes every scenario of the lab fail its pre-flight, and no unit test
sees it. This maps every rule file of each list to its path inside its
container through the rendered Compose bind mounts (a file, or a directory
that holds it) and compares that ordered list with the expanded cat command.
Every log-rules.yml of a mounted pack directory must be in LOG_CONFIG_FILES.
Needs docker (compose config only, nothing is started).
"""

import fnmatch
import json
import os
import subprocess
import sys
import tempfile

LABS = {
    "slice1": "lab/slice1/compose.yaml",
    "stage3": "lab/stage3/compose.yaml",
    "pgha": "lab/pgha/mon/compose.yaml",
    "k8s": "lab/k8s/mon/compose.yaml",
    "oracle": "lab/oracle/mon/compose.yaml",
}
DEFAULT_CAT = "cat /etc/vmalert/inventory.yml /etc/vmalert/pack/*.yml"
DEFAULT_LOGS_CAT = "cat /etc/vmalert/logs/*/log-rules.yml"
ENV = [
    "APP_PASSWORD=dummy",
    "GRAFANA_ADMIN_PASSWORD=dummy",
    "LOGICAL_PASSWORD=dummy",
    "OTEL_MONITOR_PASSWORD=dummy",
    "POSTGRES_PASSWORD=dummy",
    "REPLICATOR_PASSWORD=dummy",
    "GATEWAY_IP=10.0.0.2",
    "GATEWAY_PORT=4317",
    "GATEWAY_UID=1000",
    "GATEWAY_GID=1000",
]


def lib_values(lab):
    """CONFIG_FILES, VMALERT_LOADED_CAT, LOG_CONFIG_FILES, VMALERT_LOGS_LOADED_CAT of a lab (paths absolute, in order)."""
    lib = f"lab/{lab}/scenarios/lib.sh"
    script = (
        'LAB_DIR="$PWD/lab/$1"; VMALERT_LOADED_CAT=""; VMALERT_LOGS_LOADED_CAT=""; LOG_CONFIG_FILES=(); '
        'eval "$(grep -E \'^(CONFIG_FILES|VMALERT_LOADED_CAT|LOG_CONFIG_FILES|VMALERT_LOGS_LOADED_CAT)=\' "$2")"; '
        'printf "%s\\n" "${VMALERT_LOADED_CAT:-}" "${VMALERT_LOGS_LOADED_CAT:-}" "${#CONFIG_FILES[@]}"; '
        'for f in "${CONFIG_FILES[@]}" "${LOG_CONFIG_FILES[@]}"; do realpath -m "$f"; done'
    )
    out = subprocess.run(
        ["bash", "-c", script, "_", lab, lib],
        capture_output=True,
        text=True,
        check=True,
        env={**os.environ, "LC_ALL": "C"},
    ).stdout.splitlines()
    n = int(out[2])
    files = out[3:]
    return files[:n], out[0] or DEFAULT_CAT, files[n:], out[1] or DEFAULT_LOGS_CAT


def service_binds(config, service):
    """Bind mounts of a service: (absolute source, target); None when the service does not exist."""
    svc = config["services"].get(service)
    if svc is None:
        return None
    return [(os.path.realpath(v["source"]), v["target"]) for v in svc.get("volumes", []) if v.get("type") == "bind"]


def compose_config(compose, envfile):
    out = subprocess.run(
        ["docker", "compose", "--env-file", envfile, "-f", compose, "config", "--format", "json"],
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    return json.loads(out)


def container_path(path, binds):
    for src, dst in binds:
        if path == src:
            return dst
        if path.startswith(src + os.sep):
            return dst + path[len(src) :]
    return None


def compare(files, cat, binds, service):
    """Problems of one container: every file mounted, the cat command reads exactly them in order."""
    mapped, problems = [], []
    for f in files:
        c = container_path(f, binds)
        if c is None:
            problems.append(f"{os.path.relpath(f)} is in the list but not mounted into {service}")
        else:
            mapped.append(c)
    words = cat.split()
    if not words or words[0] != "cat":
        problems.append(f"the cat command for {service} is not a plain cat: {cat}")
        words = ["cat"]
    expanded = []
    for pattern in words[1:]:
        expanded += sorted(p for p in mapped if fnmatch.fnmatchcase(p, pattern))
    if not problems and expanded != mapped:
        problems.append(f"{service}: the list maps to {mapped}, the cat command reads {expanded}")
    return mapped, problems


def main():
    failed = False
    with tempfile.NamedTemporaryFile("w", suffix=".env") as env:
        env.write("\n".join(ENV) + "\n")
        env.flush()
        for lab, compose in LABS.items():
            files, cat, log_files, log_cat = lib_values(lab)
            config = compose_config(compose, env.name)
            rules = [f for f in files if not f.endswith("alertmanager.yml")]
            mapped, problems = compare(rules, cat, service_binds(config, "vmalert") or [], "vmalert")
            log_binds = service_binds(config, "vmalert-logs")
            log_mapped = []
            if log_binds is None:
                if log_files:
                    problems.append("LOG_CONFIG_FILES is set but the lab has no vmalert-logs service")
            else:
                log_mapped, more = compare(log_files, log_cat, log_binds, "vmalert-logs")
                problems += more
                # a mounted pack directory whose log-rules.yml vmalert-logs reads must be hashed too
                for src, _ in log_binds:
                    f = os.path.join(src, "log-rules.yml")
                    if os.path.isdir(src) and os.path.exists(f) and f not in log_files:
                        problems.append(
                            f"{os.path.relpath(f)} is mounted into vmalert-logs but not in LOG_CONFIG_FILES"
                        )
            if problems:
                failed = True
                for p in problems:
                    print(f"FAIL {lab}: {p}")
            else:
                print(
                    f"ok   {lab}: {len(mapped)} rule files and {len(log_mapped)} log rule files, same order on both sides"
                )
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
