# shellcheck shell=bash disable=SC2034
# Image used by every rule-test task of mise.toml (scripts/vmalert-unittest.sh
# sources this file). Renovate reads the '# renovate:' comment and moves tag
# and digest together (renovate.json, customManagers: tag@digest in lab and
# pack shell scripts). The digest is the multi-arch index digest, read from the registry
# with `docker buildx imagetools inspect victoriametrics/vmalert-tool:v1.155.0`
# on 2026-11-12.
# renovate: datasource=docker
VMALERT_TOOL_IMAGE=victoriametrics/vmalert-tool:v1.159.0@sha256:22580bb624e72c479cacf7b7bb69d416b1ee856c2a0b7e8016cd2d63168e25cf
