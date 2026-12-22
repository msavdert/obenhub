# shellcheck shell=bash disable=SC2034
# Image used by every rule-test task of mise.toml (scripts/vmalert-unittest.sh
# sources this file). Renovate reads the '# renovate:' comment and moves tag
# and digest together (renovate.json, customManagers: tag@digest in lab and
# pack shell scripts). The digest is the multi-arch index digest, read from the registry
# with `docker buildx imagetools inspect victoriametrics/vmalert-tool:v1.155.0`
# on 2026-11-12.
# renovate: datasource=docker
VMALERT_TOOL_IMAGE=victoriametrics/vmalert-tool:v1.158.0@sha256:5568d0149e16a788ae007045cec145011f4ddcc885c3021b6561c006dafc40dc
