#!/usr/bin/env bash
set -euo pipefail

NODE_NAME="${NODE_NAME:-mac1}"
BUNDLE_DIR="${BUNDLE_DIR:-$HOME/nebula-mesh/${NODE_NAME}}"

echo "Planned actions:"
echo "  1. Install nebula via Homebrew if missing"
echo "  2. Verify cert bundle in ${BUNDLE_DIR}"
echo "  3. Start 'sudo nebula -config ./config.yml' from ${BUNDLE_DIR}"
echo ""
printf "Type 'yes' to proceed: " > /dev/tty
read -r CONFIRM < /dev/tty
if [ "$CONFIRM" != "yes" ]; then
  echo "Aborted. No changes were made."
  exit 1
fi

echo "[1/3] Checking nebula binary..."
if ! command -v nebula >/dev/null 2>&1; then
  if command -v brew >/dev/null 2>&1; then
    brew install nebula
  else
    echo "Missing required command: nebula" >&2
    exit 1
  fi
fi

echo "[2/3] Verifying cert bundle in ${BUNDLE_DIR}..."
for f in config.yml ca.crt host.crt host.key; do
  if [ ! -f "${BUNDLE_DIR}/${f}" ]; then
    echo "Missing ${BUNDLE_DIR}/${f}" >&2
    exit 1
  fi
done

echo "[3/3] Starting Nebula from ${BUNDLE_DIR}..."
cd "$BUNDLE_DIR"
exec sudo nebula -config ./config.yml </dev/tty
