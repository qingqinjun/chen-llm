#!/data/data/com.termux/files/usr/bin/bash
# ============================================================================
# 尘 (Chen) — Termux one-liner installer
#
# Run inside the Termux app:
#   curl -fsSL https://raw.githubusercontent.com/qingqinjun/chen-llm/main/termux/install.sh | bash
#
# What it does:
#   1. installs git/curl if needed
#   2. clones (or updates) the repository to a local directory
#   3. creates the shared model folder (default /storage/emulated/0/AI模型)
#      and tells you where to put the GGUF
#   4. runs termux/deploy.sh (nodejs, llama-cpp, Pi, models.json, chen shortcut,
#      Pi extension) and then starts `chen`
#
# Environment:
#   CHEN_REPO_URL=https://github.com/qingqinjun/chen-llm.git
#   CHEN_REPO_DIR=$HOME/chen-llm          clone location
#   CHEN_MODEL_DIR=/storage/emulated/0/AI模型   where the GGUF model lives
#   CHEN_NO_START=1                       deploy only, do not start chen
#   CHEN_TERMUX_PREFIX=/data/data/com.termux/files/usr   where chen goes
# ============================================================================
set -euo pipefail

if [ -z "${PREFIX:-}" ] || [[ "${PREFIX}" != *com.termux* ]]; then
  echo "[ERROR] This one-liner is for the Termux app. In a Linux proot, clone the repo and run its termux/deploy.sh from a Termux shell instead." >&2
  exit 1
fi

REPO_URL="${CHEN_REPO_URL:-https://github.com/qingqinjun/chen-llm.git}"
REPO_DIR="${CHEN_REPO_DIR:-$HOME/chen-llm}"
MODEL_DIR="${CHEN_MODEL_DIR:-/storage/emulated/0/AI模型}"
NO_START="${CHEN_NO_START:-0}"

echo "==> [0/4] 检查 git / curl"
if ! command -v git >/dev/null 2>&1; then
  pkg install -y git
fi
if ! command -v curl >/dev/null 2>&1; then
  pkg install -y curl
fi

echo "==> [1/4] 拉取仓库 -> $REPO_DIR"
if [ -d "$REPO_DIR/.git" ]; then
  echo "    已存在，更新到最新"
  git -C "$REPO_DIR" fetch --depth 1 origin main || true
  git -C "$REPO_DIR" reset --hard origin/main || git -C "$REPO_DIR" pull --ff-only || true
else
  mkdir -p "$(dirname "$REPO_DIR")"
  git clone --depth 1 "$REPO_URL" "$REPO_DIR"
fi

if [ ! -f "$REPO_DIR/termux/deploy.sh" ]; then
  echo "[ERROR] $REPO_DIR/termux/deploy.sh 不存在，仓库内容不完整。" >&2
  exit 1
fi

echo "==> [2/4] 准备模型目录 -> $MODEL_DIR"
# Shortcuts (chen / start.sh / maestro.sh) look for *.gguf under this folder.
# It is shared storage: grant Termux access first if the mkdir fails.
if ! mkdir -p "$MODEL_DIR" 2>/dev/null; then
  echo "    无法创建 $MODEL_DIR —— 请先在 Termux 里运行 termux-setup-storage 授权存储访问，再重跑本脚本。"
  echo "    (现用目录: ${MODEL_DIR})"
fi
if [ -w "$MODEL_DIR" ] 2>/dev/null; then
  echo "    模型目录已就绪: $MODEL_DIR"
  # Friendly reminder: if no GGUF is there yet, show exactly where to drop it.
  if ! find "$MODEL_DIR" -maxdepth 3 -type f -iname '*.gguf' 2>/dev/null | grep -q .; then
    echo "    还没有找到 GGUF 模型文件。请下载「尘」的 GGUF（如 chen-Q4_K_M.gguf）放到："
    echo "      $MODEL_DIR/"
    echo "    也可以放任意子目录；模型文件较大、不随仓库下载。"
  fi
else
  echo "    目录暂不可写: $MODEL_DIR（缺少存储权限，或共享存储不可用）"
  echo "    请先在 Termux 里运行 termux-setup-storage，然后把 GGUF 放进: $MODEL_DIR/"
fi

echo "==> [3/4] 执行部署"
export CHEN_NO_PULL=1
export CHEN_MODEL_DIR="$MODEL_DIR"
if [ "$NO_START" = "1" ]; then
  CHEN_NO_START=1 bash "$REPO_DIR/termux/deploy.sh" --from-install
  echo "==> [4/4] 部署完成（CHEN_NO_START=1，未启动）。"
  echo "    把模型 GGUF 放进 $MODEL_DIR/ 之后，直接输入 chen 启动。"
  exit 0
fi
bash "$REPO_DIR/termux/deploy.sh" --from-install
# deploy.sh --from-install execs the installed `chen` shortcut, which starts the
# local server and opens Pi.  Nothing below runs on the normal path.
echo "==> chen 已退出。以后直接输入 chen 即可再次启动；/exit 可退出并关闭 chen。"
