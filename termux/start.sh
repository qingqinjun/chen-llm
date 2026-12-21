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
#   CHEN_CTX=328000                     llama-server --ctx-size (default 328000; fallback 16384)
#   CHEN_PORT=8080                      local port (default saved by deploy.sh)
#   CHEN_THREADS=2                      CPU threads (default 2)
#   CHEN_LLAMA_SERVER=/path/to/llama-server   override binary
#   CHEN_KEEP_SERVER=1                  do not stop llama-server when Pi exits
#   CHEN_THINKING=off|low|high|max      startup thinking level for Pi (default: off)
#   CHEN_SESSION_DIR=/storage/emulated/0/AI工作区/会话  Pi session storage (shared folder)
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

# ---- URL 后缀（随机 8 位字母数字）与 HTTPS（与 maestro/chen.sh/Pi 扩展共用）----
TLS_DIR="$CONFIG_DIR/tls"
bash "$REPO_ROOT/termux/ensure-tls.sh" "$TLS_DIR" >/dev/null 2>&1 || true
ensure_url_suffix() {
  if [ -n "${CHEN_URL_SUFFIX:-}" ]; then printf '%s' "$CHEN_URL_SUFFIX"; return 0; fi
  CHEN_URL_CFG="$CONFIG_DIR/url.json" node -e '
    const fs=require("fs"),crypto=require("crypto"),path=require("path");
    const p=process.env.CHEN_URL_CFG; let d={};
    try{d=JSON.parse(fs.readFileSync(p,"utf8"));}catch(e){}
    if(!/^[A-Za-z0-9]{8}$/.test(d.suffix||"")){
      const a="ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";let s="";const b=crypto.randomBytes(8);
      for(let i=0;i<8;i++)s+=a[b[i]%a.length];
      d.suffix=s; fs.mkdirSync(path.dirname(p),{recursive:true});
      const t=p+".tmp~"; fs.writeFileSync(t,JSON.stringify(d,null,2)+"\n"); fs.chmodSync(t,0o600); fs.renameSync(t,p);
    }
    process.stdout.write(d.suffix);
  ' 2>/dev/null || true
}
get_public_base() {
  CHEN_URL_CFG="$CONFIG_DIR/url.json" node -e 'const fs=require("fs");try{const d=JSON.parse(fs.readFileSync(process.env.CHEN_URL_CFG,"utf8"));process.stdout.write(d.public_base||"")}catch(e){}' 2>/dev/null || true
}
url_scheme() { if [ -f "$TLS_DIR/key.pem" ] && [ -f "$TLS_DIR/cert.pem" ]; then echo https; else echo http; fi; }
URL_SUFFIX="$(ensure_url_suffix)"
API_PREFIX="/$URL_SUFFIX"
URL_SCHEME="$(url_scheme)"
json_state_get() {
  # json_state_get KEY DEFAULT -> reads ~/.config/chen/state.json (empty if missing)
  [ -f "$CONFIG_DIR/state.json" ] || { printf '%s' "$2"; return; }
  local v
  v="$(node -e 'const fs=require("fs");try{const d=JSON.parse(fs.readFileSync(process.argv[1],"utf8"));const v=d[process.argv[2]];if(v!==undefined&&v!==null)process.stdout.write(String(v))}catch(e){}' "$CONFIG_DIR/state.json" "$1" 2>/dev/null || true)"
  if [ -n "$v" ]; then printf '%s' "$v"; else printf '%s' "$2"; fi
}
json_get_ctx_or_default() { json_state_get requestedCtx "$(json_state_get ctx "$1")"; }
json_get_t_or_default() { json_state_get requestedThreads "$(json_state_get threads "$1")"; }
CHEN_CTX="${CHEN_CTX:-$(json_get_ctx_or_default 328000)}"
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
CHEN_THREADS="${CHEN_THREADS:-$(json_get_t_or_default 2)}"
# Keep Pi's models.json contextWindow in sync with the real llama-server ctx.
sync_pi_context() {
  local ctx="$1"
  [ -n "$AGENT_DIR" ] || return 0
  local mf="$AGENT_DIR/models.json"
  [ -f "$mf" ] && command -v node >/dev/null 2>&1 || return 0
  MODELS_FILE="$mf" NEW_CTX="$ctx" node -e '
    const fs=require("fs");
    const f=process.env.MODELS_FILE, n=Number(process.env.NEW_CTX);
    try{
      const d=JSON.parse(fs.readFileSync(f,"utf8"));
      const p=d.providers&&d.providers.chen; if(!p||!Array.isArray(p.models))process.exit(0);
      let ch=false;
      for(const m of p.models){ if(m&&m.id==="尘"&&Number(m.contextWindow)!==n){m.contextWindow=n;ch=true;} }
      if(ch){
        let mode=0o644; try{mode=fs.statSync(f).mode&0o777}catch(e){}
        const t=f+".tmp."+process.pid; fs.writeFileSync(t,JSON.stringify(d,null,2)+"\n"); try{fs.chmodSync(t,mode)}catch(e){}; fs.renameSync(t,f);
      }
    }catch(e){}
  ' 2>/dev/null || true
}

# ---- locate the model GGUF -------------------------------------------------
DEFAULT_MODEL="${CHEN_DEFAULT_MODEL:-/storage/emulated/0/AI模型/尘-v2-EQ轻代码写作-Q4_K_M.gguf}"
MODEL=""
if [ -n "${1:-}" ]; then
  MODEL="$1"
elif [ -n "${CHEN_MODEL:-}" ]; then
  MODEL="$CHEN_MODEL"
elif [ -f "$DEFAULT_MODEL" ]; then
  MODEL="$DEFAULT_MODEL"
elif [ -d "$MODEL_DIR" ]; then
  # 优先直接放在 AI模型 根目录的 GGUF；没有再递归子目录（纯 bash，避免 Termux find 差异）
  shopt -s nullglob globstar 2>/dev/null || true
  _cands=("$MODEL_DIR"/*.gguf)
  if [ "${#_cands[@]}" -eq 0 ]; then _cands=("$MODEL_DIR"/**/*.gguf); fi
  for _f in "${_cands[@]+"${_cands[@]}"}"; do
    case "$_f" in */尘-基座备份/*) continue ;; esac
    MODEL="$_f"; break
  done
fi
if [ -z "$MODEL" ] || [ ! -f "$MODEL" ]; then
  echo "[ERROR] No GGUF file found." >&2
  echo "        Default model: $DEFAULT_MODEL" >&2
  echo "        Looked in: $MODEL_DIR" >&2
  echo "        Put a .gguf there, or run: CHEN_MODEL=/path/to/model.gguf bash start.sh" >&2
  exit 1
fi
echo "Model: $MODEL  (别名/alias: 尘)"
AGENT_DIR="${PI_CODING_AGENT_DIR:-$HOME_DIR/.pi/agent}"
# 会话存档统一放共享目录；旧的私有 sessions/ 里的记录首次启动时自动复制过去。
SESSION_DIR="${CHEN_SESSION_DIR:-/storage/emulated/0/AI工作区/会话}"
mkdir -p "$SESSION_DIR" 2>/dev/null || true
if [ -d "$AGENT_DIR/sessions" ] && [ -w "$SESSION_DIR" ]; then
  shopt -s nullglob globstar 2>/dev/null || true
  for _sf in "$AGENT_DIR/sessions"/**/*.jsonl; do
    _base="${_sf##*/}"
    if [ ! -e "$SESSION_DIR/$_base" ]; then cp -f "$_sf" "$SESSION_DIR/$_base" 2>/dev/null || true; fi
  done
fi
# Auto-install the chen-tools Pi extension (/exit, /create-key) if missing.
if [ -f "$REPO_ROOT/termux/pi-extensions/chen-tools.ts" ]; then
  mkdir -p "$AGENT_DIR/extensions"
  if [ ! -f "$AGENT_DIR/extensions/chen-tools.ts" ] || ! cmp -s "$REPO_ROOT/termux/pi-extensions/chen-tools.ts" "$AGENT_DIR/extensions/chen-tools.ts"; then
    cp -f "$REPO_ROOT/termux/pi-extensions/chen-tools.ts" "$AGENT_DIR/extensions/chen-tools.ts"
    echo "[chen] 已更新 Pi 扩展：$AGENT_DIR/extensions/chen-tools.ts（含 /chat /kill /name）"
  fi
fi
# 同步 chen-code 放在公有部署目录的共享插件（联网搜索 /search /fetch、视觉、人味写作）。
# 这样 Termux 的 chen 也能拿到与 chen code 相同的最新版 web-tools、human-writing。
SHARED_PLUGIN_DIR="/storage/emulated/0/AI模型/06_模型/尘-基座试用"
if [ -d "$SHARED_PLUGIN_DIR/pi-extensions" ]; then
  mkdir -p "$AGENT_DIR/extensions"
  for _pf in web-tools.ts vision-tools.ts yixue-tools.ts chen-chat.ts; do
    if [ -f "$SHARED_PLUGIN_DIR/pi-extensions/$_pf" ]; then
      cp -f "$SHARED_PLUGIN_DIR/pi-extensions/$_pf" "$AGENT_DIR/extensions/$_pf" 2>/dev/null || true
    fi
  done
fi
if [ -d "$SHARED_PLUGIN_DIR/pi-skills" ]; then
  for _sk in "$SHARED_PLUGIN_DIR"/pi-skills/*/; do
    if [ -f "${_sk}SKILL.md" ]; then
      _name="$(basename "$_sk")"
      mkdir -p "$AGENT_DIR/skills/$_name"
      cp -f "${_sk}SKILL.md" "$AGENT_DIR/skills/$_name/SKILL.md" 2>/dev/null || true
    fi
  done
fi
if [ -d "$SHARED_PLUGIN_DIR/pi-prompts" ]; then
  mkdir -p "$AGENT_DIR/prompts"
  for _pm in "$SHARED_PLUGIN_DIR"/pi-prompts/*.md; do
    if [ -f "$_pm" ]; then cp -f "$_pm" "$AGENT_DIR/prompts/$(basename "$_pm")" 2>/dev/null || true; fi
  done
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
  # 旧版身份提示没有玄学随机取象段时补上，确保 /random /divine 的用法能被模型看到。
  if [ -f "$REPO_ROOT/termux/pi-config/APPEND_YIXUE.md" ] && ! grep -q "随机数与玄学取象" "$IDENTITY_DST" 2>/dev/null; then
    printf '\n\n' >> "$IDENTITY_DST"
    cat "$REPO_ROOT/termux/pi-config/APPEND_YIXUE.md" >> "$IDENTITY_DST"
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

# Let the Pi extension know we are running under the launcher (so it only asks for
# a restart and lets us do llama-server restart + session resume together).
mkdir -p "$CONFIG_DIR"
echo "$$" > "$CONFIG_DIR/launcher.pid"
# 启动代码统一在公有文件夹；清理旧版复制到私有目录的 maestro.sh 副本
rm -f "$CONFIG_DIR/maestro.sh" 2>/dev/null || true
# Extension needs to know the ctx/threads defaults.
cat > "$CONFIG_DIR/chen.env" <<EOF
CHEN_CTX=$CHEN_CTX
CHEN_THREADS=$CHEN_THREADS
CHEN_PORT=$CHEN_PORT
CHEN_REPO_ROOT=$REPO_ROOT
EOF
chmod 600 "$CONFIG_DIR/chen.env" 2>/dev/null || true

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

# ---- start or reuse llama-server via maestro (fallback on failure) ---------
SERVER_PID=""
HEALTHY=0
CURL_TLS=(); [ "$URL_SCHEME" = "https" ] && CURL_TLS=(-k)
CURL_AUTH=()
if [ "${AUTH_ENABLED:-1}" = "1" ] && [ -s "$CONFIG_DIR/api-keys.bare.txt" ]; then CURL_AUTH=(-H "Authorization: Bearer $(head -n 1 "$CONFIG_DIR/api-keys.bare.txt" 2>/dev/null || true)"); fi
if curl -fsS "${CURL_TLS[@]}" "${CURL_AUTH[@]}" --max-time 2 "${URL_SCHEME}://127.0.0.1:${CHEN_PORT}${API_PREFIX}/health" 2>/dev/null | grep -q '"ok"'; then
  HEALTHY=1
  # reuse: but only if the running server already has the requested ctx
  RUN_CTX="$(curl -fsS "${CURL_TLS[@]}" "${CURL_AUTH[@]}" --max-time 2 "${URL_SCHEME}://127.0.0.1:${CHEN_PORT}${API_PREFIX}/props" 2>/dev/null | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const d=JSON.parse(s);console.log(d.default_generation_settings?.n_ctx||"")}catch(e){}})' 2>/dev/null || true)"
  if [ -n "$RUN_CTX" ] && [ "$RUN_CTX" != "$CHEN_CTX" ]; then
    HEALTHY=0
  else
    echo "[info] A server is already healthy on 127.0.0.1:${CHEN_PORT} (ctx=$RUN_CTX); reusing it."
  fi
fi

if [ "$HEALTHY" != "1" ]; then
  MAESTRO="$REPO_ROOT/termux/maestro.sh"
  if [ ! -f "$MAESTRO" ]; then
    echo "[ERROR] missing $MAESTRO" >&2; exit 1
  fi
  set +e
  CHEN_PORT="$CHEN_PORT" CHEN_CTX="$CHEN_CTX" CHEN_THREADS="$CHEN_THREADS" CHEN_MODEL="$MODEL"     CHEN_REQUIRE_AUTH="$AUTH_ENABLED" CHEN_MODEL_DIR="$MODEL_DIR" bash "$MAESTRO" start "$CHEN_CTX" "$CHEN_THREADS"
  mrc=$?
  set -e
  if [ "$mrc" != "0" ] && [ "$mrc" != "2" ]; then
    echo "[ERROR] llama-server failed to start. Log tail:" >&2
    tail -n 40 "$CONFIG_DIR/llama-server.log" 2>/dev/null >&2 || true
    exit 1
  fi
  if [ "$mrc" = "2" ]; then
    # fallback used: reload effective values from state.json
    CHEN_CTX="$(json_state_get ctx "$CHEN_CTX")"
    CHEN_THREADS="$(json_state_get threads "$CHEN_THREADS")"
    FB_MSG="$(json_state_get fallbackNotice "")"
    echo "[提示] $FB_MSG" >&2
    if [ -t 1 ]; then
      echo "______________________"
      echo "$FB_MSG"
      echo "目前已用上下文 ${CHEN_CTX}、线程 ${CHEN_THREADS} 启动。可稍后用 /ctx ${CHEN_CTX} 或 /t 调整。"
      echo "￣￣￣￣￣￣￣￣￣￣"
    fi
  fi
fi

sync_pi_context "$CHEN_CTX"
PUBLIC_BASE="$(get_public_base)"
echo "llama-server is ready: ${URL_SCHEME}://127.0.0.1:${CHEN_PORT}${API_PREFIX} (OpenAI API at ${API_PREFIX}/v1)"
echo "Web UI (optional): ${URL_SCHEME}://127.0.0.1:${CHEN_PORT}${API_PREFIX}"
if [ -n "$PUBLIC_BASE" ]; then
  echo "Public URL: ${PUBLIC_BASE%/}${API_PREFIX} (OpenAI API at ${PUBLIC_BASE%/}${API_PREFIX}/v1)"
fi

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
  echo "  常用: /model 选择模型  /ctx 改上下文  /t 改线程  /thinking 切换思考"
  echo "        /add-model 添加云端  /create-key <名字> 生成 API key  /exit 退出并关闭 chen"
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
PENDING_RESTART="$CONFIG_DIR/restart.pending"
STATE_FILE="$CONFIG_DIR/state.json"
# 本机自签 https：让 Node/Pi 信任 $CONFIG_DIR/tls/cert.pem
if [ -f "$CONFIG_DIR/tls/cert.pem" ]; then
  export NODE_EXTRA_CA_CERTS="$CONFIG_DIR/tls/cert.pem"
fi

while true; do
  echo "Starting Pi with provider 'chen', model '尘', thinking '${THINKING}' ..."
  # Not 'exec': the EXIT trap should stop the background llama-server we started.
  set +e
  pi --provider chen --model "尘" --thinking "$THINKING" --session-dir "$SESSION_DIR" "$@"
  pi_rc=$?
  set -e

  # Did the extension ask for a restart (ctx/threads changed)?  Keep the session file.
  if [ -f "$PENDING_RESTART" ] && command -v node >/dev/null 2>&1; then
    REQ_CTX="$(node -e 'try{const d=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));if(d.ctx)console.log(d.ctx)}catch(e){}' "$PENDING_RESTART" 2>/dev/null || true)"
    REQ_THREADS="$(node -e 'try{const d=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));if(d.threads)console.log(d.threads)}catch(e){}' "$PENDING_RESTART" 2>/dev/null || true)"
    if [ -n "$REQ_CTX" ] || [ -n "$REQ_THREADS" ]; then
      rm -f "$PENDING_RESTART"
      # clear one-shot restart markers
      if [ -f "$STATE_FILE" ] && command -v node >/dev/null 2>&1; then
        STATE_FILE="$STATE_FILE" node -e 'const fs=require("fs");try{const d=JSON.parse(fs.readFileSync(process.env.STATE_FILE,"utf8"));d.restartPending=false;delete d.restartReason;fs.writeFileSync(process.env.STATE_FILE,JSON.stringify(d,null,2)+"\n")}catch(e){}' 2>/dev/null || true
      fi
      N_CTX="${REQ_CTX:-$CHEN_CTX}"; N_THREADS="${REQ_THREADS:-$CHEN_THREADS}"
      echo "[chen] 上下文/线程已改为 ctx=${N_CTX} threads=${N_THREADS}，正在重启 llama-server（保留聊天记录）..."
      set +e
      CHEN_PORT="$CHEN_PORT" CHEN_CTX="$N_CTX" CHEN_THREADS="$N_THREADS" CHEN_MODEL="$MODEL"         CHEN_REQUIRE_AUTH="$AUTH_ENABLED" CHEN_MODEL_DIR="$MODEL_DIR" bash "$REPO_ROOT/termux/maestro.sh" restart "$N_CTX" "$N_THREADS"
      mrc2=$?
      set -e
      if [ "$mrc2" = "0" ] || [ "$mrc2" = "2" ]; then
        CHEN_CTX="$(json_state_get ctx "$N_CTX")"
        CHEN_THREADS="$(json_state_get threads "$N_THREADS")"
        FALLBACK_MSG="$(json_state_get fallbackNotice "")"
        sync_pi_context "$CHEN_CTX" # after restart
        if [ "$mrc2" = "2" ] && [ -n "$FALLBACK_MSG" ]; then
          echo "[提示] $FALLBACK_MSG"
          echo "[提示] 你可以用 /ctx 328000 再次尝试。"
        fi
        # Resume the SAME session file (chat history preserved)
        SESSION_FILE="$(node -e 'try{const d=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));if(d.resumeSession)console.log(d.resumeSession)}catch(e){}' "$STATE_FILE" 2>/dev/null || true)"
        # 旧 state.json 可能记录的是私有 sessions 路径；共享目录里有同名文件就用共享路径
        if [ -n "$SESSION_FILE" ] && [ ! -f "$SESSION_FILE" ] && [ -f "$SESSION_DIR/${SESSION_FILE##*/}" ]; then
          SESSION_FILE="$SESSION_DIR/${SESSION_FILE##*/}"
        fi
        if [ -n "$SESSION_FILE" ] && [ -f "$SESSION_FILE" ]; then
          echo "[chen] 重新进入 Pi（恢复会话）..."
          set +e
          pi --provider chen --model "尘" --thinking "$THINKING" --session-dir "$SESSION_DIR" --session "$SESSION_FILE"
          pi_rc=$?
          set -e
          continue
        else
          echo "[chen] 找不到会话文件，使用新会话继续。"
          continue
        fi
      else
        echo "[ERROR] 重启 llama-server 失败，保持退出。" >&2
        exit 1
      fi
    fi
  fi
  exit "$pi_rc"
done

