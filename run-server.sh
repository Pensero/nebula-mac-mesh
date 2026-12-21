#!/usr/bin/env bash
set -euo pipefail

if [ -z "${MODEL_PATH:-}" ] || [ -z "${WORKERS:-}" ]; then
  echo "Usage: MODEL_PATH=\$HOME/models/model.gguf WORKERS=192.168.100.12:50052 [PORT=8080] [CTX_SIZE=8192] [NGL=99] $0" >&2
  exit 1
fi

if [ ! -f "$MODEL_PATH" ]; then
  echo "Model file not found: $MODEL_PATH" >&2
  exit 1
fi

LLAMA_DIR="${LLAMA_DIR:-$HOME/llama.cpp}"
HOST="${HOST:-127.0.0.1}"
PORT="${PORT:-8080}"
CTX_SIZE="${CTX_SIZE:-8192}"
NGL="${NGL:-99}"

echo "Planned actions:"
if [ ! -x "${LLAMA_DIR}/build/bin/llama-server" ]; then
  echo "  1. Clone and build llama.cpp (Metal + RPC) in ${LLAMA_DIR}"
else
  echo "  1. Reuse existing llama-server binary in ${LLAMA_DIR}/build/bin/llama-server"
fi
echo "  2. Start llama-server on http://${HOST}:${PORT} using ${MODEL_PATH} across workers: ${WORKERS}"
echo ""
printf "Type 'yes' to proceed: " > /dev/tty
read -r CONFIRM < /dev/tty
if [ "$CONFIRM" != "yes" ]; then
  echo "Aborted. No changes were made."
  exit 1
fi

if [ ! -x "${LLAMA_DIR}/build/bin/llama-server" ]; then
  echo "[1/2] Installing cmake (if missing) and building llama.cpp (Metal + RPC) in ${LLAMA_DIR}..."
  if ! command -v cmake >/dev/null 2>&1; then
    if command -v brew >/dev/null 2>&1; then
      brew install cmake
    else
      echo "Missing required command: cmake" >&2
      exit 1
    fi
  fi
  if ! make --version >/dev/null 2>&1; then
    if [ -d "/Library/Developer/CommandLineTools" ]; then
      echo "      Switching build tools to /Library/Developer/CommandLineTools..."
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
else
  echo "[1/2] Reusing existing llama-server binary in ${LLAMA_DIR}/build/bin/llama-server..."
fi

echo "[2/2] Starting llama-server on http://${HOST}:${PORT} with workers: ${WORKERS}..."
exec caffeinate -i "${LLAMA_DIR}/build/bin/llama-server" \
  -m "$MODEL_PATH" \
  --rpc "$WORKERS" \
  -ngl "$NGL" \
  -c "$CTX_SIZE" \
  --host "$HOST" \
  --port "$PORT"
