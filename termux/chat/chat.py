#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
终端聊天 —— 带加密会话保存/恢复的本地聊天终端。

规格：
1. 消息逐条追加写入私有目录 .jsonl，每条 fsync；异常退出最多丢最后一条。
2. 退出时 AES-256 加密压缩（pyzipper 压缩 + AES-256-GCM），存 /storage/emulated/0/AI工作区/会话/日期_主题.zip；
   打包后校验能解开且条数一致，才删除私有目录临时文件。
3. /chat <目标对话>   隐藏输入密码，解压到内存恢复历史继续追加，退出时重新加密。
   /chat <密码> <目标对话> 单行形式：整条命令行不回显、不进历史/日志/会话文件。
   /chat setting     设置当前会话主题（交互输入；密码不在此处输入）。
   /chat repass      旧密码解开 -> 新密码重新加密 -> 校验通过后删旧文件。
4. 启动检测私有目录残留 .jsonl，提示恢复 [R] / 丢弃 [D]。
5. scrypt 派生：scrypt(密码, 用户盐 || 包随机盐) -> 32 字节 AES-256 钥匙（只留内存，不落盘）。
   用户盐随机 16 字节，存私有目录（公开盐，不是钥匙）；包随机盐随包明文头存放。
   密码错误直接解密失败，不泄露内容。
"""
import io
import json
import os
import time
import getpass
import hashlib
import sys
import zipfile
from datetime import datetime

# pyzipper / cryptography 延迟导入：Termux 等环境可能未安装（也不一定能装），
# 仅压缩/加密存档时才需要；初始设置（对话名、盐、密码）不依赖它们。

# ---------------------------------------------------------------- 常量/路径
# 成品存档固定放共享存储；私有目录优先环境变量 CHAT_PRIV，其次按平台推断
WS = os.environ.get("CHAT_WS", "/storage/emulated/0/AI工作区/会话")
if os.environ.get("CHAT_PRIV"):
    PRIV = os.environ["CHAT_PRIV"]
elif os.path.isdir("/root/默认工作区/终端聊天"):
    PRIV = "/root/默认工作区/终端聊天"
else:
    PRIV = os.path.join(os.path.expanduser("~"), ".config", "chen", "chat")
PRIV_TMP = os.path.join(PRIV, "tmp")
PRIV_SALT = os.path.join(PRIV, "user_salt.bin")

MAGIC = b"CSV2"                                   # 文件头魔数（含 user_salt 的格式）
MAGIC_V1 = b"CSV1"                                # 旧格式（user_salt 在私有目录）
MAGIC_ENV = b"CSV1E"                              # 单行命令参数环境变量魔数
SALT_LEN = 16
NONCE_LEN = 12
USER_SALT_LEN = 16
HEADER_LEN = 4 + USER_SALT_LEN + SALT_LEN + NONCE_LEN
SCRYPT_N, SCRYPT_R, SCRYPT_P = 2 ** 14, 8, 1     # scrypt 参数（内存 16MB，OpenSSL 默认上限 32MB 内）
AAD = b"chen-session-archive"


# ---------------------------------------------------------------- 基础工具
def ensure_dirs():
    for d in (WS, PRIV, PRIV_TMP):
        os.makedirs(d, exist_ok=True)


def now_str():
    return datetime.now().strftime("%Y-%m-%d %H:%M:%S")


def today_str():
    return datetime.now().strftime("%Y%m%d")


def safe_name(s, limit=80):
    """主题安全化：中文/字母/数字/-_. 空格保留，其余替换为下划线。"""
    out = "".join(c if (c.isalnum() or c in "-_. ") else "_" for c in (s or "").strip())
    out = out.strip(" .")[:limit].strip()
    return out or "未命名"


def atomic_write(path, data, mode=0o600):
    tmp = path + ".tmp~"
    with open(tmp, "wb") as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)
    try:
        os.chmod(path, mode)
    except OSError:
        pass


# ---------------------------------------------------------------- 盐 / 密钥派生
def salt_bytes_from_text(text: str) -> bytes:
    """把用户给的盐（任意字符串）确定性地变成 16 字节：sha256(text)[:16]。
    盐本身是公开参数（不还原密码/钥匙），会存入私有目录。"""
    return hashlib.sha256(text.encode("utf-8")).digest()[:USER_SALT_LEN]


def set_user_salt_from_text(text: str) -> bytes:
    b = salt_bytes_from_text(text)
    atomic_write(PRIV_SALT, b, mode=0o600)
    return b


def load_user_salt(create=True):
    """用户盐：16 字节。公开盐（不是钥匙，不能还原密码/钥匙），存私有目录。"""
    try:
        with open(PRIV_SALT, "rb") as f:
            s = f.read(USER_SALT_LEN)
        if len(s) == USER_SALT_LEN:
            return s
    except OSError:
        pass
    if not create:
        return None
    s = os.urandom(USER_SALT_LEN)
    atomic_write(PRIV_SALT, s, mode=0o600)
    return s


def user_salt_exists():
    return os.path.exists(PRIV_SALT) and os.path.getsize(PRIV_SALT) == USER_SALT_LEN


def derive_key(password: str, user_salt: bytes, pkg_salt: bytes) -> bytes:
    if isinstance(password, str):
        password = password.encode("utf-8")
    return hashlib.scrypt(
        password, salt=user_salt + pkg_salt, n=SCRYPT_N, r=SCRYPT_R, p=SCRYPT_P, dklen=32,
        maxmem=64 * 1024 * 1024,
    )


# ---------------------------------------------------------------- 隐藏输入
def read_secret(prompt="密码: "):
    """隐藏输入（不回显），读失败返回 ''。"""
    try:
        return getpass.getpass(prompt)
    except (EOFError, KeyboardInterrupt):
        return ""


# ---------------------------------------------------------------- 私有临时会话文件
class Session:
    """当前会话：主题 + 消息列表 + 私有目录临时 .jsonl 路径。"""

    def __init__(self, topic="会话", messages=None, pkg_salt=None, tmp_path=None, archive=None):
        self.topic = topic
        self.messages = messages or []
        self.pkg_salt = pkg_salt or os.urandom(SALT_LEN)
        self.tmp_path = tmp_path or os.path.join(PRIV_TMP, f"{safe_name(topic)}.session.tmp.jsonl")
        self.archive = archive      # 对应的加密存档路径（可选）
        self.password = None        # 仅在内存（/chat 恢复/保存用），不写盘

    # ---- 逐条追加 + 每条 fsync
    def append_msg(self, role, content, ts=None):
        rec = {"role": role, "content": content, "ts": ts or now_str()}
        self.messages.append(rec)
        line = (json.dumps(rec, ensure_ascii=False) + "\n").encode("utf-8")
        os.makedirs(os.path.dirname(self.tmp_path), exist_ok=True)
        with open(self.tmp_path, "ab") as f:
            f.write(line)
            f.flush()
            os.fsync(f.fileno())
        return rec

    def load_tmp(self):
        msgs = []
        if os.path.exists(self.tmp_path):
            with open(self.tmp_path, "r", encoding="utf-8", errors="replace") as f:
                for line in f:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        msgs.append(json.loads(line))
                    except json.JSONDecodeError:
                        continue      # 半行（异常退出）丢弃
        self.messages = msgs
        return msgs

    def count(self):
        return len(self.messages)

    def delete_tmp(self):
        try:
            os.remove(self.tmp_path)
            return True
        except OSError:
            return False


# ---------------------------------------------------------------- 压缩 + 加密
# 存档格式： MAGIC(4) + pkg_salt(16) + nonce(12) + AES-256-GCM 密文(zip 压缩包)
# 明文 zip： messages.jsonl + meta.json（meta 不含密码/钥匙）

def _zip_bytes(messages, meta):
    import pyzipper  # 延迟导入：Termux 可能未装 pyzipper
    buf = io.BytesIO()
    with pyzipper.ZipFile(buf, "w", compression=pyzipper.ZIP_DEFLATED) as z:
        z.writestr("messages.jsonl", "".join(json.dumps(m, ensure_ascii=False) + "\n" for m in messages))
        z.writestr("meta.json", json.dumps(meta, ensure_ascii=False))
    return buf.getvalue()


def _unzip_bytes(zip_data):
    import pyzipper  # 延迟导入：Termux 可能未装 pyzipper
    msgs, meta = [], {}
    with pyzipper.ZipFile(io.BytesIO(zip_data)) as z:
        names = z.namelist()
        if "messages.jsonl" in names:
            raw = z.read("messages.jsonl").decode("utf-8")
            for line in raw.splitlines():
                line = line.strip()
                if line:
                    msgs.append(json.loads(line))
        if "meta.json" in names:
            meta = json.loads(z.read("meta.json").decode("utf-8"))
    return msgs, meta


def archive_filename(topic):
    return f"{today_str()}_{safe_name(topic)}.zip"


def encrypt_archive(session: Session, password: str):
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM  # 延迟导入
    """加密压缩 -> 返回存档路径。
    格式：MAGIC(4) + user_salt(16) + pkg_salt(16) + nonce(12) + AES-256-GCM 密文。
    user_salt 由 /chat setting <盐> <密码> 设置（或默认随机）；盐是公开参数，随包携带。"""
    assert password, "密码不能为空"
    assert session.messages, "会话为空"
    user_salt = load_user_salt()
    salt = session.pkg_salt or os.urandom(SALT_LEN)
    session.pkg_salt = salt
    key = derive_key(password, user_salt, salt)
    meta = {"topic": safe_name(session.topic), "count": len(session.messages),
            "created": now_str(), "v": 2}
    zip_data = _zip_bytes(session.messages, meta)
    nonce = os.urandom(NONCE_LEN)
    ct = AESGCM(key).encrypt(nonce, zip_data, AAD)
    blob = MAGIC + user_salt + salt + nonce + ct
    path = os.path.join(WS, archive_filename(session.topic))
    atomic_write(path, blob, mode=0o600)
    return path, len(session.messages)


def decrypt_archive(blob: bytes, password: str):
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM  # 延迟导入
    """解密+解压，返回 (messages, meta, pkg_salt)。
    - CSV2：user_salt 在包头里（自包含）。
    - CSV1：旧格式，user_salt 在私有目录。
    - 普通 zip（初始无密码）：直接解压，忽略 password。
    密码错 -> InvalidTag 异常（不泄露内容）。"""
    if blob[:len(MAGIC)] == MAGIC:
        if len(blob) < len(MAGIC) + USER_SALT_LEN + SALT_LEN + NONCE_LEN + 16:
            raise ValueError("存档不完整或损坏")
        off = len(MAGIC)
        user_salt = blob[off:off + USER_SALT_LEN]; off += USER_SALT_LEN
        salt = blob[off:off + SALT_LEN]; off += SALT_LEN
        nonce = blob[off:off + NONCE_LEN]; off += NONCE_LEN
        ct = blob[off:]
        key = derive_key(password, user_salt, salt)
        zip_data = AESGCM(key).decrypt(nonce, ct, AAD)
        msgs, meta = _unzip_bytes(zip_data)
        return msgs, meta, salt
    if blob[:len(MAGIC_V1)] == MAGIC_V1:
        if len(blob) < len(MAGIC_V1) + SALT_LEN + NONCE_LEN + 16:
            raise ValueError("存档不完整或损坏")
        salt = blob[len(MAGIC_V1):len(MAGIC_V1) + SALT_LEN]
        nonce = blob[len(MAGIC_V1) + SALT_LEN:len(MAGIC_V1) + SALT_LEN + NONCE_LEN]
        ct = blob[len(MAGIC_V1) + SALT_LEN + NONCE_LEN:]
        user_salt = load_user_salt()
        key = derive_key(password, user_salt, salt)
        zip_data = AESGCM(key).decrypt(nonce, ct, AAD)
        msgs, meta = _unzip_bytes(zip_data)
        return msgs, meta, salt
    # 初始 zip：无密码、无盐
    if zipfile.is_zipfile(io.BytesIO(blob)):
        msgs, meta = _unzip_bytes(blob)
        return msgs, meta, os.urandom(SALT_LEN)
    raise ValueError("不支持的存档格式")


def read_archive(path, password):
    with open(path, "rb") as f:
        blob = f.read()
    return decrypt_archive(blob, password)


def verify_archive(path, password, expected_count):
    """校验：能解开且条数一致。失败抛异常。"""
    msgs, meta, salt = read_archive(path, password)
    if len(msgs) != expected_count:
        raise ValueError(f"条数不一致: {len(msgs)} != {expected_count}")
    return True


# ---------------------------------------------------------------- 单行 /chat <密码> <目标对话>
# 不回显：终端内用 termios 逐字符读取；非 TTY（脚本/管道）用环境变量 CAS_PARAM 传递并立即 unset。
def read_line_hidden():
    """读一整行输入但不回显（终端模式）。非 TTY 返回 ''。"""
    if not sys.stdin.isatty():
        return ""
    import termios, tty
    fd = sys.stdin.fileno()
    old = termios.tcgetattr(fd)
    buf = []
    try:
        tty.setraw(fd)
        while True:
            ch = sys.stdin.read(1)
            if ch in ("\r", "\n"):
                break
            if ch in ("\x7f", "\b"):
                if buf:
                    buf.pop()
                continue
            if ch == "\x03":       # Ctrl-C
                raise KeyboardInterrupt
            if ch == "\x04":       # Ctrl-D
                break
            buf.append(ch)
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, old)
    return "".join(buf)


def read_line_raw(prompt=""):
    """隐藏读一行（含 /chat 密码的单行命令），不回显、不落盘。"""
    try:
        return getpass.getpass(prompt)
    except (EOFError, KeyboardInterrupt):
        return ""


def take_env_or_hidden_param():
    """读取单行命令的密码+目标对话。
    来源1: 环境变量 CAS_PARAM（base64(json)），取后立刻 pop（不落盘，不进历史）
    来源2: 终端不回显读一行
    """
    raw = os.environ.pop("CAS_PARAM", "")
    if raw:
        try:
            import base64
            obj = json.loads(base64.b64decode(raw.encode("ascii")).decode("utf-8"))
            return obj.get("password", ""), obj.get("target", "")
        except Exception:
            return "", ""
    line = read_line_hidden()
    if not line and not sys.stdin.isatty():
        return "", ""
    parts = line.split(None, 1)
    if len(parts) == 2:
        return parts[0], parts[1].strip()
    return "", ""


# ---------------------------------------------------------------- 存档列表/查找
def list_archives():
    out = []
    if os.path.isdir(WS):
        for fn in sorted(os.listdir(WS)):
            if fn.lower().endswith(".zip"):
                p = os.path.join(WS, fn)
                out.append((fn, os.path.getsize(p), datetime.fromtimestamp(os.path.getmtime(p)).strftime("%Y-%m-%d %H:%M")))
    return out


def archive_topic(fn):
    """从存档文件名解析对话名（完整名）：'20261219_主题.zip' -> '主题'。"""
    base = fn[:-4] if fn.lower().endswith(".zip") else fn
    parts = base.split("_", 1)
    return parts[1] if len(parts) == 2 and parts[0].isdigit() else base


def list_conversations():
    """返回 [(文件名, 对话名, 大小, 时间)]；对话名是完整主题名。"""
    out = []
    if os.path.isdir(WS):
        for fn in sorted(os.listdir(WS)):
            if fn.lower().endswith(".zip"):
                p = os.path.join(WS, fn)
                try:
                    sz = os.path.getsize(p)
                    mt = datetime.fromtimestamp(os.path.getmtime(p)).strftime("%Y-%m-%d %H:%M")
                except OSError:
                    continue
                out.append((fn, archive_topic(fn), sz, mt))
    return out


def rename_conversation(old_name, new_name):
    """把指定对话名改为新名字（重命名存档文件），返回新路径。找不到/重名时抛 ValueError。"""
    new_name = safe_name(new_name)
    if not new_name:
        raise ValueError("新名字为空")
    arch = find_archive(old_name)
    if not arch:
        raise ValueError(f"找不到对话: {old_name}")
    old_fn = os.path.basename(arch)
    old_topic = archive_topic(old_fn)
    # 保留原日期前缀
    prefix = old_fn.split("_", 1)[0] if "_" in old_fn else today_str()
    new_fn = f"{prefix}_{new_name}.zip"
    new_path = os.path.join(os.path.dirname(arch), new_fn)
    if os.path.abspath(new_path) == os.path.abspath(arch):
        return arch
    if os.path.exists(new_path):
        raise ValueError(f"目标已存在: {new_fn}")
    os.replace(arch, new_path)
    return new_path


def delete_conversation(name):
    """清掉指定对话（删除其存档，以及该主题的临时文件和私有目录同名临时文件）。"""
    arch = None
    try:
        arch = find_archive(name)
    except Exception:
        arch = None
    # 也支持按完整文件名直接匹配
    if not arch:
        p = os.path.join(WS, name if name.lower().endswith(".zip") else name + ".zip")
        if os.path.exists(p):
            arch = p
    if not arch and os.path.isdir(WS):
        for fn in os.listdir(WS):
            if fn.lower().endswith(".zip") and (name == archive_topic(fn) or name == fn):
                arch = os.path.join(WS, fn); break
    removed = []
    if arch and os.path.exists(arch):
        topic = archive_topic(os.path.basename(arch))
        os.remove(arch); removed.append(arch)
    else:
        topic = name
    # 清理私有临时目录里对应主题的 .jsonl
    if os.path.isdir(PRIV_TMP):
        for fn in os.listdir(PRIV_TMP):
            if fn.endswith(".session.tmp.jsonl") and fn.startswith(topic + ".session.tmp"):
                try: os.remove(os.path.join(PRIV_TMP, fn)); removed.append(fn)
                except OSError: pass
    return removed


def find_archive(target):
    """按 文件名 / 文件名(去后缀) / 主题 匹配；找不到返回 None。"""
    t = target.strip()
    if not t:
        return None
    t_low = t.lower()
    if os.path.isabs(t) and os.path.exists(t):
        return t
    cands = []
    if os.path.isdir(WS):
        for fn in sorted(os.listdir(WS)):
            if not fn.lower().endswith(".zip"):
                continue
            p = os.path.join(WS, fn)
            base = fn[:-4]
            # 去掉日期前缀 20261219_ 之后比较
            parts = base.split("_", 1)
            topic = parts[1] if len(parts) == 2 else base
            if t == fn or t == base or t == topic or t_low in fn.lower():
                cands.append(p)
    if not cands:
        return None
    # 精确优先
    for p in cands:
        if os.path.basename(p)[:-4].endswith(t):
            return p
    return cands[0]


# ---------------------------------------------------------------- 启动恢复
def find_orphan_tmp():
    """私有目录里残留的 .jsonl（未打包的会话临时文件）。"""
    out = []
    if os.path.isdir(PRIV_TMP):
        for fn in sorted(os.listdir(PRIV_TMP)):
            if fn.endswith(".jsonl") and ".session.tmp" in fn:
                out.append(os.path.join(PRIV_TMP, fn))
    return out


def load_jsonl(path):
    msgs = []
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                msgs.append(json.loads(line))
            except json.JSONDecodeError:
                continue
    return msgs


def recover_from_orphan(path):
    """用残留临时文件恢复会话（主题从文件名推断），返回 Session。"""
    fn = os.path.basename(path)
    topic = fn.split(".session.tmp")[0] or "恢复会话"
    msgs = load_jsonl(path)
    s = Session(topic=topic, messages=msgs, tmp_path=path)
    # 若此临时文件可对应到某个已加密存档，记录之
    s.archive = find_archive(topic) if topic != "恢复会话" else None
    return s


# ---------------------------------------------------------------- 渲染
def render_history(messages, limit=20):
    for m in messages[-limit:]:
        role = m.get("role", "?")
        tag = {"user": "你", "assistant": "尘", "system": "系统"}.get(role, role)
        print(f"[{tag}] {m.get('content', '')}")


def show_help():
    print("命令：")
    print("  /chat <目标对话>            恢复已加密的会话（隐藏输入密码）")
    print("  /chat <密码> <目标对话>     单行恢复（不回显，不记录）")
    print("  /chat setting               设置盐与密码（隐藏输入，不写历史；初始无密码 zip 会重新加密）")
    print("  /salt                      设置公开盐（交互式隐藏输入）")
    print("  /password setting           设置当前会话密码（交互式隐藏输入）")
    print("  /chat topic <主题>          修改当前会话主题")
    print("  /chat repass                更换密码（旧密码 -> 新密码，校验后替换）")
    print("  /chat list                  列出已保存的加密会话")
    print("  /chat save                  立即加密保存当前会话")
    print("  /exit                       退出（自动加密保存）")


# ---------------------------------------------------------------- repass
def do_repass(old_password, new_password, target_archive=None):
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM  # 延迟导入
    """用旧密码解开，用新密码重新加密，校验通过后删除旧文件。返回新文件路径或抛异常。"""
    if target_archive is None:
        # 当前会话有存档：用它的；否则列出让用户选
        candidates = list_archives()
        if not candidates:
            raise ValueError("没有可更换密码的存档")
        print("可用存档：")
        for i, (fn, sz, mt) in enumerate(candidates, 1):
            print(f"  {i}) {fn}  {sz/1024:.1f}KB  {mt}")
        sel = input("选择编号: ").strip()
        try:
            idx = int(sel) - 1
            target_archive = os.path.join(WS, candidates[idx][0])
        except Exception:
            raise ValueError("无效选择")
    with open(target_archive, "rb") as f:
        blob = f.read()
    msgs, meta, salt = decrypt_archive(blob, old_password)   # 密码错 -> 异常，不泄露
    n = len(msgs)
    topic = meta.get("topic", "会话")
    # 复用原包头的 user_salt（CSV2）；旧包用私有目录的 user_salt
    if blob[:len(MAGIC)] == MAGIC:
        user_salt = blob[len(MAGIC):len(MAGIC) + USER_SALT_LEN]
    else:
        user_salt = load_user_salt()
    new_key = derive_key(new_password, user_salt, salt)
    zip_data = _zip_bytes(msgs, {"topic": topic, "count": n, "created": now_str(), "v": 2})
    nonce = os.urandom(NONCE_LEN)
    ct = AESGCM(new_key).encrypt(nonce, zip_data, AAD)
    new_blob = MAGIC + user_salt + salt + nonce + ct
    out_path = target_archive + ".repass.tmp"
    atomic_write(out_path, new_blob, mode=0o600)
    # 校验新文件能解开且条数一致
    msgs2, meta2, salt2 = read_archive(out_path, new_password)
    if len(msgs2) != n or salt2 != salt:
        os.remove(out_path)
        raise ValueError("新文件校验失败，旧文件保留")
    os.replace(out_path, target_archive)
    return target_archive


# ---------------------------------------------------------------- 会话保存
def save_session(session: Session, password: str):
    """加密保存并校验，校验通过才删临时文件（以及旧的同名存档）。返回 (路径, 条数)。"""
    if not session.messages:
        raise ValueError("会话为空")
    old_arch = session.archive
    path, n = encrypt_archive(session, password)
    verify_archive(path, password, n)          # 能解开且条数一致
    # 新存档校验通过后，删除同一会话的旧存档（避免日期变化后残留旧文件）
    if old_arch and os.path.abspath(old_arch) != os.path.abspath(path) and os.path.exists(old_arch):
        try:
            os.remove(old_arch)
        except OSError:
            pass
    session.delete_tmp()
    session.archive = path
    return path, n


# ---------------------------------------------------------------- 主循环
def interactive(session: Session, password=None, restored_from=None):
    """交互聊天循环。session.password 存在内存（恢复/保存时设置）。"""
    if restored_from:
        print(f"已恢复会话「{session.topic}」，共 {len(session.messages)} 条（来自 {os.path.basename(restored_from)}）")
    else:
        print(f"新会话「{session.topic}」。输入 /help 查看命令，/exit 退出。")
    if session.messages:
        render_history(session.messages)
    pending_first = globals().pop("_pending_first", None)
    while True:
        try:
            line = pending_first if pending_first is not None else input("> ")
            pending_first = None
        except EOFError:
            line = "/exit"
        except EOFError:
            line = "/exit"
        s = line.strip()
        if not s:
            continue
        if s in ("/exit", "/quit", "/q"):
            break
        if s == "/help":
            show_help()
            continue
        if s == "/chat list":
            for fn, sz, mt in list_archives():
                print(f"  {fn}  {sz/1024:.1f}KB  {mt}")
            continue
        if s == "/chat save":
            if not password:
                password = read_secret("密码(加密保存): ")
            if not password:
                print("密码为空，未保存")
                continue
            try:
                p, n = save_session(session, password)
                print(f"已加密保存: {p}（{n} 条）")
            except Exception as e:
                print(f"保存失败: {type(e).__name__}")
            continue
        if s == "/chat topic" or s.startswith("/chat topic "):
            topic = s[len("/chat topic"):].strip()
            if not topic:
                topic = input("会话主题: ").strip()
            if topic:
                session.topic = safe_name(topic)
                print(f"主题已设为: {session.topic}")
            continue
        if s == "/chat setting" or s.startswith("/chat setting "):
            # 设置盐与密码（隐藏输入）。盐是公开参数，密码不落盘、不写历史。
            # 一律隐藏输入：不在命令行里读盐/密码，也不回显、不写历史
            salt_text = read_secret("盐（隐藏输入）: ")
            pw = read_secret("密码（隐藏输入）: ")
            pw2 = read_secret("再输密码: ")
            if pw != pw2:
                print("两次密码不一致，未设置")
                continue
            if not salt_text or not pw:
                print("盐或密码为空，未设置")
                continue
            new_salt = set_user_salt_from_text(salt_text)
            password = pw
            session.password = pw
            # 尝试把已存在的普通 zip / 旧存档迁移为加密存档
            arch = session.archive or find_archive(session.topic)
            if arch and os.path.exists(arch):
                try:
                    with open(arch, "rb") as f:
                        blob = f.read()
                    if blob[:4] not in (MAGIC, MAGIC_V1) and zipfile.is_zipfile(io.BytesIO(blob)):
                        msgs0, meta0 = _unzip_bytes(blob)
                        session.messages = msgs0
                        session.topic = meta0.get("topic", session.topic)
                        session.archive = arch
                        print("检测到初始无密码 zip，将用新盐+密码重新加密...")
                    else:
                        print("已有加密存档；下次保存将使用新盐与新密码")
                        session.archive = None
                except Exception:
                    session.archive = None
            if session.messages:
                try:
                    p, n = save_session(session, pw)
                    session.archive = p
                    print(f"已设置盐与密码并保存: {p}（{n} 条）")
                except Exception as e:
                    print(f"保存失败: {type(e).__name__}")
            else:
                print("盐与密码已设置（会话为空，添加消息后退出时自动加密保存）")
            continue
        if s == "/salt" or s.startswith("/salt "):
            # 设置公开盐（持久化到 user_salt.bin），不依赖 /chat setting，避免与 /chat 恢复流程冲突。
            salt_text = read_secret("盐（隐藏输入）: ")
            if not salt_text:
                print("盐为空，未设置")
                continue
            set_user_salt_from_text(salt_text)
            print("盐已设置（持久化到 user_salt.bin）")
            continue
        if s == "/password setting" or s.startswith("/password setting "):
            # 设置当前会话的密码（仅内存，配合 /chat 保存时使用），不依赖 /chat setting。
            pw = read_secret("密码（隐藏输入）: ")
            if not pw:
                print("密码为空，未设置")
                continue
            session.password = pw
            print("密码已设置（会话为空，添加消息后退出时自动加密保存）")
            continue
        if s == "/chat repass" or s.startswith("/chat repass "):
            # 先选定目标存档（do_repass 内部会先列清单让输入编号），再读密码
            cands = list_archives()
            if not cands:
                print("没有可更换密码的存档")
                continue
            if len(cands) == 1:
                target_arch = os.path.join(WS, cands[0][0])
            else:
                print("可用存档：")
                for i, (fn, sz, mt) in enumerate(cands, 1):
                    print(f"  {i}) {fn}  {sz/1024:.1f}KB  {mt}")
                sel = input("选择编号: ").strip()
                try:
                    target_arch = os.path.join(WS, cands[int(sel) - 1][0])
                except Exception:
                    print("无效选择")
                    continue
            old = read_secret("旧密码: ")
            new = read_secret("新密码: ")
            again = read_secret("再输新密码: ")
            if new != again:
                print("两次新密码不一致")
                continue
            if not old or not new:
                print("密码为空")
                continue
            try:
                p = do_repass(old, new, target_archive=target_arch)
                if password == old:
                    password = new
                    session.password = new
                print(f"密码已更换: {p}")
            except Exception as e:
                print(f"更换失败: {type(e).__name__}")
            continue
        if s.startswith("/chat "):
            # /chat <目标对话> —— 隐藏输入密码；若带两个参数且非 setting/repass/list/save，按 单行<密码> <目标>
            rest = s[len("/chat "):].strip()
            parts = rest.split(None, 1)
            if len(parts) == 2 and parts[0] not in ("setting", "repass", "list", "save"):
                pw, target = parts[0], parts[1]
            else:
                target = rest
                pw = read_secret("密码: ")
            arch = find_archive(target)
            if not arch:
                print(f"找不到存档: {target}")
                continue
            try:
                msgs, meta, salt = read_archive(arch, pw)
            except Exception:
                print("密码错误或存档损坏")
                continue
            session = Session(topic=meta.get("topic", os.path.basename(arch)[:-4]),
                              messages=msgs, pkg_salt=salt, archive=arch)
            session.password = pw
            password = pw
            print(f"已恢复会话「{session.topic}」，共 {len(msgs)} 条")
            render_history(msgs)
            continue
        # 普通消息
        session.append_msg("user", s)
        reply = f"[模拟回复] 收到: {s[:60]}"
        session.append_msg("assistant", reply)
        print(reply)
    # 退出：有消息时加密保存（没设过密码就提示输入）
    if session.messages:
        if not password:
            password = read_secret("退出前加密密码（留空=不保存，保留临时文件）: ")
        if password:
            try:
                p, n = save_session(session, password)
                print(f"已加密保存并退出: {p}（{n} 条）")
            except Exception as e:
                print(f"退出保存失败: {type(e).__name__}（临时文件保留）")
        else:
            print("未设置密码，未加密保存（临时文件保留）")
    else:
        session.delete_tmp()
        print("已退出")


# ---------------------------------------------------------------- 入口
def main():
    ensure_dirs()
    # 启动检测残留临时文件
    orphans = find_orphan_tmp()
    session = None
    if orphans:
        print("发现未完成的会话临时文件：")
        for i, p in enumerate(orphans, 1):
            try:
                n = len(load_jsonl(p))
            except Exception:
                n = 0
            print(f"  {i}) {p}  ({n} 条)")
        ans = input("恢复 [R] / 丢弃 [D] / 忽略 [N]: ").strip().lower()
        if ans == "r":
            session = recover_from_orphan(orphans[0])
            pw = read_secret("恢复会话密码（若尚未保存可留空）: ")
            session.password = pw or None
            print(f"已从临时文件恢复「{session.topic}」（{len(session.messages)} 条）")
        elif ans == "d":
            for p in orphans:
                try:
                    os.remove(p)
                except OSError:
                    pass
            print("已丢弃")
    if session is None:
        # 会话开始前：主题可由 /chat setting 或输入；若输入 /chat 命令则进入命令处理循环
        print("终端聊天（带加密会话）。/help 查看命令。")
        while True:
            raw = read_line_raw("会话主题（回车=会话，/chat ... 可恢复）: ")
            if raw.startswith("/chat "):
                # 单行 /chat <密码> <目标>：该行内容（含密码）不回显、不落盘
                first = raw.strip()
            else:
                first = raw.strip()
            if not first:
                session = Session(topic="会话")
                break
            if first.startswith("/chat "):
                rest = first[len("/chat "):].strip()
                parts = rest.split(None, 1)
                # 非恢复类命令（repass/list/save/setting）：建立默认会话后进主循环处理
                if parts and parts[0] in ("setting", "repass", "list", "save", "topic"):
                    session = Session(topic="会话")
                    # 把这条命令排入待处理（通过 pending 变量交给 interactive）
                    globals().setdefault("_pending_first", first)
                    break
                if len(parts) == 2:
                    pw, target = parts[0], parts[1]
                else:
                    target = rest
                    pw = read_secret("密码: ")
                arch = find_archive(target)
                if not arch:
                    print(f"找不到存档: {target}")
                    continue
                try:
                    msgs, meta, salt = read_archive(arch, pw)
                except Exception:
                    print("密码错误或存档损坏")
                    continue
                session = Session(topic=meta.get("topic", os.path.basename(arch)[:-4]),
                                  messages=msgs, pkg_salt=salt, archive=arch)
                session.password = pw
                print(f"已恢复会话「{session.topic}」，共 {len(msgs)} 条")
                break
            session = Session(topic=safe_name(first))
            break
    password = session.password
    interactive(session, password=password, restored_from=session.archive if session.archive else None)


def cli(argv):
    """非交互子命令：init / say / save / restore / repass / list / setsalt / crypto-selftest"""
    if not argv:
        main()
        return
    cmd = argv[0]
    if cmd == "setsalt":
        # 非交互设置公开盐（写入 user_salt.bin，600 权限），不进入交互聊天，不写入任何消息。
        # 盐来源：环境变量 CHEN_CHAT_SALT（install.sh 使用），否则第二个参数，否则交互隐藏输入。
        salt_text = os.environ.get("CHEN_CHAT_SALT", "")
        if not salt_text and len(argv) > 1:
            salt_text = argv[1]
        if not salt_text:
            salt_text = read_secret("盐（隐藏输入）: ")
        if not salt_text:
            print("盐为空，未设置", file=sys.stderr)
            return 1
        ensure_dirs()
        set_user_salt_from_text(salt_text)
        print("盐已设置（持久化到 user_salt.bin）")
        return 0
    if cmd == "init":
        topic = argv[1] if len(argv) > 1 else "会话"
        s = Session(topic=safe_name(topic))
        if os.path.exists(s.tmp_path) and len(load_jsonl(s.tmp_path)) > 0:
            print(f"错误：临时会话已存在 {s.tmp_path}")
            return 1
        open(s.tmp_path, "wb").close()
        print(s.tmp_path)
        return 0
    if cmd == "say":
        tmp, role, text = argv[1], argv[2], argv[3]
        s = Session(topic="会话", tmp_path=tmp)
        s.append_msg(role, text)
        print(f"ok count={s.count()} -> {tmp}")
        return 0
    if cmd == "save":
        tmp, pwfile = argv[1], argv[2]
        pw = open(pwfile, encoding="utf-8").read().rstrip("\n")
        topic = os.path.basename(tmp).split(".session.tmp")[0] or "会话"
        msgs = load_jsonl(tmp)
        s = Session(topic=topic, messages=msgs, tmp_path=tmp)
        path, n = save_session(s, pw)
        print(f"{path}\t{n}")
        return 0
    if cmd == "restore":
        arch, pwfile = argv[1], argv[2]
        pw = open(pwfile, encoding="utf-8").read().rstrip("\n")
        msgs, meta, salt = read_archive(arch, pw)
        print(f"topic={meta.get('topic')} count={len(msgs)}")
        for m in msgs:
            print(f"{m['role']}\t{m['content']}")
        return 0
    if cmd == "repass":
        arch, oldf, newf = argv[1], argv[2], argv[3]
        old = open(oldf, encoding="utf-8").read().rstrip("\n")
        new = open(newf, encoding="utf-8").read().rstrip("\n")
        out = do_repass(old, new, target_archive=arch)
        print(f"repass ok: {out}")
        return 0
    if cmd == "list":
        for fn, sz, mt in list_archives():
            print(f"{fn}\t{sz}\t{mt}")
        return 0
    if cmd == "convs":
        pw = os.environ.get("CHEN_CHAT_PW", "")
        ok_count = 0
        bad = []
        for fn, topic, sz, mt in list_conversations():
            p = os.path.join(WS, fn)
            if pw:
                try:
                    read_archive(p, pw)
                    ok_count += 1
                except Exception:
                    bad.append(topic)
            print(f"{topic}\t{fn}\t{sz}\t{mt}")
        if pw and bad:
            print(f"\n[wrong-password-or-corrupt] {len(bad)} 个存档无法用该密码解开：{', '.join(bad)}")
        return 0
    if cmd == "rename":
        old, new = argv[1], argv[2]
        print(rename_conversation(old, new))
        return 0
    if cmd == "delete":
        for x in delete_conversation(argv[1]):
            print(x)
        return 0
    print("unknown cmd: " + cmd)
    return 2


if __name__ == "__main__":
    try:
        sys.exit(cli(sys.argv[1:]) or 0)
    except KeyboardInterrupt:
        print("\n已中断")
        sys.exit(130)
