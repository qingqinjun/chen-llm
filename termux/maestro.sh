#!/data/data/com.termux/files/usr/bin/bash
# ============================================================================
# 尘 (Chen) — llama-server 启停管理（含上下文/线程回退）
#
#   maestro.sh start [ctx] [threads]   start llama-server (fallback on failure)
#   maestro.sh restart [ctx] [threads] restart with new settings (keeps session file)
#   maestro.sh stop                    stop llama-server
#   maestro.sh status                  print health + effective ctx/threads
#
# State (all under $HOME/.config/chen, mode 600):
#   state.json     ctx, threads, lastGoodCtx, lastGoodThreads, resumeSession ...
#   chen.env       CHEN_CTX=... CHEN_THREADS=... CHEN_PORT=... (read by Pi extension)
#   llama-server.pid
#
# Fallback: if the server fails to start or runs out of memory with the
# requested ctx, retry with 16384, then with the last known-good value.
# ============================================================================
set -euo pipefail

HOME_DIR="${HOME:-/data/data/com.termux/files/home}"
CONFIG_DIR="$HOME_DIR/.config/chen"
DEFAULT_CTX=328000
DEFAULT_THREADS=2
FALLBACK_CTX=16384

if [ -z "${REPO_ROOT:-}" ]; then
  REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi
mkdir -p "$CONFIG_DIR"
[ -f "$CONFIG_DIR/state.json" ] || printf '{}\n' > "$CONFIG_DIR/state.json"

CHEN_PORT="${CHEN_PORT:-$(cat "$CONFIG_DIR/port" 2>/dev/null || echo 8080)}"
MODEL_DIR="${CHEN_MODEL_DIR:-/storage/emulated/0/AI模型}"

find_model() {
  if [ -n "${CHEN_MODEL:-}" ] && [ -f "$CHEN_MODEL" ]; then printf '%s' "$CHEN_MODEL"; return 0; fi
  if [ -n "${1:-}" ] && [ -f "$1" ]; then printf '%s' "$1"; return 0; fi
  local p
  # 1) 优先「尘-基座试用」目录（当前使用版）；显式排除备份目录，避免 sort 后备份排在前面被选中
  p="$(find "$MODEL_DIR" -type f \( -iname '*chen*.gguf' -o -iname '*尘*.gguf' \) 2>/dev/null \
       | grep -v '/尘-基座备份/' | grep -E '/尘-基座试用/' | sort -r | head -n 1 || true)"
  # 2) 其次：名字带 chen/尘 的模型（仍排除备份）
  [ -n "$p" ] || p="$(find "$MODEL_DIR" -type f \( -iname '*chen*.gguf' -o -iname '*尘*.gguf' \) 2>/dev/null \
       | grep -v '/尘-基座备份/' | sort -r | head -n 1 || true)"
  # 3) 最后兜底：任意 gguf（仍排除备份）
  [ -n "$p" ] || p="$(find "$MODEL_DIR" -type f -iname '*.gguf' 2>/dev/null \
       | grep -v '/尘-基座备份/' | sort -r | head -n 1 || true)"
  printf '%s' "$p"
}

find_llama() {
  local b="${CHEN_LLAMA_SERVER:-${LLAMA_SERVER:-}}"
  if [ -z "$b" ] && [ -f "$CONFIG_DIR/llama-server-path" ]; then b="$(cat "$CONFIG_DIR/llama-server-path" 2>/dev/null || true)"; fi
  if [ -z "$b" ]; then b="$(command -v llama-server 2>/dev/null || true)"; fi
  printf '%s' "$b"
}

# ---- URL 后缀（随机 8 位字母数字）与 HTTPS（与 chen.sh / start.sh / Pi 扩展共用）----
URL_CFG="$CONFIG_DIR/url.json"
TLS_DIR="$CONFIG_DIR/tls"
if [ ! -s "$TLS_DIR/key.pem" ] || [ ! -s "$TLS_DIR/cert.pem" ]; then
  _root="${CHEN_REPO_ROOT:-}"
  [ -n "$_root" ] || _root="$(cat "$CONFIG_DIR/repo-root" 2>/dev/null || true)"
  for _t in "$_root/termux/ensure-tls.sh" "/storage/emulated/0/AI模型/chen-llm/termux/ensure-tls.sh" "/sdcard/AI模型/chen-llm/termux/ensure-tls.sh"; do
    [ -f "$_t" ] && bash "$_t" "$TLS_DIR" >/dev/null 2>&1 && break
  done
fi
ensure_url_suffix() {
  if [ -n "${CHEN_URL_SUFFIX:-}" ]; then printf '%s' "$CHEN_URL_SUFFIX"; return 0; fi
  CHEN_URL_CFG="$URL_CFG" node -e '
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
  ' 2>/dev/null
}
get_public_base() {
  CHEN_URL_CFG="$URL_CFG" node -e 'const fs=require("fs");try{const d=JSON.parse(fs.readFileSync(process.env.CHEN_URL_CFG,"utf8"));process.stdout.write(d.public_base||"")}catch(e){}' 2>/dev/null || true
}
url_scheme() { if [ -f "$TLS_DIR/key.pem" ] && [ -f "$TLS_DIR/cert.pem" ]; then echo https; else echo http; fi; }
api_prefix() { printf '/%s' "$(ensure_url_suffix)"; }

healthy() {
  local scheme prefix curl_tls=() curl_auth=()
  scheme="$(url_scheme)"; prefix="$(api_prefix)"
  [ "$scheme" = "https" ] && curl_tls=(-k)
  if [ "${CHEN_REQUIRE_AUTH:-1}" = "1" ] && [ -s "$CONFIG_DIR/api-keys.bare.txt" ]; then
    curl_auth=(-H "Authorization: Bearer $(head -n 1 "$CONFIG_DIR/api-keys.bare.txt" 2>/dev/null || true)")
  fi
  curl -fsS "${curl_tls[@]}" "${curl_auth[@]}" --max-time 2 "$scheme://127.0.0.1:${CHEN_PORT}${prefix}/health" 2>/dev/null | grep -q '"ok"'
}

json_get() { node -e 'const fs=require("fs");try{const d=JSON.parse(fs.readFileSync(process.argv[1],"utf8"));const v=d[process.argv[2]];if(v!==undefined&&v!==null)console.log(v)}catch(e){}' "$CONFIG_DIR/state.json" "$1" 2>/dev/null || true; }
json_set() {
  # json_set key value [key value ...]; numbers if numeric
  STATE_FILE="$CONFIG_DIR/state.json" node -e '
    const fs=require("fs");const f=process.env.STATE_FILE;
    let d={};try{d=JSON.parse(fs.readFileSync(f,"utf8"))||{}}catch(e){}
    for(let i=2;i<process.argv.length;i+=2){let v=process.argv[i+1];if(v===""||v===undefined){delete d[process.argv[i]]}else{d[process.argv[i]]=/^-?[0-9]+$/.test(v)?Number(v):v}}
    fs.writeFileSync(f,JSON.stringify(d,null,2)+"\n",{mode:0o600});fs.chmodSync(f,0o600);
  ' _ "$@"
}
write_env() {
  # chen.env: exported in start.sh before launching Pi
  cat > "$CONFIG_DIR/chen.env" <<EOF
CHEN_CTX=$1
CHEN_THREADS=$2
CHEN_PORT=$CHEN_PORT
EOF
  chmod 600 "$CONFIG_DIR/chen.env" 2>/dev/null || true
}

build_auth_args() {
  AUTH_ARGS=()
  if [ "${CHEN_REQUIRE_AUTH:-1}" = "1" ]; then
    mkdir -p "$CONFIG_DIR"
    if [ ! -s "$CONFIG_DIR/api-keys.txt" ]; then
      local k
      if command -v openssl >/dev/null 2>&1; then k="$(openssl rand -hex 24)"; else k="$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')"; fi
      printf 'default %s\n' "$k" > "$CONFIG_DIR/api-keys.txt"
      chmod 600 "$CONFIG_DIR/api-keys.txt" 2>/dev/null || true
      echo "已自动创建 API key「default」：$k" >&2
    fi
    awk 'NF >= 2 && $1 !~ /^#/ {print $2}' "$CONFIG_DIR/api-keys.txt" > "$CONFIG_DIR/api-keys.bare.txt" 2>/dev/null || true
    chmod 600 "$CONFIG_DIR/api-keys.bare.txt" 2>/dev/null || true
    [ -s "$CONFIG_DIR/api-keys.bare.txt" ] && AUTH_ARGS=(--api-key-file "$CONFIG_DIR/api-keys.bare.txt")
  fi
}

stop_server() {
  local pf="$CONFIG_DIR/llama-server.pid"
  if [ -f "$pf" ]; then
    local pid; pid="$(cat "$pf" 2>/dev/null || true)"
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      for _ in $(seq 1 20); do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
      kill -0 "$pid" 2>/dev/null && kill -9 "$pid" 2>/dev/null || true
    fi
    rm -f "$pf"
  fi
  # bring down any llama-server listening on our port (best effort)
  pkill -f "llama-server.*--port ${CHEN_PORT}( |$)" 2>/dev/null || true
  for _ in $(seq 1 20); do healthy || break; sleep 0.5; done
}

try_start() {
  # try_start ctx threads -> 0 if healthy
  local ctx="$1" threads="$2" model="$3" bin="$4" log="$CONFIG_DIR/llama-server.log"
  # memory guard: if we know all cores + the model, avoid absurd settings; otherwise try anyway
  local scheme prefix tls_args=()
  scheme="$(url_scheme)"; prefix="$(api_prefix)"
  if [ "$scheme" = "https" ]; then tls_args=(--ssl-key-file "$TLS_DIR/key.pem" --ssl-cert-file "$TLS_DIR/cert.pem"); fi
  "$bin" \
    --model "$model" \
    --alias "尘" \
    --api-prefix "$prefix" \
    --host 127.0.0.1 --port "$CHEN_PORT" \
    "${tls_args[@]}" \
    --ctx-size "$ctx" \
    --parallel 1 \
    --threads "$threads" --threads-batch "$threads" \
    --cache-type-k "${CHEN_KV_TYPE:-q4_0}" --cache-type-v "${CHEN_KV_TYPE:-q4_0}" \
    --jinja \
    --reasoning off \
    --no-reasoning-preserve \
    --flash-attn on \
    "${AUTH_ARGS[@]}" \
    --no-warmup \
    >> "$log" 2>&1 &
  local spid=$!
  echo "$spid" > "$CONFIG_DIR/llama-server.pid"
  local ready=0
  for _ in $(seq 1 180); do
    if ! kill -0 "$spid" 2>/dev/null; then
      if grep -qE "failed to fit|unable to fit|out of memory|bad_alloc|std::bad_alloc|abort" "$log" 2>/dev/null; then echo "[maestro] 内存不足或参数过大：ctx=$ctx threads=$threads" >&2; fi
      return 1
    fi
    if healthy; then ready=1; break; fi
    sleep 1
  done
  [ "$ready" = "1" ] || { echo "[maestro] 启动超时：ctx=$ctx threads=$threads" >&2; return 1; }
  return 0
}

do_start() {
  local ctx="${1:-}" threads="${2:-}" model="${3:-}"
  ctx="${ctx:-$(json_get requestedCtx)}"; threads="${threads:-$(json_get requestedThreads)}"
  ctx="${ctx:-${CHEN_CTX:-$(json_get ctx)}}"; threads="${threads:-${CHEN_THREADS:-$(json_get threads)}}"
  ctx="${ctx:-$DEFAULT_CTX}"; threads="${threads:-$DEFAULT_THREADS}"
  local bin; bin="$(find_llama)"
  if [ -z "$bin" ] || [ ! -x "$bin" ]; then echo "[maestro] 找不到 llama-server，请先运行 termux/deploy.sh" >&2; return 1; fi
  local libdir; libdir="$(dirname "$bin")"
  if ls "$libdir"/libllama*.so* >/dev/null 2>&1; then export LD_LIBRARY_PATH="$libdir${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"; fi
  model="${model:-$(find_model)}"
  if [ -z "$model" ] || [ ! -f "$model" ]; then echo "[maestro] 找不到 GGUF 模型文件" >&2; return 1; fi
  build_auth_args
  if healthy; then
    local hctx scheme0 prefix0 curl_tls0=()
    scheme0="$(url_scheme)"; prefix0="$(api_prefix)"
    [ "$scheme0" = "https" ] && curl_tls0=(-k)
    hctx="$(curl -fsSk "${curl_tls0[@]}" --max-time 2 "$scheme0://127.0.0.1:${CHEN_PORT}${prefix0}/props" 2>/dev/null | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const d=JSON.parse(s);console.log(d.default_generation_settings?.n_ctx||"")}catch(e){}})' 2>/dev/null || true)"
    if [ -n "$hctx" ] && [ "$hctx" != "$ctx" ]; then
      echo "[maestro] 端口 $CHEN_PORT 上已有服务 (ctx=$hctx)，重启为请求的 ctx=$ctx ..."
      stop_server
    else
      echo "[maestro] 端口 $CHEN_PORT 上已有服务，复用。"
      write_env "$ctx" "$threads"
      json_set ctx "$ctx" threads "$threads"
      return 0
    fi
  fi
  stop_server
  local scheme1 prefix1
  scheme1="$(url_scheme)"; prefix1="$(api_prefix)"
  echo "[maestro] 启动 llama-server：ctx=$ctx threads=$threads  URL=${scheme1}://127.0.0.1:${CHEN_PORT}${prefix1}"
  local pub1; pub1="$(get_public_base)"; [ -n "$pub1" ] && echo "[maestro] 公网 URL：${pub1%/}${prefix1}"
  if try_start "$ctx" "$threads" "$model" "$bin"; then
    write_env "$ctx" "$threads"
    json_set ctx "$ctx" threads "$threads" lastGoodCtx "$ctx" lastGoodThreads "$threads"
    return 0
  fi
  echo "[maestro] 启动失败（可能内存不足）：自动回退 ..." >&2
  local lastgood; lastgood="$(json_get lastGoodCtx)"; local lastgood_t; lastgood_t="$(json_get lastGoodThreads)"
  local candidates=("$FALLBACK_CTX")
  if [ -n "$lastgood" ] && [ "$lastgood" != "$FALLBACK_CTX" ] && [ -n "$lastgood" ]; then candidates+=("$lastgood"); fi
  local c t=${lastgood_t:-$threads}
  for c in "${candidates[@]}"; do
    stop_server
    echo "[maestro] 回退到 ctx=$c threads=$t ..." >&2
    if try_start "$c" "$t" "$model" "$bin"; then
      write_env "$c" "$t"
      json_set ctx "$c" threads "$t" lastGoodCtx "$c" lastGoodThreads "$t" fallbackNotice "⚠ 启动失败或内存不足，已自动退回上下文 ${c}（上一次可用：${lastgood:-无}）"
      return 2   # 2 = started with fallback
    fi
  done
  echo "[maestro] 仍然启动失败，请检查内存和 $CONFIG_DIR/llama-server.log" >&2
  return 1
}

cmd="${1:-start}"; shift || true
case "$cmd" in
  start|restart) do_start "$@"; rc=$?; exit $rc ;;
  stop) stop_server; echo "[maestro] llama-server 已停止"; exit 0 ;;
  status)
    if healthy; then
      hctx="$(curl -fsS --max-time 2 "http://127.0.0.1:${CHEN_PORT}/health" >/dev/null && curl -fsS --max-time 2 "http://127.0.0.1:${CHEN_PORT}/props" 2>/dev/null | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const d=JSON.parse(s);console.log(d.default_generation_settings?.n_ctx||"")}catch(e){}})' 2>/dev/null || true)"
      local s0 p0
      s0="$(url_scheme)"; p0="$(api_prefix)"
      echo "llama-server: 运行中 ${s0}://127.0.0.1:${CHEN_PORT}${p0} ctx=${hctx:-?} threads=$(json_get threads || echo "${DEFAULT_THREADS}")"
    else
      echo "llama-server: 未运行 (端口 ${CHEN_PORT})"
    fi
    exit 0 ;;
  *) echo "用法: maestro.sh start|restart|stop|status [ctx] [threads]"; exit 2 ;;
esac
