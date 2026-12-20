#!/data/data/com.termux/files/usr/bin/bash
# ============================================================================
# 尘 (Chen) — Termux one-liner installer
#
# Run inside the Termux app:
#   curl -fsSL https://raw.githubusercontent.com/qingqinjun/chen-llm/main/termux/install.sh | bash
#
# What it does:
#   1. installs git/curl if needed
#   2. git pull 抓取更新 -> $REPO_DIR（已存在则 fetch+reset/pull，否则 clone）
#   3. creates the shared model folder (default /storage/emulated/0/AI模型)
#   4. 设置「尘」会话的公开盐（写入 ~/.config/chen/chat/user_salt.bin，600 权限）。
#      盐可用 CHEN_CHAT_SALT 提供，否则交互式隐藏输入；留空则跳过（后续自动随机生成）。
#      会话密码不会落盘：保存/恢复加密会话时再输入（由 Pi 的 /chat 处理，纯 Node 实现）。
#   5. runs termux/deploy.sh（nodejs、llama-cpp、Pi、models.json、chen 快捷命令、
#      Pi 扩展）——即「更新指令」；之后直接输入 chen 启动
#
# Environment:
#   CHEN_REPO_URL=https://github.com/qingqinjun/chen-llm.git
#   CHEN_REPO_DIR=$HOME/chen-llm          clone location
#   CHEN_MODEL_DIR=/storage/emulated/0/AI模型   where the GGUF model lives
#   CHEN_NO_START=1                       deploy only, do not start chen
#   CHEN_TERMUX_PREFIX=/data/data/com.termux/files/usr   where chen goes
#   CHEN_CHAT_SALT                        设置「尘」会话盐（不提供则交互输入）
# ============================================================================
set -euo pipefail

if [ -z "${PREFIX:-}" ] || [[ "${PREFIX}" != *com.termux* ]]; then
  echo "[ERROR] This one-liner is for the Termux app. In a Linux proot, clone the repo and run its termux/deploy.sh from a Termux shell instead." >&2
  exit 1
fi

REPO_URL="${CHEN_REPO_URL:-https://github.com/qingqinjun/chen-llm.git}"
PUBLIC_REPO_DEFAULT="/storage/emulated/0/AI模型/chen-llm"
if [ -n "${CHEN_REPO_DIR:-}" ]; then
  REPO_DIR="$CHEN_REPO_DIR"
elif [ -f "$PUBLIC_REPO_DEFAULT/termux/deploy.sh" ]; then
  REPO_DIR="$PUBLIC_REPO_DEFAULT"
else
  REPO_DIR="$HOME/chen-llm"
fi
MODEL_DIR="${CHEN_MODEL_DIR:-/storage/emulated/0/AI模型}"
DEFAULT_MODEL_CHECK="${CHEN_DEFAULT_MODEL:-/storage/emulated/0/AI模型/06_模型/尘-v2/尘-v2-EQ轻代码写作-Q4_K_M.gguf}"
NO_START="${CHEN_NO_START:-0}"
CHAT_SALT="${CHEN_CHAT_SALT:-}"

echo "==[0/5] 检查 git / curl"
if ! command -v git >/dev/null 2>&1; then
  pkg install -y git
fi
if ! command -v curl >/dev/null 2>&1; then
  pkg install -y curl
fi

echo "==[1/5] 使用仓库 -> $REPO_DIR"
if [ -d "$REPO_DIR/.git" ]; then
  if [ "$REPO_DIR" = "$PUBLIC_REPO_DEFAULT" ]; then
    echo "    使用公有仓库（保留本地启动路径修改，不自动 git reset）"
  else
    echo "    已存在，抓取最新"
    git -C "$REPO_DIR" fetch --depth 1 origin main || echo "    拉取最新失败（可能离线），使用本地版本"
    git -C "$REPO_DIR" reset --hard origin/main || git -C "$REPO_DIR" pull --ff-only || true
  fi
elif [ -d "$REPO_DIR" ]; then
  echo "    使用现有目录（非 git 仓库）: $REPO_DIR"
else
  mkdir -p "$(dirname "$REPO_DIR")"
  git clone --depth 1 "$REPO_URL" "$REPO_DIR"
fi

if [ ! -f "$REPO_DIR/termux/deploy.sh" ]; then
  echo "[ERROR] $REPO_DIR/termux/deploy.sh 不存在，仓库内容不完整。" >&2
  exit 1
fi

echo "==[2/5] 准备模型目录 -> $MODEL_DIR"
# Shortcuts (chen / start.sh / maestro.sh) look for *.gguf under this folder.
# It is shared storage: grant Termux access first if the mkdir fails.
if ! mkdir -p "$MODEL_DIR" 2>/dev/null; then
  echo "    无法创建 $MODEL_DIR —— 请先在 Termux 里运行 termux-setup-storage 授权存储访问，再重跑本脚本。"
  echo "    (现用目录: ${MODEL_DIR})"
fi
if [ -w "$MODEL_DIR" ] 2>/dev/null; then
  echo "    模型目录已就绪: $MODEL_DIR"
  # Friendly reminder: if no GGUF is there yet, show exactly where to drop it.
  if [ ! -f "$DEFAULT_MODEL_CHECK" ] && ! find "$MODEL_DIR" -maxdepth 3 -type f -iname '*.gguf' 2>/dev/null | grep -q .; then
    echo "    还没有找到 GGUF 模型文件。请下载「尘」的 GGUF（如 chen-Q4_K_M.gguf）放到："
    echo "      $MODEL_DIR/"
    echo "    也可以放任意子目录；模型文件较大、不随仓库下载。"
  else
    [ -f "$DEFAULT_MODEL_CHECK" ] && echo "    默认模型: $DEFAULT_MODEL_CHECK"
  fi
else
  echo "    目录暂不可写: $MODEL_DIR（缺少存储权限，或共享存储不可用）"
  echo "    请先在 Termux 里运行 termux-setup-storage，然后把 GGUF 放进: $MODEL_DIR/"
fi

# 会话存档目录：保存的对话固定写入该共享路径，缺失则创建（聊天脚本启动也会再次创建）。
SESSDIR="${CHEN_CHAT_WS:-/storage/emulated/0/AI工作区/会话}"
mkdir -p "$SESSDIR" 2>/dev/null || echo "    无法创建会话存档目录 $SESSDIR（可能缺少存储授权），请运行 termux-setup-storage 后再重跑" >&2
echo "    会话存档目录（保存的对话写入此路径，缺失已创建）: $SESSDIR"
export CHAT_WS="$SESSDIR"

echo "==[3/5] 设置「尘」会话盐"
# 非交互写入公开盐（user_salt.bin），不进入聊天界面、不产生临时会话，也不把盐/密码当消息。
# 会话密码不落盘，保存/恢复会话时由使用者在 Pi 的 /chat 里输入。
CHAT_DIR="$REPO_DIR/termux/chat"
SALT="${CHEN_CHAT_SALT:-}"
if [ -z "$SALT" ]; then
  SALT=$(python3 -c 'import getpass;print(getpass.getpass("盐（隐藏输入）: "))' 2>/dev/null) || SALT=""
fi
if [ -n "$SALT" ]; then
  echo "    盐：$SALT"
  set +e
  ( cd "$CHAT_DIR" && CHEN_CHAT_SALT="$SALT" python3 chat.py setsalt )
  RC=$?
  set -e
  if [ "$RC" -ne 0 ]; then
    echo "    警告: 盐写入失败（跳过）；之后可在聊天里用 /salt 重新设置。"
  fi
else
  echo "    未输入盐，跳过（之后可在聊天里用 /salt 设置；未设置时将自动生成随机盐）。"
fi
echo "    提示: 会话密码不会保存到磁盘，保存/恢复会话时再输入。"

echo "==[4/5] 运行更新指令（termux/deploy.sh）"
export CHEN_NO_PULL=1
export CHEN_MODEL_DIR="$MODEL_DIR"
if [ "$NO_START" = "1" ]; then
  CHEN_NO_START=1 bash "$REPO_DIR/termux/deploy.sh" --from-install
  echo "==[5/5] 部署完成（CHEN_NO_START=1，未启动）。"
  echo "    把模型 GGUF 放进 $MODEL_DIR/ 之后，直接输入 chen 启动。"
  exit 0
fi
bash "$REPO_DIR/termux/deploy.sh" --from-install
echo "==[5/5] chen 已退出。以后直接输入 chen 即可再次启动；/exit 可退出并关闭 chen。"
