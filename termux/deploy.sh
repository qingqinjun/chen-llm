#!/data/data/com.termux/files/usr/bin/bash
# ============================================================================
# 尘 (Chen) — Termux deploy script
#
# What it does (run inside the Termux app, NOT in a Linux proot/Ubuntu shell):
#   1. installs Node.js, llama-cpp (if available), git, curl
#   2. installs Pi: @earendil-works/pi-coding-agent (pinned, default 1.10.0)
#   3. checks whether llama-server/libllama supports the spark2_5 architecture;
#      if not, builds the latest llama.cpp from source with cmake + clang
#   4. backs up ~/.pi/agent/models.json (if present) and writes/updates the
#      local provider "chen" pointing at http://127.0.0.1:8080/v1
#
# Environment overrides:
#   CHEN_MODEL_DIR=/storage/emulated/0/AI模型  where the GGUF model lives (also created here)
#   CHEN_PORT=8080                         local llama-server port
#   CHEN_PI_CONTEXT=1000000                contextWindow written to models.json
#   CHEN_PI_MAX_TOKENS=300000              maxTokens written to models.json
#   PI_VERSION=1.10.0                      version of Pi to install
#   PI_CODING_AGENT_DIR=$HOME/.pi/agent    Pi agent directory
#   LLAMA_SERVER=/path/to/llama-server     existing binary to try first
#   LLAMA_SRC=$HOME/.local/src/llama.cpp   source directory for the fallback build
#   CHEN_NO_PULL=1                         skip git pull (offline/one-line pipe)
#   CHEN_REPO_URL=https://github.com/qingqinjun/chen-llm.git   install repo location
#   CHEN_TERMUX_PREFIX=/data/data/com.termux/files/usr   where chen is installed
#
# One-liner (inside Termux):
#   curl -fsSL https://raw.githubusercontent.com/qingqinjun/chen-llm/main/termux/install.sh | bash
#
#
# NOTE: this script has NOT been run on a real Termux phone in this project.
#       It was checked for shell syntax and the config shape was checked against
#       Pi 1.10.0 documentation; treat it as a reviewed starting point and read
#       any error messages carefully. See docs/termux.md for the test-status table.
# ============================================================================
set -euo pipefail

if [ -z "${PREFIX:-}" ] || [[ "${PREFIX}" != *com.termux* ]]; then
  echo "[ERROR] Run this inside the Termux app (Termux sets PREFIX to .../com.termux/files/usr)." >&2
  printf 'Use the one-liner from Termux instead: curl -fsSL %s/termux/install.sh | bash\n' \
    "https://raw.githubusercontent.com/qingqinjun/chen-llm/main" >&2
  exit 1
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# 启动代码统一放公有文件夹；$PREFIX/bin/chen 只装转发入口，方便在手机上直接改启动路径。
PUBLIC_REPO="${CHEN_PUBLIC_REPO:-/storage/emulated/0/AI模型/chen-llm}"
RUNTIME_REPO="$PUBLIC_REPO"
if [ ! -f "$RUNTIME_REPO/termux/chen.sh" ]; then RUNTIME_REPO="$REPO_ROOT"; fi
CHEN_CODE_LAUNCHER="${CHEN_CODE_LAUNCHER:-/storage/emulated/0/AI模型/06_模型/尘-基座试用/chen-code.sh}"
# When re-running on an existing clone, pull the latest. Skip if offline/disabled.
if [ "${CHEN_NO_PULL:-0}" != "1" ] && [ -d "$REPO_ROOT/.git" ] && command -v git >/dev/null 2>&1; then
  ( cd "$REPO_ROOT" && git pull --quiet --ff-only ) || echo "[warn] git pull failed; continuing with local version"
fi
CHEN_PORT="${CHEN_PORT:-8080}"
PI_VERSION="${PI_VERSION:-1.10.0}"
CHEN_PI_CONTEXT="${CHEN_PI_CONTEXT:-1000000}"
CHEN_DEFAULT_CTX="${CHEN_DEFAULT_CTX:-328000}"
CHEN_DEFAULT_THREADS="${CHEN_DEFAULT_THREADS:-2}"
CHEN_PI_MAX_TOKENS="${CHEN_PI_MAX_TOKENS:-300000}"
AGENT_DIR="${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}"
CONFIG_DIR="$HOME/.config/chen"
mkdir -p "$CONFIG_DIR"
# Model folder: shortcuts (chen/start.sh/maestro.sh) look for *.gguf here.
MODEL_DIR="${CHEN_MODEL_DIR:-/storage/emulated/0/AI模型}"
if ! mkdir -p "$MODEL_DIR" 2>/dev/null; then
  echo "[warn] 无法创建模型目录 $MODEL_DIR（请先运行 termux-setup-storage 授权存储访问）" >&2
fi
# Optional post-deploy launch when called from termux/install.sh (--from-install).
FROM_INSTALL=0
for a in "$@"; do [ "$a" = "--from-install" ] && FROM_INSTALL=1; done
LLAMA_SRC="${LLAMA_SRC:-$HOME/.local/src/llama.cpp}"

# ---- helpers ---------------------------------------------------------------
supports_spark() {
  local bin="$1" d f
  [ -n "$bin" ] && [ -x "$bin" ] || return 1
  if grep -aq "spark2_5" "$bin" 2>/dev/null; then return 0; fi
  d="$(dirname "$bin")"
  for f in "$d"/libllama*.so* "${PREFIX}"/lib/libllama*.so*; do
    [ -f "$f" ] || continue
    if grep -aq "spark2_5" "$f" 2>/dev/null; then return 0; fi
  done
  return 1
}

build_latest_llama() {
  echo "==> Building latest llama.cpp from source (fallback)"
  pkg install -y git cmake make clang
  if [ ! -d "$LLAMA_SRC/.git" ]; then
    mkdir -p "$(dirname "$LLAMA_SRC")"
    git clone --depth 1 https://github.com/ggml-org/llama.cpp.git "$LLAMA_SRC"
  else
    git -C "$LLAMA_SRC" fetch --depth 1 origin master
    git -C "$LLAMA_SRC" reset --hard FETCH_HEAD
  fi
  cmake -S "$LLAMA_SRC" -B "$LLAMA_SRC/build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DGGML_NATIVE=ON \
    -DLLAMA_CURL=OFF \
    -DLLAMA_BUILD_TESTS=OFF \
    -DLLAMA_BUILD_EXAMPLES=OFF
  cmake --build "$LLAMA_SRC/build" --target llama-server -j"$(nproc 2>/dev/null || echo 4)"
  LLAMA_BIN="$LLAMA_SRC/build/bin/llama-server"
  if [ ! -x "$LLAMA_BIN" ]; then
    echo "[ERROR] Build finished but $LLAMA_BIN is missing." >&2
    exit 1
  fi
}

# ---- 1. base packages ------------------------------------------------------
echo "==> [1/4] Installing Node.js, curl, git, fd, ripgrep (and llama-cpp if available)"
pkg install -y nodejs curl git fd ripgrep
# `llama-cpp` may be unavailable or older in the current repo; failure is OK,
# the support check below will fall back to building latest llama.cpp.
pkg install -y llama-cpp || echo "[warn] pkg install llama-cpp failed; will check/build from source"

if ! command -v node >/dev/null 2>&1; then
  echo "[ERROR] Node.js was not installed. Run 'pkg update && pkg install nodejs' and retry." >&2
  exit 1
fi
if ! node -e 'const p=process.versions.node.split(".").map(Number); process.exit(p[0]<22 || (p[0]===22 && p[1]<19) ? 1 : 0)'; then
  echo "[ERROR] Pi requires Node.js >= 22.19, found $(node -v)." >&2
  echo "        Try: pkg update && pkg upgrade nodejs   (or pkg install nodejs-lts)" >&2
  exit 1
fi
echo "    Node $(node -v), npm $(npm -v 2>/dev/null || echo '?')"

# ---- 2. Pi coding agent ----------------------------------------------------
echo "==> [2/4] Installing Pi @earendil-works/pi-coding-agent@${PI_VERSION}"
npm install -g --ignore-scripts "@earendil-works/pi-coding-agent@${PI_VERSION}"
if ! command -v pi >/dev/null 2>&1; then
  echo "[ERROR] 'pi' was not found in PATH after npm install." >&2
  exit 1
fi
echo "    pi: $(command -v pi)"
pi --version || true

# ---- 3. llama.cpp + Spark X2.6 support ------------------------------------
echo "==> [3/4] Checking llama.cpp support for spark2_5"
LLAMA_BIN="${LLAMA_SERVER:-}"
if [ -z "$LLAMA_BIN" ]; then
  LLAMA_BIN="$(command -v llama-server 2>/dev/null || true)"
fi
if [ -n "$LLAMA_BIN" ] && supports_spark "$LLAMA_BIN"; then
  echo "    OK: $LLAMA_BIN contains spark2_5 support"
else
  echo "    Installed llama.cpp is missing or has no spark2_5 support."
  build_latest_llama
  if ! supports_spark "$LLAMA_BIN"; then
    echo "[ERROR] Newly built llama-server still lacks spark2_5 support." >&2
    echo "        Check llama.cpp upstream status for Spark-X2.6 architecture support." >&2
    exit 1
  fi
  echo "    Built: $LLAMA_BIN"
fi
mkdir -p "$CONFIG_DIR"
printf '%s\n' "$LLAMA_BIN" > "$CONFIG_DIR/llama-server-path"
printf '%s\n' "$CHEN_PORT" > "$CONFIG_DIR/port"
printf '%s\n' "$AGENT_DIR" > "$CONFIG_DIR/pi-agent-dir"
# 启动代码统一在公有文件夹；清理旧版复制到私有目录的 maestro.sh 副本
rm -f "$CONFIG_DIR/maestro.sh" 2>/dev/null || true

# ---- 4. Pi models.json -----------------------------------------------------
echo "==> [4/4] Writing Pi models.json (provider 'chen', model '尘')"
mkdir -p "$AGENT_DIR"
# Ensure at least one API key exists.  llama-server is started with
# --api-key-file by default (strong key check), and Pi reads the same key file.
KEYS_FILE="$CONFIG_DIR/api-keys.txt"
if [ ! -s "$KEYS_FILE" ]; then
  if command -v openssl >/dev/null 2>&1; then KEY="$(openssl rand -hex 24)"; else KEY="$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')"; fi
  printf 'default %s\n' "$KEY" > "$KEYS_FILE"
  chmod 600 "$KEYS_FILE" 2>/dev/null || true
  echo "    Created default API key: $KEY"
  echo "    (use it as the API key for Cherry Studio; create more with /create-key <name>)"
fi
MODELS_FILE="$AGENT_DIR/models.json"
if [ -f "$MODELS_FILE" ]; then
  BACKUP="${MODELS_FILE}.bak.$(date +%Y%m%d-%H%M%S)"
  cp "$MODELS_FILE" "$BACKUP"
  echo "    Existing models.json backed up to: $BACKUP"
fi

# ---- URL 后缀与 HTTPS 证书（与 chen.sh/maestro.sh/start.sh/Pi 扩展共用）----
mkdir -p "$CONFIG_DIR/tls"
bash "$REPO_ROOT/termux/ensure-tls.sh" "$CONFIG_DIR/tls" >/dev/null 2>&1 || true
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
' 2>/dev/null || true
CHEN_URL_SUFFIX="$(CHEN_URL_CFG="$CONFIG_DIR/url.json" node -e 'const fs=require("fs");try{process.stdout.write(JSON.parse(fs.readFileSync(process.env.CHEN_URL_CFG,"utf8")).suffix||"")}catch(e){}' 2>/dev/null || true)"
if [ -f "$CONFIG_DIR/tls/key.pem" ] && [ -f "$CONFIG_DIR/tls/cert.pem" ]; then CHEN_URL_PREFIX_SCHEME="https"; else CHEN_URL_PREFIX_SCHEME="http"; fi

MODELS_FILE="$MODELS_FILE" CHEN_PORT="$CHEN_PORT" \
CHEN_PI_CONTEXT="$CHEN_PI_CONTEXT" CHEN_PI_MAX_TOKENS="$CHEN_PI_MAX_TOKENS" \
CHEN_KEYS_FILE="$KEYS_FILE" CHEN_URL_SUFFIX="$CHEN_URL_SUFFIX" CHEN_URL_PREFIX_SCHEME="$CHEN_URL_PREFIX_SCHEME" \
node <<'NODE'
const fs = require('fs');
const file = process.env.MODELS_FILE;
const port = String(process.env.CHEN_PORT || '8080');
const contextWindow = Number(process.env.CHEN_PI_CONTEXT || '1000000');
const maxTokens = Number(process.env.CHEN_PI_MAX_TOKENS || '300000');
const keysFile = process.env.CHEN_KEYS_FILE || '';
const keyCmd = keysFile ? `!awk 'NF >= 2 {print $2; exit}' '${keysFile.replace(/'/g, "'\\''")}'` : '!awk \'NF >= 2 {print $2; exit}\' \"$HOME/.config/chen/api-keys.txt\"';

let data = { $schema: 'https://pi.dev/schemas/models.schema.json', providers: {} };
if (fs.existsSync(file)) {
  try {
    const old = JSON.parse(fs.readFileSync(file, 'utf8'));
    if (old && typeof old === 'object') data = old;
  } catch (e) {
    console.error('Existing models.json is not valid JSON; writing a fresh file (backup kept): ' + e.message);
  }
}
if (!data.providers || typeof data.providers !== 'object') data.providers = {};
if (!data.$schema) data.$schema = 'https://pi.dev/schemas/models.schema.json';

data.providers.chen = {
  name: '尘 (local llama.cpp)',
  baseUrl: `${process.env.CHEN_URL_PREFIX_SCHEME || 'http'}://127.0.0.1:${port}/${process.env.CHEN_URL_SUFFIX || ''}/v1`,
  api: 'openai-completions',
  apiKey: keyCmd,
  models: [
    {
      id: '尘',
      name: '尘',
      reasoning: true,
      contextWindow,
      maxTokens,
      // /thinking offers: off, low, high, max.
      // Spark's official chat template only accepts low/high, so max maps to high.
      thinkingLevelMap: {
        minimal: null,
        medium: null,
        xhigh: null,
        low: 'low',
        high: 'high',
        max: 'high'
      },
      compat: {
        thinkingFormat: 'chat-template',
        chatTemplateKwargs: {
          enable_thinking: { $var: 'thinking.enabled' },
          reasoning_effort: { $var: 'thinking.effort', omitWhenOff: true }
        },
        maxTokensField: 'max_tokens',
        supportsReasoningEffort: false
      }
    }
  ]
};

fs.writeFileSync(file, JSON.stringify(data, null, 2) + '\n');
console.log('    Wrote ' + file);
NODE

# ---- install the `chen` shortcut command + Pi extension + settings --------
mkdir -p "$PREFIX/bin"
CHEN_LAUNCHER="$PREFIX/bin/chen"
TERMUX_BASH="$PREFIX/bin/bash"
# 旧的 $PREFIX/bin/chen 是完整脚本私有副本；现在改成两行转发入口，
# 真正启动代码在公有文件夹 $RUNTIME_REPO/termux/chen.sh。
cat > "$CHEN_LAUNCHER" <<EOF
#!$TERMUX_BASH
# 启动代码已移到公有文件夹（方便直接修改启动路径）：
#   $RUNTIME_REPO/termux/chen.sh
exec "$TERMUX_BASH" "$RUNTIME_REPO/termux/chen.sh" "\$@"
EOF
chmod +x "$CHEN_LAUNCHER"
# chen code 同样只留转发入口，指向公有 chen-code.sh
CHEN_CODE_BIN="$PREFIX/bin/chen-code"
cat > "$CHEN_CODE_BIN" <<EOF
#!$TERMUX_BASH
# 启动代码已移到公有文件夹（方便直接修改启动路径）：
#   $CHEN_CODE_LAUNCHER
exec "$TERMUX_BASH" "$CHEN_CODE_LAUNCHER" "\$@"
EOF
chmod +x "$CHEN_CODE_BIN"
printf '%s\n' "$RUNTIME_REPO" > "$CONFIG_DIR/repo-root"
echo "    Shortcut installed: $CHEN_LAUNCHER -> $RUNTIME_REPO/termux/chen.sh (公有启动代码)"
echo "    chen code shortcut: $CHEN_CODE_BIN -> $CHEN_CODE_LAUNCHER"

# Pi extension: /exit and /create-key
mkdir -p "$AGENT_DIR/extensions"
if [ -f "$REPO_ROOT/termux/pi-extensions/chen-tools.ts" ]; then
  cp "$REPO_ROOT/termux/pi-extensions/chen-tools.ts" "$AGENT_DIR/extensions/chen-tools.ts"
  echo "    Pi extension installed: $AGENT_DIR/extensions/chen-tools.ts (/exit, /create-key)"
fi
# 同步 chen-code 公有部署目录里的共享插件（联网搜索 /search /fetch、视觉、人味写作）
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

# Pi settings: default provider/model and fast startup (thinking off).
# Merge into an existing settings.json instead of overwriting other keys.
SETTINGS_FILE="$AGENT_DIR/settings.json"
if [ -f "$SETTINGS_FILE" ]; then
  cp "$SETTINGS_FILE" "${SETTINGS_FILE}.bak.$(date +%Y%m%d-%H%M%S)"
fi
SETTINGS_FILE="$SETTINGS_FILE" node <<'NODE2'
const fs = require('fs');
const file = process.env.SETTINGS_FILE;
let s = {};
if (fs.existsSync(file)) {
  try { s = JSON.parse(fs.readFileSync(file, 'utf8')) || {}; } catch (e) { s = {}; }
}
s.defaultProvider = s.defaultProvider || 'chen';
s.defaultModel = s.defaultModel || '尘';
if (!s.defaultThinkingLevel) s.defaultThinkingLevel = 'off';
fs.writeFileSync(file, JSON.stringify(s, null, 2) + '\n');
NODE2
echo "    Pi settings: $SETTINGS_FILE (defaultProvider=chen, defaultModel=尘, defaultThinkingLevel=off)"

# Identity prompt: append to Pi's system prompt (does not overwrite user text).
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
  echo "    Identity prompt: $IDENTITY_DST (你是尘 / Chen)"
fi

echo
echo "Done."
DEFAULT_MODEL_CHECK="${CHEN_DEFAULT_MODEL:-/storage/emulated/0/AI模型/尘-v2-EQ轻代码写作-Q4_K_M.gguf}"
if [ -f "$DEFAULT_MODEL_CHECK" ]; then
  echo "  Model GGUF: $DEFAULT_MODEL_CHECK"
elif [ -d "$MODEL_DIR" ] && find "$MODEL_DIR" -maxdepth 3 -type f -iname '*.gguf' 2>/dev/null | grep -q .; then
  echo "  Model GGUF: found under $MODEL_DIR"
else
  echo "  Model GGUF: NOT found yet —— 把 GGUF（如 chen-Q4_K_M.gguf）放到："
  echo "              $DEFAULT_MODEL_CHECK"
  echo "              （或 $MODEL_DIR/ 下任意子目录；之后用 chen 启动）"
fi
echo "  Runtime:    $RUNTIME_REPO/termux/chen.sh (公有启动代码，改路径改这里)"
echo "  Pi:         Pi 1.10.0 includes built-in MCP support — no extra extension is required."
echo "              Add servers with 'pi mcp add ...' or ~/.pi/agent/mcp.json; see docs/mcp.md."
echo "  Notes:      models.json uses contextWindow=${CHEN_PI_CONTEXT}, maxTokens=${CHEN_PI_MAX_TOKENS};"
echo "  Commands:   /exit 退出并关闭 chen；/create-key <名字> 生成 API key（供 Cherry Studio 等使用）"
echo "              Pi has no separate max-input-token field (see docs/termux.md)."
echo "              llama-server context size defaults to 1048576 (1M) in start.sh (override CHEN_CTX)."
if [ "$FROM_INSTALL" = "1" ] && [ "${CHEN_NO_START:-0}" != "1" ]; then
  echo
  echo "==> 启动 尘 ..."
  # Use the installed shortcut so it is exercised too.
  exec "$PREFIX/bin/chen"
fi
