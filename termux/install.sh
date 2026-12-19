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
#   4. sets up the 「尘」session: 对话名=尘，并设置盐与密码
#      （使用 /salt（输入盐）与 /password setting（输入密码）命令，交互式隐藏输入；
#       盐/密码也可用 CHEN_CHAT_SALT / CHEN_CHAT_PW 提供；
#       会先确保 termux/chat/chat.py 的 Python 依赖（pyzipper / cryptography）可导入，
#       不可用时给出明确提示并终止，而不是直接抛导入错误）
#   5. runs termux/deploy.sh（nodejs、llama-cpp、Pi、models.json、chen 快捷命令、
#      Pi 扩展）——即「更新指令」；之后直接输入 chen 启动
#
# Environment:
#   CHEN_REPO_URL=https://github.com/qingqinjun/chen-llm.git
#   CHEN_REPO_DIR=$HOME/chen-llm          clone location
#   CHEN_MODEL_DIR=/storage/emulated/0/AI模型   where the GGUF model lives
#   CHEN_NO_START=1                       deploy only, do not start chen
#   CHEN_TERMUX_PREFIX=/data/data/com.termux/files/usr   where chen goes
#   CHEN_CHAT_SALT / CHEN_CHAT_PW         set the 尘 session salt/password if provided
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
CHAT_SALT="${CHEN_CHAT_SALT:-}"
CHAT_PW="${CHEN_CHAT_PW:-}"

echo "==[0/5] 检查 git / curl"
if ! command -v git >/dev/null 2>&1; then
  pkg install -y git
fi
if ! command -v curl >/dev/null 2>&1; then
  pkg install -y curl
fi

echo "==[1/5] git pull 抓取更新 -> $REPO_DIR"
if [ -d "$REPO_DIR/.git" ]; then
  echo "    已存在，抓取最新"
  git -C "$REPO_DIR" fetch --depth 1 origin main || echo "    拉取最新失败（可能离线），使用本地版本"
  git -C "$REPO_DIR" reset --hard origin/main || git -C "$REPO_DIR" pull --ff-only || true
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
  if ! find "$MODEL_DIR" -maxdepth 3 -type f -iname '*.gguf' 2>/dev/null | grep -q .; then
    echo "    还没有找到 GGUF 模型文件。请下载「尘」的 GGUF（如 chen-Q4_K_M.gguf）放到："
    echo "      $MODEL_DIR/"
    echo "    也可以放任意子目录；模型文件较大、不随仓库下载。"
  fi
else
  echo "    目录暂不可写: $MODEL_DIR（缺少存储权限，或共享存储不可用）"
  echo "    请先在 Termux 里运行 termux-setup-storage，然后把 GGUF 放进: $MODEL_DIR/"
fi

echo "==[3/5] 设置「尘」会话（对话名=尘 + 盐/密码）"
# 通过管道驱动 termux/chat/chat.py，完成对话名设置与盐/密码设置（隐藏输入）。
# 盐/密码也可用环境变量 CHEN_CHAT_SALT / CHEN_CHAT_PW 提供（不提供则交互式输入）。
# 命令用 /salt（输入盐）与 /password setting（输入密码），与 /chat 前缀互不冲突。
# chat.py 需要 pyzipper / cryptography，先确保可导入，避免导入直接崩溃。
if ! python3 -c 'import pyzipper, cryptography' >/dev/null 2>&1; then
  echo "    chat.py 依赖缺失，正在安装 pyzipper / cryptography ..."
  if python3 -m pip --version >/dev/null 2>&1; then
    python3 -m pip install --user pyzipper cryptography >/dev/null 2>&1 || true
  elif command -v pip3 >/dev/null 2>&1; then
    pip3 install --user pyzipper cryptography >/dev/null 2>&1 || true
  elif command -v pkg >/dev/null 2>&1; then
    pkg install -y python3-pyzipper python3-cryptography >/dev/null 2>&1 || true
  fi
  if python3 -c 'import pyzipper, cryptography' >/dev/null 2>&1; then
    echo "    依赖已就绪"
  else
    echo "    [ERROR] chat.py 依赖（pyzipper / cryptography）仍不可用，无法设置「尘」会话。" >&2
    echo "        请在 Termux 里手动安装：python3 -m pip install pyzipper cryptography" >&2
    echo "        （或：pip3 install pyzipper cryptography）" >&2
    exit 1
  fi
fi
CHAT_DIR="$REPO_DIR/termux/chat"
SALT="${CHEN_CHAT_SALT:-}"
PW="${CHEN_CHAT_PW:-}"
if [ -z "$SALT" ]; then
  SALT=$(python3 -c 'import getpass;print(getpass.getpass("盐（隐藏输入）: "))' 2>/dev/null) || SALT=""
fi
if [ -z "$PW" ]; then
  PW=$(python3 -c 'import getpass;print(getpass.getpass("密码（隐藏输入）: "))' 2>/dev/null) || PW=""
fi
if [ -z "$PW" ]; then
  echo "    密码为空，跳过「尘」会话设置（可在 Termux 里手动 /salt、/password setting）。"
  exit 0
fi
if [ -n "$SALT" ]; then
  echo "    盐：${CHEN_CHAT_SALT:-$SALT}"
else
  echo "    盐：已交互输入"
fi
{
  echo "/chat topic 尘"
  echo "/salt"
  echo "$SALT"
  echo "/password setting"
  echo "$PW"
} > "$CHAT_DIR/.chat-setup.tmp"
set +e
( cd "$CHAT_DIR" && python3 chat.py </"$CHAT_DIR/.chat-setup.tmp" )
RC=$?
rm -f "$CHAT_DIR/.chat-setup.tmp"
echo "    已设置「尘」会话（对话名=尘，盐/密码已写入当前会话）。"
exit $RC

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
