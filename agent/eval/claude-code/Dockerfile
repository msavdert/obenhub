# Claude Code for the runner `claude-code` (agent/eval/runners/claude-code): the release binary, checked against
# the checksum of https://downloads.claude.ai/claude-code-releases/2.1.356/manifest.json (read 2026-12-22).
# Claude Code is proprietary software of Anthropic: an optional runner (ADR 0012, decision 6), downloaded when a
# person builds this image, never shipped by obenhub.
FROM debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979
ADD --chmod=0755 --checksum=sha256:556830751c7013615cc6a1effdffc6fa8b6f7e851ac618426c58cc319fff68bc \
  https://downloads.claude.ai/claude-code-releases/2.1.356/linux-x64/claude /usr/local/bin/claude
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates && rm -rf /var/lib/apt/lists/*
USER 65534:65534
ENTRYPOINT ["claude"]
