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
#   CHEN_CTX=1048576                    llama-server --ctx-size (1M, matches models.json)
#   CHEN_PORT=8080                      local port (default saved by deploy.sh)
#   CHEN_THREADS=<nproc>                CPU threads
#   CHEN_LLAMA_SERVER=/path/to/llama-server   override binary
#   CHEN_KEEP_SERVER=1                  do not stop llama-server when Pi exits
#   CHEN_THINKING=off|low|high|max      startup thinking level for Pi (default: off)
#   CHEN_REQUIRE_AUTH=1                 require an API key (default 1; set 0 to disable)
#
# NOTE: this script has NOT been run inside a real Termux phone in this
#       project. See docs/termux.md for what was and was not verified.
# ============================================================================
set -euo pipefail

HOME_DIR="${HOME:-/data/data/com.termux/files/home}"
CONFIG_DIR="$HOME_DIR/.config/chen"
# Repository root: derived from this script's location unless the caller overrides it.
if [ -z "${REPO_ROOT:-}" ]; then
  REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

# `chen` passes "--" before Pi arguments; drop it so start.sh's own model-path
# argument detection is not triggered by Pi-specific flags.
if [ "${1:-}" = "--" ]; then shift; fi

# Port: explicit env > value saved by deploy.sh > 8080
if [ -z "${CHEN_PORT:-}" ] && [ -f "$CONFIG_DIR/port" ]; then
  CHEN_PORT="$(cat "$CONFIG_DIR/port" 2>/dev/null || echo 8080)"
fi
if [ -z "${PI_CODING_AGENT_DIR:-}" ] && [ -f "$CONFIG_DIR/pi-agent-dir" ]; then
  export PI_CODING_AGENT_DIR="$(cat "$CONFIG_DIR/pi-agent-dir" 2>/dev/null || true)"
fi
CHEN_PORT="${CHEN_PORT:-8080}"
CHEN_CTX="${CHEN_CTX:-1048576}"
MODEL_DIR="${CHEN_MODEL_DIR:-/storage/emulated/0/AI模型}"
# Pick the number of "big" CPU cores from cpu_capacity when the kernel exposes
# it (avoid dragging the 2 little cores into every sync). Fall back to nproc.
detect_threads() {
  local max=0 f c count=0
  for f in /sys/devices/system/cpu/cpu[0-9]*/cpu_capacity; do
    [ -r "$f" ] || continue
    c="$(cat "$f" 2>/dev/null || echo 0)"
    [ "$c" -gt "$max" ] && max="$c"
  done
  if [ "$max" -gt 0 ]; then
    for f in /sys/devices/system/cpu/cpu[0-9]*/cpu_capacity; do
      [ -r "$f" ] || continue
      c="$(cat "$f" 2>/dev/null || echo 0)"
      [ $((c * 2)) -ge "$max" ] && count=$((count + 1))
    done
  fi
  if [ "$count" -ge 2 ]; then echo "$count"; else nproc 2>/dev/null || echo 4; fi
}
CHEN_THREADS="${CHEN_THREADS:-$(detect_threads)}"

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
AGENT_DIR="${PI_CODING_AGENT_DIR:-$HOME_DIR/.pi/agent}"
# Auto-install the chen-tools Pi extension (/exit, /create-key) if missing.
if [ -f "$REPO_ROOT/termux/pi-extensions/chen-tools.ts" ] && [ ! -f "$AGENT_DIR/extensions/chen-tools.ts" ]; then
  mkdir -p "$AGENT_DIR/extensions"
  cp "$REPO_ROOT/termux/pi-extensions/chen-tools.ts" "$AGENT_DIR/extensions/chen-tools.ts"
  echo "[chen] 已安装 Pi 扩展：$AGENT_DIR/extensions/chen-tools.ts（/exit、/create-key）"
fi
# Auto-install the identity prompt (尘 / Chen) so the base model knows its name.
IDENTITY_SRC="$REPO_ROOT/termux/pi-config/APPEND_SYSTEM.md"
IDENTITY_DST="$AGENT_DIR/APPEND_SYSTEM.md"
if [ -f "$IDENTITY_SRC" ]; then
  mkdir -p "$AGENT_DIR"
  if [ ! -f "$IDENTITY_DST" ]; then
    cp "$IDENTITY_SRC" "$IDENTITY_DST"
  elif ! grep -q "你是「尘」" "$IDENTITY_DST" 2>/dev/null; then
    printf '\n\n' >> "$IDENTITY_DST"
    cat "$IDENTITY_SRC" >> "$IDENTITY_DST"
  fi
fi
# Auto-set the default thinking level to off (fast on CPU) if settings.json does not exist.
if [ ! -f "$AGENT_DIR/settings.json" ] && command -v node >/dev/null 2>&1; then
  node -e 'const fs=require("fs");const d=process.argv[1];fs.mkdirSync(d,{recursive:true});fs.writeFileSync(d+"/settings.json",JSON.stringify({defaultProvider:"chen",defaultModel:"尘",defaultThinkingLevel:"off"},null,2)+"\n")' "$AGENT_DIR"
fi

# API key (strong check by default): llama-server requires
# Authorization: Bearer <key>.  Keys are created inside Pi via /create-key <name>
# or with `chen --create-key <name>`; stored in ~/.config/chen/api-keys.txt.
# If no key exists yet, a default key is generated now and printed once.
# Set CHEN_REQUIRE_AUTH=0 to disable authentication.
API_KEY_ARGS=()
AUTH_ENABLED="${CHEN_REQUIRE_AUTH:-1}"
if [ "$AUTH_ENABLED" = "1" ]; then
  mkdir -p "$CONFIG_DIR"
  if [ ! -s "$CONFIG_DIR/api-keys.txt" ]; then
    if command -v openssl >/dev/null 2>&1; then NEWKEY="$(openssl rand -hex 24)"; else NEWKEY="$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')"; fi
    printf 'default %s\n' "$NEWKEY" > "$CONFIG_DIR/api-keys.txt"
    chmod 600 "$CONFIG_DIR/api-keys.txt" 2>/dev/null || true
    echo "已自动创建 API key「default」：$NEWKEY"
    echo "（Cherry Studio 等客户端把 API Key 填这串；也可 /create-key 或 chen --create-key <名字> 再建）"
  fi
  awk 'NF >= 2 && $1 !~ /^#/ {print $2}' "$CONFIG_DIR/api-keys.txt" > "$CONFIG_DIR/api-keys.bare.txt" 2>/dev/null || true
  if [ -s "$CONFIG_DIR/api-keys.bare.txt" ]; then
    API_KEY_ARGS+=(--api-key-file "$CONFIG_DIR/api-keys.bare.txt")
  fi
fi

# Upgrade path: older deploy.sh wrote apiKey "local-no-key".  When strong auth
# is enabled, point Pi at the key file automatically (no need to re-run deploy).
if [ "$AUTH_ENABLED" = "1" ] && command -v node >/dev/null 2>&1 && [ -f "$AGENT_DIR/models.json" ]; then
  MODELS_FILE="$AGENT_DIR/models.json" KEYFILE="$CONFIG_DIR/api-keys.txt" node <<'NODE_KEYS' || true
const fs = require('fs');
const f = process.env.MODELS_FILE, kf = process.env.KEYFILE;
try {
  const d = JSON.parse(fs.readFileSync(f, 'utf8'));
  const p = d.providers && d.providers.chen;
  if (p && (!p.apiKey || p.apiKey === 'local-no-key')) {
    const q = kf.replace(/'/g, "'\\''");
    p.apiKey = `!awk 'NF >= 2 {print $2; exit}' '${q}'`;
    fs.writeFileSync(f, JSON.stringify(d, null, 2) + '\n');
    console.error('[chen] 已把 Pi models.json 的 apiKey 指向 key 文件');
  }
} catch (e) {}
NODE_KEYS
fi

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
  if [ "${CHEN_WARMUP:-1}" = "1" ]; then
    curl -s --max-time 60 "http://127.0.0.1:${CHEN_PORT}/v1/chat/completions" \
      -H 'Content-Type: application/json' \
      -d '{"model":"尘","messages":[{"role":"user","content":"hi"}],"max_tokens":1,"temperature":0,"stream":false}' -o /dev/null 2>/dev/null || true
  fi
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
    --threads "${CHEN_THREADS:-6}" --threads-batch "${CHEN_THREADS:-6}" \
    --cache-type-k "${CHEN_KV_TYPE:-q4_0}" --cache-type-v "${CHEN_KV_TYPE:-q4_0}" \
    --jinja \
    --reasoning off \
    --no-reasoning-preserve \
    --flash-attn on \
    "${API_KEY_ARGS[@]}" \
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
  echo "  鉴权: $([ "$AUTH_ENABLED" = "1" ] && echo "已启用（API key 必需；chen --list-keys / /create-key）" || echo "已关闭（CHEN_REQUIRE_AUTH=0）")"
  echo "  常用: /model 选择模型  /thinking 切换思考  /mcp MCP  /help 帮助"
  echo "        /create-key <名字> 生成 API key (Cherry Studio 等)   /exit 退出并关闭 chen"
  echo "=============================================================="
  echo
fi

# Pre-warm the model so the user's first real prompt does not pay the full
# initial prompt-processing cost.  A tiny 1-token request is enough.
if [ -z "${SERVER_PID:-}" ] || kill -0 "${SERVER_PID:-0}" 2>/dev/null; then
  if [ "${CHEN_WARMUP:-1}" = "1" ]; then
    echo "预热模型（首次初始化，约 10-30 秒）..."
    if [ -n "${API_KEY_ARGS[0]:-}" ]; then
      WARM_KEY="$(head -n 1 "$CONFIG_DIR/api-keys.bare.txt" 2>/dev/null || true)"
      curl -s --max-time 90 -H "Authorization: Bearer $WARM_KEY" "http://127.0.0.1:${CHEN_PORT}/v1/chat/completions" \
        -H 'Content-Type: application/json' \
        -d '{"model":"尘","messages":[{"role":"user","content":"hi"}],"max_tokens":1,"temperature":0,"stream":false}' -o /dev/null || true
    else
      curl -s --max-time 90 "http://127.0.0.1:${CHEN_PORT}/v1/chat/completions" \
        -H 'Content-Type: application/json' \
        -d '{"model":"尘","messages":[{"role":"user","content":"hi"}],"max_tokens":1,"temperature":0,"stream":false}' -o /dev/null || true
    fi
  fi
fi

# Default thinking level: off (fast on CPU).  Override: CHEN_THINKING=low|high|max.
THINKING="${CHEN_THINKING:-off}"
echo "Starting Pi with provider 'chen', model '尘', thinking '${THINKING}' ..."
# Not 'exec': the EXIT trap should stop the background llama-server we started.
pi --provider chen --model "尘" --thinking "$THINKING" "$@"

