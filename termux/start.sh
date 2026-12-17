#!/data/data/com.termux/files/usr/bin/bash
# ============================================================================
# 尘 (Chen) — Termux start script
#
# 1. finds the GGUF model (default: under /storage/emulated/0/AI模型/)
# 2. starts llama-server in the background with --jinja
# 3. waits until /health is ready, then launches Pi (coding agent) with the
#    local provider/model configured by termux/deploy.sh
#
# Usage:
#   bash start.sh                       # auto-find a GGUF under CHEN_MODEL_DIR
#   bash start.sh /path/to/model.gguf   # explicit model path
#
# Environment:
#   CHEN_MODEL=/path/to/model.gguf       exact GGUF file (overrides discovery)
#   CHEN_MODEL_DIR=/storage/emulated/0/AI模型   directory scanned for *.gguf
#   CHEN_CTX=16384                      llama-server --ctx-size
#   CHEN_PORT=8080                      local port (default saved by deploy.sh)
#   CHEN_THREADS=<nproc>                CPU threads
#   CHEN_LLAMA_SERVER=/path/to/llama-server   override binary
#   CHEN_KEEP_SERVER=1                  do not stop llama-server when Pi exits
#
# NOTE: this script has NOT been run inside a real Termux phone in this
#       project. See docs/termux.md for what was and was not verified.
# ============================================================================
set -euo pipefail

HOME_DIR="${HOME:-/data/data/com.termux/files/home}"
CONFIG_DIR="$HOME_DIR/.config/chen"

# Port: explicit env > value saved by deploy.sh > 8080
if [ -z "${CHEN_PORT:-}" ] && [ -f "$CONFIG_DIR/port" ]; then
  CHEN_PORT="$(cat "$CONFIG_DIR/port" 2>/dev/null || echo 8080)"
fi
if [ -z "${PI_CODING_AGENT_DIR:-}" ] && [ -f "$CONFIG_DIR/pi-agent-dir" ]; then
  export PI_CODING_AGENT_DIR="$(cat "$CONFIG_DIR/pi-agent-dir" 2>/dev/null || true)"
fi
CHEN_PORT="${CHEN_PORT:-8080}"
CHEN_CTX="${CHEN_CTX:-16384}"
MODEL_DIR="${CHEN_MODEL_DIR:-/storage/emulated/0/AI模型}"

# ---- locate the model GGUF -------------------------------------------------
MODEL=""
if [ -n "${1:-}" ]; then
  MODEL="$1"
elif [ -n "${CHEN_MODEL:-}" ]; then
  MODEL="$CHEN_MODEL"
elif [ -d "$MODEL_DIR" ]; then
  # Prefer files whose names contain chen / 尘, otherwise the first GGUF.
  MODEL="$(find "$MODEL_DIR" -type f \( -iname '*chen*.gguf' -o -iname '*尘*.gguf' \) 2>/dev/null | sort | head -n 1 || true)"
  if [ -z "$MODEL" ]; then
    MODEL="$(find "$MODEL_DIR" -type f -iname '*.gguf' 2>/dev/null | sort | head -n 1 || true)"
  fi
fi
if [ -z "$MODEL" ] || [ ! -f "$MODEL" ]; then
  echo "[ERROR] No GGUF file found." >&2
  echo "        Looked in: $MODEL_DIR" >&2
  echo "        Put a .gguf there, or run: CHEN_MODEL=/path/to/model.gguf bash start.sh" >&2
  exit 1
fi
echo "Model: $MODEL"

# ---- locate llama-server ---------------------------------------------------
LLAMA_BIN="${CHEN_LLAMA_SERVER:-${LLAMA_SERVER:-}}"
if [ -z "$LLAMA_BIN" ] && [ -f "$CONFIG_DIR/llama-server-path" ]; then
  LLAMA_BIN="$(cat "$CONFIG_DIR/llama-server-path")"
fi
if [ -z "$LLAMA_BIN" ]; then
  LLAMA_BIN="$(command -v llama-server 2>/dev/null || true)"
fi
if [ -z "$LLAMA_BIN" ] || [ ! -x "$LLAMA_BIN" ]; then
  echo "[ERROR] llama-server not found. Run 'bash termux/deploy.sh' first." >&2
  exit 1
fi
LIBDIR="$(dirname "$LLAMA_BIN")"
if ls "$LIBDIR"/libllama*.so* >/dev/null 2>&1; then
  export LD_LIBRARY_PATH="$LIBDIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi

# ---- maybe reuse an already-running server on this port --------------------
SERVER_PID=""
if curl -fsS --max-time 2 "http://127.0.0.1:${CHEN_PORT}/health" 2>/dev/null | grep -q '"ok"'; then
  echo "[info] A server is already healthy on 127.0.0.1:${CHEN_PORT}; reusing it."
else
  LOG="${CHEN_LOG:-$HOME_DIR/.local/state/chen/llama-server.log}"
  mkdir -p "$(dirname "$LOG")"
  echo "Starting llama-server on 127.0.0.1:${CHEN_PORT} (ctx=${CHEN_CTX}, log=${LOG}) ..."
  "$LLAMA_BIN" \
    --model "$MODEL" \
    --alias "尘" \
    --host 127.0.0.1 --port "$CHEN_PORT" \
    --ctx-size "$CHEN_CTX" \
    --parallel 1 \
    --threads "${CHEN_THREADS:-$(nproc 2>/dev/null || echo 4)}" \
    --jinja \
    --no-warmup \
    > "$LOG" 2>&1 &
  SERVER_PID=$!

  cleanup() {
    if [ -n "$SERVER_PID" ] && kill -0 "$SERVER_PID" 2>/dev/null; then
      if [ "${CHEN_KEEP_SERVER:-0}" = "1" ]; then
        echo "[info] Leaving llama-server running (PID $SERVER_PID)."
      else
        kill "$SERVER_PID" 2>/dev/null || true
        wait "$SERVER_PID" 2>/dev/null || true
      fi
    fi
  }
  trap cleanup EXIT INT TERM

  READY=0
  for _ in $(seq 1 180); do
    if ! kill -0 "$SERVER_PID" 2>/dev/null; then
      echo "[ERROR] llama-server exited before becoming ready. Log tail:" >&2
      tail -n 40 "$LOG" >&2 || true
      exit 1
    fi
    if curl -fsS --max-time 2 "http://127.0.0.1:${CHEN_PORT}/health" 2>/dev/null | grep -q '"ok"'; then
      READY=1
      break
    fi
    sleep 2
  done
  if [ "$READY" != "1" ]; then
    echo "[ERROR] Timed out waiting for llama-server. See $LOG" >&2
    exit 1
  fi
fi

echo "llama-server is ready: http://127.0.0.1:${CHEN_PORT} (OpenAI API at /v1)"
echo "Web UI (optional): http://127.0.0.1:${CHEN_PORT}"

if ! command -v pi >/dev/null 2>&1; then
  echo "[ERROR] 'pi' not found. Run 'bash termux/deploy.sh' first." >&2
  exit 1
fi

if [ -t 1 ]; then
  echo
  echo "=============================================================="
  echo "  尘 (Chen) — 本地终端对话"
  echo "  模型: $MODEL"
  echo "  服务: http://127.0.0.1:${CHEN_PORT}  (OpenAI: /v1, 模型: 尘)"
  echo "  上下文: ${CHEN_CTX} tokens"
  echo "  思考档位: off / low / high / max   (在 Pi 里输入 /thinking 切换)"
  echo "  常用: /model  选择模型   /mcp  MCP   /help  帮助   Ctrl+C 退出"
  echo "=============================================================="
  echo
fi

echo "Starting Pi with provider 'chen', model '尘' ..."
# Not 'exec': the EXIT trap should stop the background llama-server we started.
pi --provider chen --model "尘"
