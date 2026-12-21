#!/usr/bin/env bash
set -euo pipefail

LLAMA_DIR="${LLAMA_DIR:-$HOME/llama.cpp}"
PORT="${PORT:-50052}"
BIND_IP="${BIND_IP:-$(ifconfig | awk '/inet 192\.168\.100\./ {print $2; exit}')}"

if [ -z "$BIND_IP" ]; then
  echo "No 192.168.100.x Nebula IP found. Start Nebula first or pass BIND_IP=..." >&2
  exit 1
fi

echo "Planned actions:"
if [ ! -x "${LLAMA_DIR}/build/bin/ggml-rpc-server" ]; then
  echo "  1. Clone and build llama.cpp (Metal + RPC) in ${LLAMA_DIR}"
else
  echo "  1. Reuse existing ggml-rpc-server binary in ${LLAMA_DIR}/build/bin/ggml-rpc-server"
fi
echo "  2. Start ggml-rpc-server under caffeinate on ${BIND_IP}:${PORT}"
echo ""
printf "Type 'yes' to proceed: " > /dev/tty
read -r CONFIRM < /dev/tty
if [ "$CONFIRM" != "yes" ]; then
  echo "Aborted. No changes were made."
  exit 1
fi

if [ ! -x "${LLAMA_DIR}/build/bin/ggml-rpc-server" ]; then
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
  echo "[1/2] Reusing existing ggml-rpc-server binary in ${LLAMA_DIR}/build/bin/ggml-rpc-server..."
fi

echo "[2/2] Starting ggml-rpc-server on ${BIND_IP}:${PORT}..."
exec caffeinate -i "${LLAMA_DIR}/build/bin/ggml-rpc-server" -H "$BIND_IP" -p "$PORT"
