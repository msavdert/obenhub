#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Run the tests of one unittest file in several processes, and fail when not every test ran.

usage: unittest-shards.py [-j N] FILE [CLASS[.METHOD] ...]

The tests are dealt to the processes in turn, so each must be free of what the other processes
do (ports, files); N is the number of cores, at most 4, without -j. The output of a process is
printed when it ends; one that runs longer than --timeout is killed, and the last line of its
output names the test that hung.
"""

import argparse
import importlib.util
import os
import re
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path


def test_ids(suite):
    for item in suite:
        if isinstance(item, unittest.TestSuite):
            yield from test_ids(item)
        else:
            yield f"{type(item).__name__}.{item._testMethodName}"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("-j", type=int, default=min(4, os.cpu_count() or 1))
    parser.add_argument("--timeout", type=float, default=900, help="seconds for each process")
    parser.add_argument("file", type=Path)
    parser.add_argument("names", nargs="*")
    args = parser.parse_args()

    spec = importlib.util.spec_from_file_location("shard_target", args.file)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    loader = unittest.TestLoader()
    suite = loader.loadTestsFromNames(args.names, module) if args.names else loader.loadTestsFromModule(module)
    ids = list(test_ids(suite))
    if loader.errors or not ids:
        sys.exit("\n".join(loader.errors) or f"{args.file}: no tests")

    shards = [ids[i :: args.j] for i in range(min(max(args.j, 1), len(ids)))]
    running = []
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    try:
        return run(args, shards, running, len(ids))
    finally:
        for process, _ in running:
            if process.poll() is None:
                process.kill()


def run(args, shards, running, expected):
    deadline = time.monotonic() + args.timeout
    for shard in shards:
        # a file, not a pipe: a process whose pipe is not read yet would stop
        out = tempfile.TemporaryFile("w+", encoding="utf-8", errors="replace")
        command = [sys.executable, "-I", str(args.file), "-v", *shard]
        running.append((subprocess.Popen(command, stdout=out, stderr=subprocess.STDOUT), out))

    ran, failed = 0, 0
    for number, (process, out) in enumerate(running, 1):
        try:
            code = process.wait(max(0, deadline - time.monotonic()))
        except subprocess.TimeoutExpired:
            process.kill()
            code = f"{process.wait()} (killed after {args.timeout:g} s)"
        out.seek(0)
        text = out.read()
        out.close()
        print(f"--- process {number} of {len(running)}, exit {code}\n{text}", end="", flush=True)
        counts = re.findall(r"^Ran (\d+) tests? in ", text, re.MULTILINE)
        ran += int(counts[-1]) if counts else 0
        failed += code != 0

    print(f"{args.file}: ran {ran} of {expected} tests in {len(running)} processes, {failed} processes failed")
    return 1 if failed or ran != expected else 0


if __name__ == "__main__":
    sys.exit(main())
