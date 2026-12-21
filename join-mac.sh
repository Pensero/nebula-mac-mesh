#!/usr/bin/env bash
set -euo pipefail

NODE_NAME="${NODE_NAME:-mac1}"
BUNDLE_DIR="${BUNDLE_DIR:-$HOME/nebula-mesh/${NODE_NAME}}"

if ! command -v nebula >/dev/null 2>&1; then
  if command -v brew >/dev/null 2>&1; then
    brew install nebula
  else
    echo "Missing required command: nebula" >&2
    exit 1
  fi
fi

for f in config.yml ca.crt host.crt host.key; do
  if [ ! -f "${BUNDLE_DIR}/${f}" ]; then
    echo "Missing ${BUNDLE_DIR}/${f}" >&2
    exit 1
  fi
done

cd "$BUNDLE_DIR"
exec sudo nebula -config ./config.yml </dev/tty
