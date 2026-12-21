#!/usr/bin/env bash
set -euo pipefail

if [ -z "${NODE_NAME:-}" ] || [ -z "${NODE_IP:-}" ] || [ -z "${LIGHTHOUSE_IP:-}" ]; then
  echo "Usage: NODE_NAME=mac1 NODE_IP=192.168.100.11/24 LIGHTHOUSE_IP=1.2.3.4 [MESH_DIR=\$HOME/nebula-mesh] $0" >&2
  exit 1
fi

MESH_DIR="${MESH_DIR:-$HOME/nebula-mesh}"
OUT_DIR="${MESH_DIR}/${NODE_NAME}"

echo "Planned actions:"
echo "  1. Install nebula via Homebrew if nebula-cert is missing"
echo "  2. Sign Nebula cert for '${NODE_NAME}' (${NODE_IP}) using CA in ${MESH_DIR}"
echo "  3. Write ca.crt, host.crt, host.key, and config.yml (lighthouse ${LIGHTHOUSE_IP}:4242) to ${OUT_DIR}"
echo ""
printf "Type 'yes' to proceed: " > /dev/tty
read -r CONFIRM < /dev/tty
if [ "$CONFIRM" != "yes" ]; then
  echo "Aborted. No changes were made."
  exit 1
fi

echo "[1/3] Checking nebula-cert..."
if ! command -v nebula-cert >/dev/null 2>&1; then
  if command -v brew >/dev/null 2>&1; then
    brew install nebula
  else
    echo "Missing required command: nebula-cert (run: brew install nebula)" >&2
    exit 1
  fi
fi

if [ ! -f "${MESH_DIR}/ca.crt" ] || [ ! -f "${MESH_DIR}/ca.key" ]; then
  echo "CA files not found in ${MESH_DIR}. Run setup-aws.sh first." >&2
  exit 1
fi

echo "[2/3] Signing cert for '${NODE_NAME}' (${NODE_IP})..."
mkdir -p "$OUT_DIR"
cd "$MESH_DIR"
rm -f "${OUT_DIR}/host.crt" "${OUT_DIR}/host.key"
nebula-cert sign -name "$NODE_NAME" -ip "$NODE_IP" -out-crt "${OUT_DIR}/host.crt" -out-key "${OUT_DIR}/host.key"

echo "[3/3] Writing ca.crt and config.yml to ${OUT_DIR}..."
cp "${MESH_DIR}/ca.crt" "${OUT_DIR}/ca.crt"

cat <<NCONF > "${OUT_DIR}/config.yml"
pki:
  ca: ./ca.crt
  cert: ./host.crt
  key: ./host.key
static_host_map:
  "192.168.100.1": ["${LIGHTHOUSE_IP}:4242"]
lighthouse:
  am_lighthouse: false
  interval: 60
  hosts:
    - "192.168.100.1"
listen:
  host: 0.0.0.0
  port: 0
punchy:
  punch: true
  respond: true
tun:
  disabled: false
  mtu: 1300
logging:
  level: info
  format: text
firewall:
  outbound:
    - port: any
      proto: any
      host: any
  inbound:
    - port: any
      proto: any
      host: any
NCONF

echo "DONE"
echo "Bundle ready at: ${OUT_DIR}"
echo "Copy ${OUT_DIR} to ~/nebula-mesh/${NODE_NAME} on the target Mac."
