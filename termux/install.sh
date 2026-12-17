#!/data/data/com.termux/files/usr/bin/bash
# ============================================================================
# 尘 (Chen) — Termux one-liner installer
#
# Run inside the Termux app:
#   curl -fsSL https://raw.githubusercontent.com/qingqinjun/chen-llm/main/termux/install.sh | bash
#
# What it does:
#   1. installs git if needed
#   2. clones (or updates) the repository to a local directory
#   3. runs termux/deploy.sh (nodejs, llama-cpp, Pi, models.json, chen shortcut,
#      Pi extension) and then starts `chen`
#
# Environment:
#   CHEN_REPO_URL=https://github.com/qingqinjun/chen-llm.git
#   CHEN_REPO_DIR=$HOME/chen-llm          clone location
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
NO_START="${CHEN_NO_START:-0}"

echo "==> [0/3] 检查 git"
if ! command -v git >/dev/null 2>&1; then
  pkg install -y git
fi
if ! command -v curl >/dev/null 2>&1; then
  pkg install -y curl
fi

echo "==> [1/3] 拉取仓库 -> $REPO_DIR"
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

echo "==> [2/3] 执行部署"
export CHEN_NO_PULL=1
if [ "$NO_START" = "1" ]; then
  CHEN_NO_START=1 bash "$REPO_DIR/termux/deploy.sh" --from-install
  echo "==> [3/3] 部署完成（CHEN_NO_START=1，未启动）。之后直接输入 chen 启动。"
  exit 0
fi
bash "$REPO_DIR/termux/deploy.sh" --from-install
# deploy.sh --from-install execs the installed `chen` shortcut, which starts the
# local server and opens Pi.  Nothing below runs on the normal path.
echo "==> chen 已退出。以后直接输入 chen 即可再次启动；/exit 可退出并关闭 chen。"
