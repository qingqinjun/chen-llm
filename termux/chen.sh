#!/data/data/com.termux/files/usr/bin/bash
# ============================================================================
# chen — shortcut command for 尘 (Chen)
#
#   chen                 start llama-server if needed, show info, enter Pi
#   chen --thinking off|low|high|max   (or CHEN_THINKING=...) startup thinking
#   chen --ctx N         override llama-server context size (CHEN_CTX, default 1048576 = 1M)
#   chen --port N        override local port (CHEN_PORT)
#   chen --model PATH    override GGUF path (CHEN_MODEL)
#   chen --keep-server   keep llama-server running after Pi exits
#   chen --create-key N  create/rotate API key NAME for external clients
#   chen --list-keys     list key names (not the secrets)
#   chen --kill-key N    remove API key NAME
#   chen --url           show current URL (8-char suffix)
#   chen --url-reset     reset URL suffix (random, not free input)
#   chen --exit          gracefully exit a running Pi via its /exit extension
#   chen --status        show local server / key status
#   chen --help
#
# Any other arguments are passed to `pi` after `--provider chen --model 尘`.
# 公有启动代码: /storage/emulated/0/AI模型/chen-llm/termux/chen.sh
# 安装后的 $PREFIX/bin/chen 只是两行转发入口，改路径直接改这个公有文件。
# ============================================================================
set -euo pipefail

HOME_DIR="${HOME:-/data/data/com.termux/files/home}"
CONFIG_DIR="$HOME_DIR/.config/chen"
KEYS_FILE="$CONFIG_DIR/api-keys.txt"
# Repo location: recorded by deploy.sh, or env override, or relative to this script.
if [ -f "$CONFIG_DIR/repo-root" ]; then
  REPO_ROOT="$(cat "$CONFIG_DIR/repo-root")"
elif [ -n "${CHEN_REPO_ROOT:-}" ]; then
  REPO_ROOT="$CHEN_REPO_ROOT"
elif [ -n "${BASH_SOURCE[0]:-}" ] && [ "${BASH_SOURCE[0]}" != "-" ] && [ -f "${BASH_SOURCE[0]}" ]; then
  REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
else
  REPO_ROOT="${PWD:-/}"
fi

# ---- 公有启动路径配置（改模型/入口路径只需改这里）--------------------------
DEFAULT_MODEL="${CHEN_DEFAULT_MODEL:-/storage/emulated/0/AI模型/06_模型/尘-v2/尘-v2-EQ轻代码写作-Q4_K_M.gguf}"
CHEN_CODE_LAUNCHER="${CHEN_CODE_LAUNCHER:-/storage/emulated/0/AI模型/06_模型/尘-基座试用/chen-code.sh}"

# chen code 子命令：直接交给公有 chen-code.sh（proot 和 Termux 共用）
if [ "${1:-}" = "code" ]; then
  shift
  if [ ! -f "$CHEN_CODE_LAUNCHER" ]; then
    echo "[chen] 找不到 chen code 启动脚本: $CHEN_CODE_LAUNCHER" >&2
    exit 1
  fi
  exec bash "$CHEN_CODE_LAUNCHER" "$@"
fi

# ---- option parsing ---------------------------------------------------------
PI_EXTRA=()
while [ $# -gt 0 ]; do
  case "$1" in
    --thinking) [ $# -ge 2 ] || { echo "chen: --thinking needs a value" >&2; exit 2; }; CHEN_THINKING="$2"; shift 2 ;;
    --ctx) [ $# -ge 2 ] || { echo "chen: --ctx needs a value" >&2; exit 2; }; CHEN_CTX="$2"; shift 2 ;;
    --port) [ $# -ge 2 ] || { echo "chen: --port needs a value" >&2; exit 2; }; CHEN_PORT="$2"; shift 2 ;;
    --model) [ $# -ge 2 ] || { echo "chen: --model needs a value" >&2; exit 2; }; CHEN_MODEL="$2"; shift 2 ;;
    --keep-server) CHEN_KEEP_SERVER=1; shift ;;
    --create-key) [ $# -ge 2 ] || { echo "chen: --create-key needs a name" >&2; exit 2; }; ACTION="create-key"; KEY_NAME="$2"; shift 2 ;;
    --list-keys) ACTION="list-keys"; shift ;;
    --kill-key) [ $# -ge 2 ] || { echo "chen: --kill-key needs a name" >&2; exit 2; }; ACTION="kill-key"; KEY_NAME="$2"; shift 2 ;;
    --url) ACTION="url"; shift ;;
    --url-reset) ACTION="url-reset"; shift ;;
    --exit) ACTION="exit"; shift ;;
    --status) ACTION="status"; shift ;;
    --help|-h) ACTION="help"; shift ;;
    *) PI_EXTRA+=("$1"); shift ;;
  esac
done
ACTION="${ACTION:-start}"

sanitize_key_name() {
  printf '%s' "$1" | tr -cs 'A-Za-z0-9_.-' '-' | sed 's/^-//; s/-$//' | cut -c1-64
}

new_key() {
  # 24 random bytes -> 48 hex chars
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 24
  else
    od -An -N24 -tx1 /dev/urandom | tr -d ' \n'
  fi
}

TLS_DIR="$CONFIG_DIR/tls"
ensure_tls() {
  [ -s "$TLS_DIR/key.pem" ] && [ -s "$TLS_DIR/cert.pem" ] && return 0
  local root="${CHEN_REPO_ROOT:-$(cat "$CONFIG_DIR/repo-root" 2>/dev/null || true)}"
  for t in "$root/termux/ensure-tls.sh" "/storage/emulated/0/AI模型/chen-llm/termux/ensure-tls.sh" "/sdcard/AI模型/chen-llm/termux/ensure-tls.sh"; do
    [ -f "$t" ] && bash "$t" "$TLS_DIR" >/dev/null 2>&1 && return 0
  done
  return 0
}
url_scheme() { if [ -f "$TLS_DIR/key.pem" ] && [ -f "$TLS_DIR/cert.pem" ]; then echo https; else echo http; fi; }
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
reset_url_suffix() {
  CHEN_URL_CFG="$CONFIG_DIR/url.json" node -e '
    const fs=require("fs"),crypto=require("crypto"),path=require("path");
    const p=process.env.CHEN_URL_CFG; let d={};
    try{d=JSON.parse(fs.readFileSync(p,"utf8"));}catch(e){}
    const a="ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";let s="";const b=crypto.randomBytes(8);
    for(let i=0;i<8;i++)s+=a[b[i]%a.length];
    d.suffix=s; fs.mkdirSync(path.dirname(p),{recursive:true});
    const t=p+".tmp~"; fs.writeFileSync(t,JSON.stringify(d,null,2)+"\n"); fs.chmodSync(t,0o600); fs.renameSync(t,p);
    process.stdout.write(s);
  ' 2>/dev/null || true
}
get_public_base() {
  CHEN_URL_CFG="$CONFIG_DIR/url.json" node -e 'const fs=require("fs");try{const d=JSON.parse(fs.readFileSync(process.env.CHEN_URL_CFG,"utf8"));process.stdout.write(d.public_base||"")}catch(e){}' 2>/dev/null || true
}

write_key_file() {
  # Lines are "<name> <key>".  llama-server --api-key-file wants bare keys,
  # so a derived bare-keys file is generated alongside as well.
  local file="$KEYS_FILE" name="$1" key="$2"
  mkdir -p "$CONFIG_DIR"
  touch "$file"
  chmod 600 "$file" 2>/dev/null || true
  local tmp="$file.tmp"
  # remove existing entry with the same name, then append
  awk -v n="$name" '$1 != n' "$file" > "$tmp" 2>/dev/null || true
  printf '%s %s\n' "$name" "$key" >> "$tmp"
  mv "$tmp" "$file"
  chmod 600 "$file" 2>/dev/null || true
  awk 'NF >= 2 && $1 !~ /^#/ {print $2}' "$file" > "$CONFIG_DIR/api-keys.bare.txt"
  chmod 600 "$CONFIG_DIR/api-keys.bare.txt" 2>/dev/null || true
}

case "$ACTION" in
  help)
    sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'
    exit 0 ;;
  create-key)
    NAME="$(sanitize_key_name "${KEY_NAME:-client}")"
    [ -n "$NAME" ] || NAME="client"
    KEY="$(new_key)"
    write_key_file "$NAME" "$KEY"
    echo "已创建/更新 API key「$NAME」："
    echo "  $KEY"
    ensure_tls
    URL_SUFFIX_C="$(ensure_url_suffix)"; URL_SCHEME_C="$(url_scheme)"; PUBLIC_BASE_C="$(get_public_base)"
    echo "客户端配置（Cherry Studio 等）："
    if [ -n "$PUBLIC_BASE_C" ]; then
      echo "  Base URL（API 地址）：${PUBLIC_BASE_C%/}/${URL_SUFFIX_C}/v1"
    else
      echo "  Base URL（API 地址）：${URL_SCHEME_C}://127.0.0.1:${CHEN_PORT:-8080}/${URL_SUFFIX_C}/v1"
    fi
    echo "  API Key：$KEY"
    echo "  模型 ID：尘"
    echo "  完整 URL：${URL_SCHEME_C}://127.0.0.1:${CHEN_PORT:-8080}/${URL_SUFFIX_C}"
    echo "已在 llama-server 运行且用 --api-key-file 启动时立即生效；否则请重启本地服务（/exit 后再次 chen）。"
    exit 0 ;;
  list-keys)
    if [ -s "$KEYS_FILE" ]; then
      echo "已保存的 API key（只显示名字）："
      awk 'NF >= 1 && $1 !~ /^#/ {print "  - " $1}' "$KEYS_FILE"
    else
      echo "还没有 API key。用 chen --create-key <名字> 创建。"
    fi
    exit 0 ;;
  kill-key)
    NAME="$(sanitize_key_name "${KEY_NAME:-}")"
    if [ -z "$NAME" ]; then echo "用法: chen --kill-key <名字>"; exit 2; fi
    if [ ! -s "$KEYS_FILE" ]; then echo "没有 API key 文件"; exit 1; fi
    awk -v n="$NAME" '$1 != n' "$KEYS_FILE" > "$KEYS_FILE.tmp" || true
    if cmp -s "$KEYS_FILE" "$KEYS_FILE.tmp" 2>/dev/null; then echo "没有名为「$NAME」的 key"; rm -f "$KEYS_FILE.tmp"; exit 1; fi
    mv "$KEYS_FILE.tmp" "$KEYS_FILE"; chmod 600 "$KEYS_FILE" 2>/dev/null || true
    awk 'NF >= 2 && $1 !~ /^#/ {print $2}' "$KEYS_FILE" > "$CONFIG_DIR/api-keys.bare.txt" 2>/dev/null || true
    echo "已清除 API key「$NAME」（重启 chen 后生效）"
    exit 0 ;;
  url)
    ensure_tls
    SUF="$(ensure_url_suffix)"; SCHEME="$(url_scheme)"; PUB="$(get_public_base)"
    echo "URL: ${SCHEME}://127.0.0.1:${CHEN_PORT:-8080}/${SUF}   (OpenAI: /${SUF}/v1)"
    [ -n "$PUB" ] && echo "公网 URL: ${PUB%/}/${SUF}   (OpenAI: ${PUB%/}/${SUF}/v1)"
    exit 0 ;;
  url-reset)
    ensure_tls
    NEW="$(reset_url_suffix)"; SCHEME="$(url_scheme)"
    echo "已重置 URL 后缀: $NEW"
    echo "  URL: ${SCHEME}://127.0.0.1:${CHEN_PORT:-8080}/${NEW}   (OpenAI: /${NEW}/v1)"
    echo "注意：正在运行的 llama-server 需要重启后使用新后缀。"
    exit 0 ;;
  status)
    PORT="${CHEN_PORT:-8080}"
    ensure_tls
    SUF_S="$(ensure_url_suffix)"; SCHEME_S="$(url_scheme)"
    if curl -fsSk --max-time 2 -H "Authorization: Bearer $(awk 'NF>=2{print $2; exit}' "$KEYS_FILE" 2>/dev/null || true)" "${SCHEME_S}://127.0.0.1:${PORT}/${SUF_S}/health" 2>/dev/null | grep -q '"ok"'; then
      echo "llama-server: 运行中 ${SCHEME_S}://127.0.0.1:${PORT}/${SUF_S}（/health ok）"
    else
      echo "llama-server: 未运行（或端口 ${PORT} 无响应）"
    fi
    echo "仓库目录: ${REPO_ROOT}"
    echo "配置目录: ${CONFIG_DIR}"
    if [ -f "$CONFIG_DIR/state.json" ]; then
      echo "状态: $(tr -d '\n' < "$CONFIG_DIR/state.json" | cut -c1-200)"
    fi
    exit 0 ;;
  exit)
    # Ask a running Pi to quit gracefully via its /exit extension command.
    PIDFILE="$CONFIG_DIR/pi.pid"
    if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
      kill -TERM "$(cat "$PIDFILE")" 2>/dev/null && echo "已请求退出 Pi（PID $(cat "$PIDFILE")）"
    else
      echo "没有正在运行的 Pi 进程记录（$PIDFILE）。请在 Pi 里直接输入 /exit。"
    fi
    exit 0 ;;
esac

# ---- start ----------------------------------------------------------------
if [ ! -d "$REPO_ROOT/termux" ]; then
  echo "[chen] 找不到仓库目录（REPO_ROOT=$REPO_ROOT）。请重新运行 termux/deploy.sh。" >&2
  exit 1
fi
if [ -n "${CHEN_THINKING:-}" ]; then
  export CHEN_THINKING
fi
# 默认模型路径：可用 --model 或 CHEN_MODEL 覆盖
export CHEN_MODEL="${CHEN_MODEL:-$DEFAULT_MODEL}"
if [ -n "${CHEN_CTX:-}" ]; then export CHEN_CTX; fi
if [ -n "${CHEN_PORT:-}" ]; then export CHEN_PORT; fi
if [ -n "${CHEN_KEEP_SERVER:-}" ]; then export CHEN_KEEP_SERVER; fi
# Run start.sh; it starts the server, prints the banner, and execs pi.
exec bash "$REPO_ROOT/termux/start.sh" -- "${PI_EXTRA[@]+"${PI_EXTRA[@]}"}"
