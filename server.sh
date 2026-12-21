#!/usr/bin/env bash
set -euo pipefail

if [ -z "${MESH_JOIN:-}" ] || [ -z "${MODEL_PATH:-}" ]; then
  echo "Usage: MESH_JOIN='https://mesh.example.com:8443|TOKEN|sha256//PIN' MODEL_PATH=/path/to/model.gguf [PORT=8080] [CTX_SIZE=8192] [NGL=99] $0" >&2
  exit 1
fi

if [ ! -f "$MODEL_PATH" ]; then
  echo "Model file not found: $MODEL_PATH" >&2
  exit 1
fi

IFS='|' read -r ENROLL_URL JOIN_TOKEN TLS_PIN <<EOF_JOIN
${MESH_JOIN}
EOF_JOIN

if [ -z "${ENROLL_URL:-}" ] || [ -z "${JOIN_TOKEN:-}" ] || [ -z "${TLS_PIN:-}" ]; then
  echo "Invalid MESH_JOIN format. Expected: https://host:port|token|sha256//pin" >&2
  exit 1
fi

DEFAULT_NAME=$(scutil --get LocalHostName 2>/dev/null || hostname -s)
NODE_NAME="${NODE_NAME:-$DEFAULT_NAME}"
MESH_DIR="${MESH_DIR:-$HOME/nebula-mesh}"
BUNDLE_DIR="${MESH_DIR}/${NODE_NAME}"
LLAMA_DIR="${LLAMA_DIR:-$HOME/llama.cpp}"
HOST="${HOST:-127.0.0.1}"
PORT="${PORT:-8080}"
CTX_SIZE="${CTX_SIZE:-8192}"
NGL="${NGL:-99}"

echo "Planned actions:"
echo "  1. Install nebula and cmake via Homebrew if missing"
echo "  2. Enroll '${NODE_NAME}' with ${ENROLL_URL}, start Nebula in background (sudo), and verify lighthouse link"
echo "  3. Auto-discover online workers from ${ENROLL_URL}/workers"
if [ ! -x "${LLAMA_DIR}/build/bin/llama-server" ]; then
  echo "  4. Build llama.cpp (Metal + RPC) and start llama-server on http://${HOST}:${PORT} with ${MODEL_PATH}"
else
  echo "  4. Reuse llama-server and start on http://${HOST}:${PORT} with ${MODEL_PATH}"
fi
echo ""
printf "Type 'yes' to proceed: " > /dev/tty
read -r CONFIRM < /dev/tty
if [ "$CONFIRM" != "yes" ]; then
  echo "Aborted. No changes were made."
  exit 1
fi

echo "[1/4] Checking dependencies (nebula, cmake, python3)..."
if ! command -v nebula >/dev/null 2>&1; then
  brew install nebula
fi
if [ ! -x "${LLAMA_DIR}/build/bin/llama-server" ] && ! command -v cmake >/dev/null 2>&1; then
  brew install cmake
fi

echo "[2/4] Enrolling '${NODE_NAME}' and starting Nebula in background (requires sudo)..."
RESP=$(curl -fsS -k --pinnedpubkey "$TLS_PIN" \
  -H "Authorization: Bearer ${JOIN_TOKEN}" \
  -H "Content-Type: application/json" \
  -d "{\"name\":\"${NODE_NAME}\"}" \
  "${ENROLL_URL}/join")

mkdir -p "$BUNDLE_DIR"
NODE_IP=$(printf '%s' "$RESP" | python3 -c "
import base64, json, os, sys
d = json.load(sys.stdin)
out = sys.argv[1]
for fname, key in [('ca.crt', 'ca_crt_b64'), ('host.crt', 'host_crt_b64'), ('host.key', 'host_key_b64'), ('config.yml', 'config_yml_b64')]:
    path = os.path.join(out, fname)
    with open(path, 'wb') as f:
        f.write(base64.b64decode(d[key]))
os.chmod(os.path.join(out, 'host.key'), 0o600)
print(d['ip'])
" "$BUNDLE_DIR")
echo "      Assigned mesh IP: ${NODE_IP}"

sudo -v </dev/tty
sudo pkill nebula 2>/dev/null || true
sleep 1
(cd "$BUNDLE_DIR" && sudo nohup nebula -config ./config.yml >/tmp/nebula.log 2>&1 &)

for _ in $(seq 1 20); do
  if ping -c 1 -t 1 192.168.100.1 >/dev/null 2>&1; then
    break
  fi
  sleep 1
done
if ! ping -c 1 -t 2 192.168.100.1 >/dev/null 2>&1; then
  echo "Nebula could not reach lighthouse 192.168.100.1. Check /tmp/nebula.log" >&2
  exit 1
fi
echo "      Connected to lighthouse 192.168.100.1"

echo "[3/4] Discovering online workers from ${ENROLL_URL}/workers..."
if [ -z "${WORKERS:-}" ]; then
  WORKERS=$(curl -fsS -k --pinnedpubkey "$TLS_PIN" \
    -H "Authorization: Bearer ${JOIN_TOKEN}" \
    "${ENROLL_URL}/workers?exclude=${NODE_IP}" | python3 -c "import sys,json; print(json.load(sys.stdin).get('csv',''))")
fi
if [ -z "$WORKERS" ]; then
  echo "No online workers found. Start worker.sh on at least one worker Mac first." >&2
  exit 1
fi
echo "      Using workers: ${WORKERS}"

echo "[4/4] Starting llama-server on http://${HOST}:${PORT}..."
if [ ! -x "${LLAMA_DIR}/build/bin/llama-server" ]; then
  if ! make --version >/dev/null 2>&1; then
    if [ -d "/Library/Developer/CommandLineTools" ]; then
      export DEVELOPER_DIR="/Library/Developer/CommandLineTools"
    else
      echo "Working Xcode Command Line Tools not found. Run: xcode-select --install" >&2
      exit 1
    fi
  fi
  if [ ! -d "${LLAMA_DIR}/.git" ]; then
    git clone https://github.com/ggml-org/llama.cpp.git "$LLAMA_DIR"
  fi
  rm -rf "${LLAMA_DIR}/build"
  cmake -B "${LLAMA_DIR}/build" -S "$LLAMA_DIR" -DGGML_METAL=ON -DGGML_RPC=ON
  cmake --build "${LLAMA_DIR}/build" --config Release -j --target ggml-rpc-server llama-server
fi

exec caffeinate -i "${LLAMA_DIR}/build/bin/llama-server" \
  -m "$MODEL_PATH" \
  --rpc "$WORKERS" \
  -ngl "$NGL" \
  -c "$CTX_SIZE" \
  --host "$HOST" \
  --port "$PORT"
