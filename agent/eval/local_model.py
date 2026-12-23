#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""An open-weight model answers from recorded diagnosis events, without a hosted API.

usage: local_model.py PROMPTS.jsonl

Runs on a rented GPU machine (Colab T4, 15 GB): downloads llama.cpp and one GGUF model, both pinned by
version and sha256, starts llama-server on 127.0.0.1 and asks it each prompt once. Model and caller are in the
same runtime and nothing is served outside it. PROMPTS.jsonl has one {"id", "prompt"} per line, the prompt being
what the event arm of run.sh sent (`prompt-event.txt`). Writes answers.jsonl next to itself, one line per prompt
with the answer, the token counts and the time; the downloads (8 GB) land there too, so run a copy in an empty
directory, not this checkout. Exit 1 if a prompt got no complete answer.
"""

import concurrent.futures
import hashlib
import http.client
import json
import pathlib
import socket
import subprocess
import sys
import tarfile
import time
import urllib.error
import urllib.request

LLAMA = "b13642"
LLAMA_URL = f"https://github.com/ggml-org/llama.cpp/releases/download/{LLAMA}"
MODEL_REPO = "unsloth/Qwen3.5-9B-GGUF"  # Apache-2.0 as tagged on Hugging Face, read 2026-12-23
MODEL_REV = "3885219b6810b007914f3a7950a8d1b469d598a5"
MODEL_FILE = "Qwen3.5-9B-Q6_K.gguf"
FILES = {
    f"llama-{LLAMA}-bin-ubuntu-cuda-12.8-x64.tar.gz": (
        LLAMA_URL,
        "2ade6d789400b144faccb10ebfdaf339ca1cc4c6a0e1366244377680ee0c3ec2",
    ),
    f"cudart-llama-{LLAMA}-bin-ubuntu-cuda-12.8-x64.tar.gz": (
        LLAMA_URL,
        "54fdc5128cff21c46949e8ce32947241d6024af218bf612b7c17e48149657f8c",
    ),
    MODEL_FILE: (
        f"https://huggingface.co/{MODEL_REPO}/resolve/{MODEL_REV}",
        "91898433cf5ce0a8f45516a4cc3e9343b6e01d052d01f684309098c66a326c59",
    ),
}
CONTEXT = 49152
MAX_TOKENS = 10000
REQUEST_LIMIT = 900  # seconds; 10000 tokens took about 600 s on a T4
HERE = pathlib.Path(__file__).resolve().parent


def fetch(name):
    base, want = FILES[name]
    path = HERE / name
    subprocess.run(["curl", "-fsSL", "--retry", "3", "-o", str(path), f"{base}/{name}"], check=True)
    with open(path, "rb") as f:
        got = hashlib.file_digest(f, "sha256").hexdigest()
    if got != want:
        sys.exit(f"{name}: sha256 {got}, expected {want}")
    if name.endswith(".tar.gz"):
        with tarfile.open(path) as t:
            t.extractall(HERE / "llama", filter="data")
    print(f"fetched {name}", flush=True)


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


PORT = free_port()  # a fixed one could be answered by another process


def call(path, body=None, timeout=REQUEST_LIMIT):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(
        f"http://127.0.0.1:{PORT}{path}", data=data, headers={"Content-Type": "application/json"}
    )
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.load(r)


def wait_ready(server, limit=300):
    end = time.monotonic() + limit
    while time.monotonic() < end:
        if server.poll() is not None:
            sys.exit(f"llama-server ended with {server.returncode}, see server.log")
        try:
            call("/health", timeout=5)
            return
        except (urllib.error.URLError, OSError):
            time.sleep(1)
    sys.exit("llama-server was not ready in time, see server.log")


def ask(item):
    row = {"id": item["id"], "model": MODEL_FILE, "model_revision": MODEL_REV, "llama_cpp": LLAMA}
    start = time.monotonic()
    try:
        r = call(
            "/v1/chat/completions",
            {
                "messages": [{"role": "user", "content": item["prompt"]}],
                "temperature": 0,
                "max_tokens": MAX_TOKENS,
            },
        )
    except urllib.error.HTTPError as e:
        return row | {"error": f"HTTP {e.code}: {e.read().decode(errors='replace')[:500]}"}
    except (OSError, http.client.HTTPException, ValueError) as e:  # connection lost, timeout, not JSON
        return row | {"error": f"{type(e).__name__}: {e}", "wall_s": round(time.monotonic() - start, 1)}
    try:
        choice = r["choices"][0]
        return row | {
            "wall_s": round(time.monotonic() - start, 1),
            "tokens_in": r["usage"]["prompt_tokens"],
            "tokens_out": r["usage"]["completion_tokens"],
            "finish": choice["finish_reason"],
            "answer": choice["message"].get("content") or "",
        }
    except (KeyError, IndexError, TypeError) as e:
        return row | {"error": f"unexpected reply, {type(e).__name__}: {e}"}


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    prompts_path = pathlib.Path(sys.argv[1])
    if not prompts_path.exists():
        prompts_path = HERE / sys.argv[1]
    prompts = [json.loads(line) for line in prompts_path.read_text().splitlines() if line]
    if not prompts:
        sys.exit("no prompts")
    t0 = time.monotonic()
    with concurrent.futures.ThreadPoolExecutor(len(FILES)) as pool:
        list(pool.map(fetch, FILES))
    print(f"downloads: {time.monotonic() - t0:.0f} s", flush=True)
    binary = next((HERE / "llama").rglob("llama-server"))
    libs = sorted({str(p.parent) for p in (HERE / "llama").rglob("*.so*")})
    env = {"LD_LIBRARY_PATH": ":".join([*libs, "/usr/lib64-nvidia"]), "PATH": "/usr/bin:/bin"}
    cmd = [str(binary), "-m", str(HERE / MODEL_FILE), "--host", "127.0.0.1", "--port", str(PORT)]
    cmd += ["-ngl", "99", "-c", str(CONTEXT), "-np", "1", "--jinja"]
    bad = 0
    with open(HERE / "server.log", "w") as log, open(HERE / "answers.jsonl", "w") as out:
        t0 = time.monotonic()
        server = subprocess.Popen(cmd, stdout=log, stderr=subprocess.STDOUT, env=env)
        try:
            wait_ready(server)
            print(f"model loaded: {time.monotonic() - t0:.0f} s", flush=True)
            subprocess.run(["nvidia-smi", "--query-gpu=name,memory.used,memory.total", "--format=csv,noheader"])
            for item in prompts:
                row = ask(item)
                bad += row.get("finish") != "stop" or not row["answer"].strip()
                out.write(json.dumps(row) + "\n")
                out.flush()
                print({k: v for k, v in row.items() if k != "answer"}, flush=True)
        finally:
            server.terminate()
            try:
                server.wait(30)
            except subprocess.TimeoutExpired:
                server.kill()
                server.wait()
    print(f"{len(prompts) - bad} of {len(prompts)} prompts answered", flush=True)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
