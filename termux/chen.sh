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
#   chen --exit          gracefully exit a running Pi via its /exit extension
#   chen --status        show local server / key status
#   chen --help
#
# Any other arguments are passed to `pi` after `--provider chen --model 尘`.
# Installed as $PREFIX/bin/chen by termux/deploy.sh (do not edit that copy).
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
    echo "客户端配置（Cherry Studio 等）："
    echo "  Base URL（API 地址）：http://127.0.0.1:${CHEN_PORT:-8080}/v1"
    echo "  API Key：$KEY"
    echo "  模型 ID：尘"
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
  status)
    PORT="${CHEN_PORT:-8080}"
    if curl -fsS --max-time 2 "http://127.0.0.1:${PORT}/health" 2>/dev/null | grep -q '"ok"'; then
      echo "llama-server: 运行中 http://127.0.0.1:${PORT}（/health ok）"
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
# Run start.sh; it starts the server, prints the banner, and execs pi.
exec bash "$REPO_ROOT/termux/start.sh" -- "${PI_EXTRA[@]+"${PI_EXTRA[@]}"}"
