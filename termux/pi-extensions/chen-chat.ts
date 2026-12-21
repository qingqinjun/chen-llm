// 尘 / 尘 code 共用：加密对话归档（真实 ZIP，密码 = PBKDF2(盐, 用户密码) 的哈希）
// - 所有对话共用一个加密 zip：会话目录/聊天记录.zip（内部按对话保存，退出/切换自动更新）
// - 标准 ZIP（ZipCrypto）加密，压缩包密码是派生哈希，不是用户原始密码
// - 手动解压需用盐 + 密码计算哈希，再输入哈希解开 zip
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import * as crypto from "node:crypto";
import * as zlib from "node:zlib";

export type ChatMessage = { role: "user" | "assistant" | string; content: string; timestamp?: number };
type ZipEntry = { name: string; data: Buffer };

const PBKDF2_ITER = 200000;
const PBKDF2_DKLEN = 32;
const KEY_FILE = "archive_key.txt";
const SALT_FILE = "salt.txt";
const ARCHIVE_VERSION = 3;

// ---------- 目录 / 配置 ----------
export function chatSessionDir(): string {
  const env = String(process.env.CHEN_SESSION_DIR || "").trim();
  if (env) return env;
  const a = "/storage/emulated/0/AI工作区/会话";
  const b = "/sdcard/AI工作区/会话";
  try { if (fs.existsSync(a)) return a; } catch {}
  try { if (fs.existsSync(b)) return b; } catch {}
  return a;
}
export function chatConfigDir(): string {
  const env = String(process.env.CHEN_CHAT_CONFIG_DIR || "").trim();
  if (env) return env;
  return path.join(os.homedir(), ".config", "chen", "chat");
}
function saltPath(): string { return path.join(chatConfigDir(), SALT_FILE); }
function keyPath(): string { return path.join(chatConfigDir(), KEY_FILE); }
function readStoredSalt(): string {
  try { return fs.readFileSync(saltPath(), "utf8"); } catch { return ""; }
}
function readStoredKey(): string {
  try { return fs.readFileSync(keyPath(), "utf8").trim(); } catch { return ""; }
}
function saveCredentials(salt: string, key: string): void {
  const dir = chatConfigDir();
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  for (const [p, v] of [[saltPath(), salt], [keyPath(), key]] as Array<[string, string]>) {
    const tmp = p + ".tmp." + process.pid;
    fs.writeFileSync(tmp, v, { mode: 0o600 });
    try { fs.chmodSync(tmp, 0o600); } catch {}
    fs.renameSync(tmp, p);
    try { fs.chmodSync(p, 0o600); } catch {}
  }
}
export function deriveArchiveHash(password: string, salt: string): string {
  return crypto.pbkdf2Sync(
    Buffer.from(String(password), "utf8"),
    Buffer.from(String(salt), "utf8"),
    PBKDF2_ITER, PBKDF2_DKLEN, "sha256",
  ).toString("hex");
}
function hasCredentials(): boolean { return !!(readStoredSalt() && readStoredKey()); }
function logChat(msg: string): void {
  try {
    const dir = chatConfigDir();
    fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
    fs.appendFileSync(path.join(dir, "archive.log"), `[${new Date().toISOString()}] ${msg}\n`, { mode: 0o600 });
  } catch {}
}

// ---------- CRC32 / ZipCrypto（传统 PKZIP 加密，标准 unzip/7-Zip/Python zipfile 可解） ----------
const CRC_TABLE: number[] = (() => {
  const t: number[] = [];
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) c = (c & 1) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
    t.push(c >>> 0);
  }
  return t;
})();
function crc32Prim(ch: number, crc: number): number {
  return (((crc >>> 8) ^ CRC_TABLE[(crc ^ ch) & 0xff]) >>> 0);
}
function crc32Buf(buf: Buffer): number {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) c = ((c >>> 8) ^ CRC_TABLE[(c ^ buf[i]) & 0xff]) >>> 0;
  return (c ^ 0xffffffff) >>> 0;
}
function zipKeys(password: string) {
  let k0 = 0x12345678, k1 = 0x23456789, k2 = 0x34567890;
  const update = (c: number) => {
    k0 = crc32Prim(c, k0);
    k1 = (k1 + (k0 & 0xff)) >>> 0;
    k1 = (Math.imul(k1, 134775813) + 1) >>> 0;
    k2 = crc32Prim(k1 >>> 24, k2);
  };
  const pwd = Buffer.from(String(password), "utf8");
  for (let i = 0; i < pwd.length; i++) update(pwd[i]);
  return {
    update,
    decryptByte(): number {
      const k = (k2 | 2) >>> 0;
      return ((Math.imul(k, (k ^ 1)) >>> 8) & 0xff);
    },
  };
}
function zipCrypt(data: Buffer, password: string, encrypt: boolean): Buffer {
  const keys = zipKeys(password);
  const out = Buffer.alloc(data.length);
  for (let i = 0; i < data.length; i++) {
    const t = keys.decryptByte();
    if (encrypt) {
      out[i] = data[i] ^ t;
      keys.update(data[i]);
    } else {
      const p = data[i] ^ t;
      out[i] = p;
      keys.update(p);
    }
  }
  return out;
}
function dosDateTime(d = new Date()): { time: number; date: number } {
  const time = ((d.getHours() & 31) << 11) | ((d.getMinutes() & 63) << 5) | ((d.getSeconds() & 63) >> 1);
  const date = (((Math.max(1980, d.getFullYear()) - 1980) & 127) << 9) | (((d.getMonth() + 1) & 15) << 5) | (d.getDate() & 31);
  return { time, date };
}
export function writeZipEntries(entries: ZipEntry[], password: string): Buffer {
  const { time: dosTime, date: dosDate } = dosDateTime();
  const chunks: Buffer[] = [];
  const central: Buffer[] = [];
  let offset = 0;
  const flags = 0x0800 | (password ? 0x0001 : 0);
  for (const entry of entries) {
    const data = Buffer.isBuffer(entry.data) ? entry.data : Buffer.from(entry.data, "utf8");
    const comp = zlib.deflateRawSync(data, { level: 9 });
    const crc = crc32Buf(data);
    const nameBuf = Buffer.from(entry.name, "utf8");
    let payload: Buffer;
    if (password) {
      const header = crypto.randomBytes(12);
      header[11] = (crc >>> 24) & 0xff;
      payload = zipCrypt(Buffer.concat([header, comp]), password, true);
    } else {
      payload = comp;
    }
    const compSize = payload.length;
    const uncompSize = data.length;
    const local = Buffer.alloc(30);
    local.writeUInt32LE(0x04034b50, 0);
    local.writeUInt16LE(20, 4);
    local.writeUInt16LE(flags, 6);
    local.writeUInt16LE(8, 8);
    local.writeUInt16LE(dosTime, 10);
    local.writeUInt16LE(dosDate, 12);
    local.writeUInt32LE(crc, 14);
    local.writeUInt32LE(compSize, 18);
    local.writeUInt32LE(uncompSize, 22);
    local.writeUInt16LE(nameBuf.length, 26);
    local.writeUInt16LE(0, 28);
    const cen = Buffer.alloc(46);
    cen.writeUInt32LE(0x02014b50, 0);
    cen.writeUInt16LE(20, 4);
    cen.writeUInt16LE(20, 6);
    cen.writeUInt16LE(flags, 8);
    cen.writeUInt16LE(8, 10);
    cen.writeUInt16LE(dosTime, 12);
    cen.writeUInt16LE(dosDate, 14);
    cen.writeUInt32LE(crc, 16);
    cen.writeUInt32LE(compSize, 20);
    cen.writeUInt32LE(uncompSize, 24);
    cen.writeUInt16LE(nameBuf.length, 28);
    cen.writeUInt16LE(0, 30);
    cen.writeUInt16LE(0, 32);
    cen.writeUInt16LE(0, 34);
    cen.writeUInt16LE(0, 36);
    cen.writeUInt32LE(0, 38);
    cen.writeUInt32LE(offset, 42);
    chunks.push(local, nameBuf, payload);
    central.push(cen, nameBuf);
    offset += local.length + nameBuf.length + payload.length;
  }
  const cdBuf = Buffer.concat(central);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0);
  eocd.writeUInt16LE(0, 4);
  eocd.writeUInt16LE(0, 6);
  eocd.writeUInt16LE(entries.length, 8);
  eocd.writeUInt16LE(entries.length, 10);
  eocd.writeUInt32LE(cdBuf.length, 12);
  eocd.writeUInt32LE(offset, 16);
  eocd.writeUInt16LE(0, 20);
  return Buffer.concat([...chunks, cdBuf, eocd]);
}
export function readZipEntries(buf: Buffer, password?: string): Map<string, Buffer> {
  const out = new Map<string, Buffer>();
  let eocd = -1;
  for (let i = buf.length - 22; i >= 0 && i >= buf.length - 22 - 65535; i--) {
    if (buf.readUInt32LE(i) === 0x06054b50) { eocd = i; break; }
  }
  if (eocd < 0) throw new Error("不是有效的 zip");
  const count = buf.readUInt16LE(eocd + 10);
  let cdOff = buf.readUInt32LE(eocd + 16);
  for (let n = 0; n < count; n++) {
    if (buf.readUInt32LE(cdOff) !== 0x02014b50) throw new Error("zip 中央目录损坏");
    const flags = buf.readUInt16LE(cdOff + 8);
    const method = buf.readUInt16LE(cdOff + 10);
    const crc = buf.readUInt32LE(cdOff + 16);
    const compSize = buf.readUInt32LE(cdOff + 20);
    const nameLen = buf.readUInt16LE(cdOff + 28);
    const extraLen = buf.readUInt16LE(cdOff + 30);
    const commentLen = buf.readUInt16LE(cdOff + 32);
    const localOff = buf.readUInt32LE(cdOff + 42);
    const name = buf.subarray(cdOff + 46, cdOff + 46 + nameLen).toString("utf8");
    if (buf.readUInt32LE(localOff) !== 0x04034b50) throw new Error("zip 本地头损坏");
    const lNameLen = buf.readUInt16LE(localOff + 26);
    const lExtraLen = buf.readUInt16LE(localOff + 28);
    const dataStart = localOff + 30 + lNameLen + lExtraLen;
    let comp = buf.subarray(dataStart, dataStart + compSize);
    if (flags & 0x0001) {
      if (password === undefined) throw new Error("加密 zip 需要密码");
      const plain = zipCrypt(comp, password, false);
      if (plain.length < 12) throw new Error("zip 加密数据不完整");
      comp = plain.subarray(12);
    }
    let data: Buffer;
    if (method === 0) data = comp;
    else if (method === 8) data = zlib.inflateRawSync(comp);
    else throw new Error("unsupported zip method " + method);
    if (crc32Buf(data) !== crc) throw new Error("zip 密码错误或校验失败");
    out.set(name, data);
    cdOff += 46 + nameLen + extraLen + commentLen;
  }
  return out;
}
export function unzipArchiveBytes(blob: Buffer, password: string): { messages: ChatMessage[]; meta: any } {
  const entries = readZipEntries(blob, password);
  const messages: ChatMessage[] = [];
  const mraw = entries.get("messages.jsonl");
  if (mraw) {
    for (const line of mraw.toString("utf8").split(/\r?\n/)) {
      const t = line.trim();
      if (!t) continue;
      try {
        const m = JSON.parse(t);
        if (m && (m.role === "user" || m.role === "assistant") && typeof m.content === "string") {
          messages.push({ role: m.role, content: m.content, ...(m.timestamp ? { timestamp: m.timestamp } : {}) });
        }
      } catch {}
    }
  }
  let meta: any = {};
  const met = entries.get("meta.json");
  if (met) { try { meta = JSON.parse(met.toString("utf8")); } catch {} }
  return { messages, meta };
}

// ---------- 归档命名 / 前十条总结 ----------
function datePrefix(d = new Date()): string {
  return `${d.getFullYear()}${String(d.getMonth() + 1).padStart(2, "0")}${String(d.getDate()).padStart(2, "0")}`;
}
function cleanForTitle(s: string): string {
  return String(s || "")
    .replace(/```[\s\S]*?```/g, " ")
    .replace(/`[^`]*`/g, " ")
    .replace(/https?:\/\/\S+/g, " ")
    .replace(/[A-Za-z]:\\\S+|\/[\w./-]+/g, " ")
    .replace(/[^\u4e00-\u9fffA-Za-z0-9]+/g, " ")
    .replace(/\s+/g, " ")
    .trim();
}
const TITLE_STOP = new Set([
  "帮我", "帮忙", "一下", "可以", "能不能", "麻烦", "谢谢", "这个", "那个", "什么", "怎么", "如何",
  "为什么", "请你", "我想", "我要", "需要", "现在", "然后", "但是", "因为", "所以", "如果", "就是",
  "还是", "已经", "没有", "不是", "我们", "你们", "他们", "这里", "那里", "一些", "一个", "进行",
  "通过", "关于", "以及", "或者", "并且", "而且", "不过", "接着", "最后", "开始", "继续", "好的",
  "明白", "知道", "问题", "东西", "时候", "地方", "事情", "请问", "能否", "给我", "你的", "我的",
  "the", "and", "for", "with", "this", "that", "from", "you", "are", "please",
]);
const TITLE_STOP_CHARS = new Set("我你他她它们的了是在有请帮一下这那什么怎么如何可以能否麻烦谢谢把将给被就也都很还又再才只吗呢吧啊呀哦嗯和与及或但而因所如若则于对为向从到以之其此该本各每".split(""));
function sanitizeTopic(s: string, limit = 80): string {
  let out = "";
  for (const ch of String(s || "").trim()) {
    if (/[A-Za-z0-9\u4e00-\u9fff\-_. ]/.test(ch)) out += ch;
  }
  out = out.replace(/^[ .]+|[ .]+$/g, "").slice(0, limit).replace(/[ .]+$/g, "").replace(/^[ .]+/g, "");
  return out || "对话";
}
function compactTitle(s: string, limit = 10): string {
  return Array.from(String(s || "").replace(/[^A-Za-z0-9\u4e00-\u9fff]/g, "")).slice(0, limit).join("") || "对话";
}
export function summarizeChatTitle(messages: ChatMessage[]): string {
  // 只取前十条用户消息（以及前十条助手回复的上下文）来命名；标题最多 10 个字。
  const msgs = (messages || []).filter((m) => m.role === "user" || m.role === "assistant");
  const users = msgs.filter((m) => m.role === "user").slice(0, 10);
  const stripLead = (s: string): string => {
    let out = cleanForTitle(s);
    for (let i = 0; i < 3; i++) {
      const prev = out;
      out = out.replace(/^(?:(?:请|帮我|帮忙|麻烦|能不能|可以|我想|我要|我想让你|请你|给我|你来|你能|继续|好的|你好|在吗|谢谢|把|将|关于|对于|一下|写一个|写个|写|做一个|做个|做|生成|创建|实现|制作|开发|设计)[\s，,。！!？?]*)+/, "");
      out = out.replace(/^(?:把|将|关于|对于|一下)[\s，,。！!？?]*/,"").trim();
      if (out === prev) break;
    }
    return out;
  };
  const pickPhrase = (text: string): string => {
    const t = stripLead(text);
    const clauses = t.split(/[，,。.!！？?；;：:\n]+/).map((x) => stripLead(x)).filter(Boolean);
    for (const c of clauses) {
      const cjk = (c.match(/[\u4e00-\u9fff]/g) || []).length;
      if (cjk >= 2 || /[A-Za-z]{2,}/.test(c)) return c;
    }
    return "";
  };
  // 优先用最早一条有实质内容的用户消息，避免把“你好/继续”等口水话当标题。
  for (const m of users) {
    const phrase = pickPhrase(contentToText(m.content));
    if (!phrase) continue;
    const title = compactTitle(phrase, 10);
    if (title && title !== "对话") return title;
  }
  // 没有用户消息（极少见）时用助手的第一句。
  for (const m of msgs.slice(0, 10)) {
    const phrase = pickPhrase(contentToText(m.content));
    if (!phrase) continue;
    const title = compactTitle(phrase, 10);
    if (title && title !== "对话") return title;
  }
  return "对话";
}

function uniqueArchiveFile(dir: string, title: string): { topic: string; file: string } {
  const base = compactTitle(title, 10);
  let topic = base;
  let n = 1;
  while (true) {
    const file = `${datePrefix()}_${topic}.zip`;
    if (!fs.existsSync(path.join(dir, file))) return { topic, file };
    n++;
    const suffix = `_${n}`;
    topic = compactTitle(base, Math.max(1, 10 - suffix.length)) + suffix;
  }
}
function chatTopicOf(fileName: string): string {
  const base = fileName.toLowerCase().endsWith(".zip") ? fileName.slice(0, -4) : fileName;
  const m = base.match(/^\d{8}_(.+)$/);
  return m ? m[1] : base;
}

// ---------- 读取当前会话 ----------
function contentToText(content: any): string {
  if (typeof content === "string") return content;
  if (Array.isArray(content)) {
    return content.map((b: any) => {
      if (typeof b === "string") return b;
      if (b && b.type === "text" && typeof b.text === "string") return b.text;
      return "";
    }).filter(Boolean).join("\n");
  }
  return "";
}
function messagesFromRawFile(file: string): ChatMessage[] {
  const out: ChatMessage[] = [];
  try {
    const lines = fs.readFileSync(file, "utf8").split(/\r?\n/);
    for (const line of lines) {
      if (!line.trim()) continue;
      let obj: any;
      try { obj = JSON.parse(line); } catch { continue; }
      if (obj?.type && obj.type !== "message") continue;
      const m = obj?.message || obj;
      if (!m || (m.role !== "user" && m.role !== "assistant")) continue;
      const text = contentToText(m.content).trim();
      if (!text) continue;
      out.push({ role: m.role, content: text, ...(typeof m.timestamp === "number" ? { timestamp: m.timestamp } : {}) });
    }
  } catch {}
  return out;
}
function collectSessionMessages(ctx: any, sessionFile: string): ChatMessage[] {
  const sm = ctx?.sessionManager;
  if (sm && typeof sm.getBranch === "function") {
    try {
      const branch = sm.getBranch();
      const out: ChatMessage[] = [];
      for (const entry of Array.isArray(branch) ? branch : []) {
        if (entry?.type !== "message") continue;
        const m = entry.message || entry;
        if (!m || (m.role !== "user" && m.role !== "assistant")) continue;
        const text = contentToText(m.content).trim();
        if (!text) continue;
        out.push({ role: m.role, content: text, ...(typeof m.timestamp === "number" ? { timestamp: m.timestamp } : {}) });
      }
      if (out.length) return out;
    } catch {}
  }
  return messagesFromRawFile(sessionFile);
}
function isInsideDir(file: string, dir: string): boolean {
  try {
    const rel = path.relative(path.resolve(dir), path.resolve(file));
    return !!rel && !rel.startsWith("..") && !path.isAbsolute(rel);
  } catch { return false; }
}
function parseMessagesFromArchive(blob: Buffer, password: string): { messages: ChatMessage[]; meta: any } {
  return unzipArchiveBytes(blob, password);
}

// ---------- 交互输入 ----------
async function askHidden(ctx: any, title: string): Promise<string | undefined> {
  const mode = ctx?.mode;
  if (mode !== "tui" || !ctx?.ui?.custom) {
    try {
      if (typeof ctx?.ui?.input !== "function") return undefined;
      const v = await ctx.ui.input(title);
      return v === undefined ? undefined : String(v);
    } catch {
      return undefined;
    }
  }
  let truncate: (s: string, w: number) => string = (s) => s;
  try {
    const mod: any = await import("@earendil-works/pi-tui");
    if (typeof mod?.truncateToWidth === "function") truncate = mod.truncateToWidth;
  } catch {}
  return await ctx.ui.custom(
    (tui: any, theme: any, keybindings: any, done: (v: string | undefined) => void) => {
      let value = "";
      let cachedWidth: number | undefined;
      let cachedLines: string[] | undefined;
      const invalidate = () => { cachedWidth = undefined; cachedLines = undefined; };
      return {
        render(width: number): string[] {
          if (cachedLines && cachedWidth === width) return cachedLines;
          const masked = "•".repeat(Math.min(value.length, 40)) + (value.length > 40 ? "…" : "");
          cachedLines = [
            theme.fg("accent", title),
            `  ${masked}`,
            theme.fg("dim", "输入不回显 · Enter 确认 · Esc 取消"),
          ].map((l: string) => truncate(l, Math.max(10, width)));
          cachedWidth = width;
          return cachedLines;
        },
        handleInput(data: string): void {
          if (keybindings?.matches?.(data, "tui.select.cancel") || data === "\x1b") { done(undefined); return; }
          if (data === "\r" || data === "\n" || keybindings?.matches?.(data, "tui.select.confirm")) { done(value); return; }
          if (data === "\x7f" || data === "\b") value = value.slice(0, -1);
          else if (data === "\x15") value = "";
          else if (typeof data === "string" && data.length > 0 && data >= " ") value += data;
          invalidate();
          tui.requestRender();
        },
        invalidate,
      };
    },
    { blocked: { kind: "auth", message: title } },
  );
}
async function askConfirm(ctx: any, title: string, body: string): Promise<boolean> {
  try {
    if (typeof ctx?.ui?.confirm === "function") return !!(await ctx.ui.confirm(title, body));
  } catch {}
  const v = await askHidden(ctx, `${title}\n${body}\n输入 y 确认，其他取消:`);
  return /^y$/i.test(String(v || "").trim());
}
function cleanupCommandHistory(ctx: any, re: RegExp): void {
  try {
    const ed: any = ctx?.editor;
    if (ed && Array.isArray(ed.history)) {
      for (let i = ed.history.length - 1; i >= 0; i--) {
        if (re.test(String(ed.history[i]))) ed.history.splice(i, 1);
      }
    }
    ctx?.ui?.setEditorText?.("");
  } catch {}
}
function splitArgs(s: string): string[] {
  const out: string[] = [];
  const re = /"((?:[^"\\]|\\.)*)"|'([^']*)'|(\S+)/g;
  let m: RegExpExecArray | null;
  while ((m = re.exec(s)) !== null) {
    out.push(m[1] !== undefined ? m[1].replace(/\\"/g, '"') : m[2] !== undefined ? m[2] : m[3]);
  }
  return out;
}

// ---------- 归档：所有对话共用一个加密 zip（聊天记录.zip） ----------
const UNIFIED_NAME = "聊天记录.zip";
const UNIFIED_VERSION = 1;
const CONV_DIR = "conversations";
type ConvMeta = { id: string; topic: string; file: string; count: number; created: string; updated: string };
type ConvIndex = { v: number; updated: string; conversations: ConvMeta[] };
type ConvStore = { index: ConvIndex; entries: Map<string, Buffer> };

function unifiedArchivePath(): string {
  return path.join(chatSessionDir(), UNIFIED_NAME);
}
function nowIso(): string { return new Date().toISOString(); }
function newConvId(): string {
  return `c_${Date.now().toString(36)}_${crypto.randomBytes(4).toString("hex")}`;
}
function emptyConvIndex(): ConvIndex {
  return { v: UNIFIED_VERSION, updated: nowIso(), conversations: [] };
}
function parseMessagesJsonl(raw: Buffer | string): ChatMessage[] {
  const out: ChatMessage[] = [];
  const lines = Buffer.isBuffer(raw) ? raw.toString("utf8").split(/\r?\n/) : String(raw).split(/\r?\n/);
  for (const line of lines) {
    const t = line.trim();
    if (!t) continue;
    try {
      const m = JSON.parse(t);
      if (m && (m.role === "user" || m.role === "assistant") && typeof m.content === "string") {
        out.push({ role: m.role, content: m.content, ...(typeof m.timestamp === "number" ? { timestamp: m.timestamp } : {}) });
      }
    } catch {}
  }
  return out;
}
function messagesToJsonl(msgs: ChatMessage[]): string {
  return msgs.map((m) => JSON.stringify({ role: m.role, content: m.content, ...(typeof m.timestamp === "number" ? { timestamp: m.timestamp } : {}) })).join("\n") + "\n";
}
function readConvStore(key: string): ConvStore {
  const p = unifiedArchivePath();
  let entries = new Map<string, Buffer>();
  if (fs.existsSync(p)) entries = readZipEntries(fs.readFileSync(p), key);
  let index = emptyConvIndex();
  const ib = entries.get("index.json");
  if (ib) {
    try {
      const j = JSON.parse(ib.toString("utf8"));
      if (j && Array.isArray(j.conversations)) {
        index = {
          v: Number(j.v) || UNIFIED_VERSION,
          updated: String(j.updated || nowIso()),
          conversations: j.conversations.filter((c: any) =>
            c && typeof c.id === "string" && typeof c.topic === "string" && typeof c.file === "string"
          ).map((c: any) => ({
            id: c.id, topic: c.topic, file: c.file, count: Number(c.count) || 0,
            created: String(c.created || nowIso()), updated: String(c.updated || nowIso()),
          })),
        };
      }
    } catch {}
  }
  return { index, entries };
}
function writeConvStore(store: ConvStore, key: string): void {
  store.index.v = UNIFIED_VERSION;
  store.index.updated = nowIso();
  const valid = store.index.conversations.filter((c) => store.entries.has(c.file));
  store.index.conversations = valid;
  const out: ZipEntry[] = [{ name: "index.json", data: Buffer.from(JSON.stringify(store.index, null, 2) + "\n", "utf8") }];
  for (const c of valid) {
    const data = store.entries.get(c.file);
    if (data) out.push({ name: c.file, data });
  }
  const zip = writeZipEntries(out, key);
  const p = unifiedArchivePath();
  fs.mkdirSync(path.dirname(p), { recursive: true });
  const tmp = p + ".tmp." + process.pid;
  fs.writeFileSync(tmp, zip, { mode: 0o600 });
  try { fs.chmodSync(tmp, 0o600); } catch {}
  fs.renameSync(tmp, p);
  // 写入后立刻验证能解开且每个对话都在
  const check = readConvStore(key);
  for (const c of valid) {
    if (!check.entries.has(c.file)) throw new Error("聊天记录.zip 校验失败：缺少对话文件 " + c.file);
  }
}
function topicToFile(topic: string): string {
  return `${CONV_DIR}/${sanitizeTopic(topic, 80)}.jsonl`;
}
function uniqueTopicForIndex(index: ConvIndex, baseTopic: string, limit = 10, skipId?: string): { topic: string; file: string } {
  const base = limit > 10 ? sanitizeTopic(baseTopic, limit) : (compactTitle(baseTopic, limit) || "对话");
  let n = 1;
  let topic = base;
  while (true) {
    const file = topicToFile(topic);
    const conflict = index.conversations.some((c) => c.id !== skipId && (c.topic === topic || c.file === file));
    if (!conflict) return { topic, file };
    n++;
    const suffix = `_${n}`;
    topic = limit > 10
      ? sanitizeTopic(base, Math.max(1, limit - suffix.length)) + suffix
      : compactTitle(base, Math.max(1, limit - suffix.length)) + suffix;
  }
}
function legacyZipFiles(): string[] {
  try {
    return fs.readdirSync(chatSessionDir()).filter((f) => f.toLowerCase().endsWith(".zip") && f !== UNIFIED_NAME);
  } catch { return []; }
}
function migrateLegacyZips(key: string): { migrated: number; failed: string[] } {
  const files = legacyZipFiles();
  if (!files.length) return { migrated: 0, failed: [] };
  let store: ConvStore;
  try { store = readConvStore(key); } catch { return { migrated: 0, failed: files }; }
  const done: string[] = [];
  const failed: string[] = [];
  let changed = false;
  for (const fn of files) {
    try {
      const blob = fs.readFileSync(path.join(chatSessionDir(), fn));
      const ent = readZipEntries(blob, key);
      const mraw = ent.get("messages.jsonl");
      if (!mraw) throw new Error("缺少 messages.jsonl");
      const msgs = parseMessagesJsonl(mraw);
      if (!msgs.length) throw new Error("空对话");
      let meta: any = {};
      const mb = ent.get("meta.json");
      if (mb) { try { meta = JSON.parse(mb.toString("utf8")); } catch {} }
      const baseTopic = meta.topic || chatTopicOf(fn) || summarizeChatTitle(msgs) || "对话";
      const { topic, file } = uniqueTopicForIndex(store.index, String(baseTopic), 80);
      const id = (typeof meta.id === "string" && meta.id) ? meta.id : newConvId();
      const created = meta.created || nowIso();
      store.entries.set(file, Buffer.from(messagesToJsonl(msgs), "utf8"));
      store.index.conversations.push({ id, topic, file, count: msgs.length, created, updated: nowIso() });
      done.push(fn);
      changed = true;
    } catch (e: any) {
      failed.push(fn);
      logChat(`旧分文件存档迁移失败 ${fn}: ${e?.message || e}`);
    }
  }
  if (changed) {
    writeConvStore(store, key);
    for (const fn of done) {
      try { fs.unlinkSync(path.join(chatSessionDir(), fn)); } catch {}
    }
    logChat(`旧分文件存档合并到 ${UNIFIED_NAME}: ${done.length} 个`);
  }
  return { migrated: done.length, failed };
}
function safeMigrateLegacy(key: string): void {
  try {
    const r = migrateLegacyZips(key);
    if (r.failed.length) logChat(`旧分文件存档未合并: ${r.failed.join(", ")}`);
  } catch (e: any) {
    logChat("旧分文件存档合并异常: " + (e?.message || e));
  }
}

// 记录“当前活跃 Pi 会话文件 → 归档中的对话 id/标题”，用于恢复后继续更新同一个对话而不是重复生成。
function sessionMapFile(): string { return path.join(chatConfigDir(), "session-map.json"); }
type SessionMapping = { id: string; topic: string };
function readSessionMap(): Record<string, SessionMapping> {
  try {
    const d = JSON.parse(fs.readFileSync(sessionMapFile(), "utf8"));
    return d && typeof d === "object" ? d : {};
  } catch { return {}; }
}
function writeSessionMap(m: Record<string, SessionMapping>): void {
  const p = sessionMapFile();
  fs.mkdirSync(path.dirname(p), { recursive: true, mode: 0o700 });
  const tmp = p + ".tmp." + process.pid;
  fs.writeFileSync(tmp, JSON.stringify(m, null, 2) + "\n", { mode: 0o600 });
  try { fs.chmodSync(tmp, 0o600); } catch {}
  fs.renameSync(tmp, p);
}
function rememberSession(sessionFile: string | undefined, mapping: SessionMapping): void {
  if (!sessionFile) return;
  try {
    const m = readSessionMap();
    m[path.resolve(sessionFile)] = mapping;
    writeSessionMap(m);
  } catch {}
}
function takeSessionMapping(sessionFile: string): SessionMapping | null {
  try {
    const m = readSessionMap();
    const k = path.resolve(sessionFile);
    const v = m[k];
    if (v && typeof v.id === "string") { delete m[k]; writeSessionMap(m); return v; }
  } catch {}
  return null;
}
function restoreSessionMapping(sessionFile: string, mapping: SessionMapping): void {
  try {
    const m = readSessionMap();
    m[path.resolve(sessionFile)] = mapping;
    writeSessionMap(m);
  } catch {}
}

// ---------- 归档 ----------
export async function finalizeChatSession(ctx: any, opts: any = {}): Promise<{ ok: boolean; file?: string; topic?: string; message: string }> {
  let sessionFile = "";
  let takenMapping: SessionMapping | null = null;
  try {
    const interactive = !!opts.interactive;
    try { sessionFile = String(ctx?.sessionManager?.getSessionFile?.() || ""); } catch {}
    if (!sessionFile) return { ok: true, message: "当前不是持久会话，未生成压缩包" };
    if (!fs.existsSync(sessionFile)) return { ok: true, message: "会话文件已归档或不存在" };
    const msgs = collectSessionMessages(ctx, sessionFile);
    const dir = chatSessionDir();
    if (!msgs.length) {
      try { if (isInsideDir(sessionFile, dir)) fs.unlinkSync(sessionFile); } catch {}
      return { ok: true, message: "空对话，未生成压缩包" };
    }
    if (!hasCredentials()) {
      if (interactive) {
        const ok = await ensureChatCredential(ctx);
        if (!ok) return { ok: false, message: "未设置盐与加密密码，未生成 zip" };
      } else {
        logChat("跳过归档：未设置盐与加密密码");
        return { ok: false, message: "未设置加密密码（请先 /chat setting）" };
      }
    }
    const key = readStoredKey();
    if (!key) return { ok: false, message: "未设置加密密钥（请先 /chat setting）" };
    fs.mkdirSync(dir, { recursive: true });
    safeMigrateLegacy(key);
    const store = readConvStore(key);
    takenMapping = takeSessionMapping(sessionFile);
    let entry: ConvMeta | null = null;
    if (takenMapping?.id) entry = store.index.conversations.find((c) => c.id === takenMapping!.id) || null;
    const now = nowIso();
    if (!entry) {
      const baseTopic = takenMapping?.topic ? compactTitle(takenMapping.topic, 10) : summarizeChatTitle(msgs);
      const uniq = uniqueTopicForIndex(store.index, baseTopic, 10);
      entry = { id: newConvId(), topic: uniq.topic, file: uniq.file, count: msgs.length, created: now, updated: now };
      store.index.conversations.push(entry);
    } else {
      entry.count = msgs.length;
      entry.updated = now;
    }
    store.entries.set(entry.file, Buffer.from(messagesToJsonl(msgs), "utf8"));
    writeConvStore(store, key);
    const check = readConvStore(key);
    const ce = check.index.conversations.find((c) => c.id === entry!.id);
    if (!ce || !check.entries.has(ce.file)) throw new Error("归档校验失败");
    if (parseMessagesJsonl(check.entries.get(ce.file)!).length !== msgs.length) throw new Error("归档条数校验失败");
    if (isInsideDir(sessionFile, dir)) {
      try { fs.unlinkSync(sessionFile); } catch {}
    }
    logChat(`归档到 ${UNIFIED_NAME}: ${entry.topic} ${msgs.length} 条，共 ${check.index.conversations.length} 个对话`);
    return {
      ok: true, file: unifiedArchivePath(), topic: entry.topic,
      message: `已保存加密对话「${entry.topic}」到 ${UNIFIED_NAME}（共 ${check.index.conversations.length} 个对话，当前 ${msgs.length} 条）`,
    };
  } catch (e: any) {
    if (sessionFile && takenMapping) restoreSessionMapping(sessionFile, takenMapping);
    logChat("归档失败: " + (e?.stack || e));
    return { ok: false, message: `保存加密对话失败：${e?.message || e}` };
  }
}
function reencryptArchives(oldKey: string, newKey: string): { ok: boolean; message: string } {
  const dir = chatSessionDir();
  let files: string[] = [];
  try { files = fs.readdirSync(dir).filter((f) => f.toLowerCase().endsWith(".zip")); } catch {}
  if (!files.length) return { ok: true, message: "没有旧存档需要迁移" };
  const staged: Array<{ fn: string; tmp: string; data: Buffer }> = [];
  try {
    for (const fn of files) {
      const p = path.join(dir, fn);
      const blob = fs.readFileSync(p);
      let entries: Map<string, Buffer>;
      try { entries = readZipEntries(blob, oldKey); } catch { return { ok: false, message: `旧存档 ${fn} 无法用当前密钥解开，已取消修改` }; }
      const list: ZipEntry[] = Array.from(entries.entries()).map(([name, data]) => ({ name, data }));
      const zip = writeZipEntries(list, newKey);
      const tmp = p + ".tmp.migrate." + process.pid;
      fs.writeFileSync(tmp, zip, { mode: 0o600 });
      try { fs.chmodSync(tmp, 0o600); } catch {}
      staged.push({ fn, tmp, data: zip });
    }
    for (const st of staged) {
      const p = path.join(dir, st.fn);
      readZipEntries(st.data, newKey);
      fs.renameSync(st.tmp, p);
      try { fs.chmodSync(p, 0o600); } catch {}
    }
    return { ok: true, message: `已重新加密 ${staged.length} 个存档` };
  } catch (e: any) {
    for (const st of staged) { try { fs.unlinkSync(st.tmp); } catch {} }
    return { ok: false, message: e?.message || String(e) };
  }
}

// ---------- 设置 / 校验 ----------
async function chatSetting(ctx: any): Promise<void> {
  const oldSalt = readStoredSalt();
  const oldKey = readStoredKey();
  const saltIn = await askHidden(ctx, oldSalt ? `盐（公开参数；直接回车保留当前盐）:` : `设置盐（公开参数，用于计算 zip 密码哈希）:`);
  if (saltIn === undefined) return;
  const salt = String(saltIn).trim() || oldSalt;
  if (!salt) { ctx.ui?.notify?.("盐不能为空", "error"); return; }
  const pw = await askHidden(ctx, "设置加密密码（不回显）:");
  if (pw === undefined) return;
  if (!String(pw)) { ctx.ui?.notify?.("密码不能为空", "error"); return; }
  const pw2 = await askHidden(ctx, "再次输入密码（不回显）:");
  if (pw2 === undefined) return;
  if (String(pw) !== String(pw2)) { ctx.ui?.notify?.("两次密码不一致，未修改", "error"); return; }
  const newKey = deriveArchiveHash(String(pw), salt);
  if (oldKey && oldKey !== newKey) {
    const mig = reencryptArchives(oldKey, newKey);
    if (!mig.ok) { ctx.ui?.notify?.(`修改未生效：${mig.message}`, "error"); return; }
  }
  saveCredentials(salt, newKey);
  ctx.ui?.notify?.(
    [
      "已保存盐与加密设置。",
      `盐（公开参数，可记录用于手动解压）：${salt}`,
      `zip 密码 = PBKDF2-HMAC-SHA256(密码, 盐, ${PBKDF2_ITER}, ${PBKDF2_DKLEN} 字节) 的十六进制字符串。`,
      "手动解压时不能直接输入原密码；先算哈希，再把哈希作为 zip 密码。",
      `盐文件：${saltPath()}`,
      `所有对话保存在一个压缩包：${unifiedArchivePath()}`,
    ].join("\n"),
    "info",
  );
}
export async function ensureChatCredential(ctx: any): Promise<boolean> {
  if (hasCredentials()) return true;
  try {
    ctx?.ui?.notify?.("尚未设置加密对话：请设置盐与密码；设置后退出/切换会自动保存加密 zip。", "info");
    await chatSetting(ctx);
  } catch {}
  return hasCredentials();
}
function findConversation(index: ConvIndex, nameRaw: string): ConvMeta | undefined {
  const name = String(nameRaw || "").trim();
  if (!name) return undefined;
  const baseOf = (f: string) => path.basename(f).replace(/\.jsonl$/i, "");
  for (const c of index.conversations) {
    if (name === c.topic || name === c.file || name === baseOf(c.file)) return c;
  }
  for (const c of index.conversations) {
    if (c.topic.includes(name) || baseOf(c.file).includes(name)) return c;
  }
  return undefined;
}
export function resolveArchive(nameRaw: string): string {
  try {
    const key = readStoredKey();
    if (!key) return "";
    const store = readConvStore(key);
    return findConversation(store.index, nameRaw) ? unifiedArchivePath() : "";
  } catch { return ""; }
}
async function listChatArchives(ctx: any): Promise<void> {
  if (!hasCredentials()) { ctx.ui?.notify?.("尚未设置盐与密码，请先输入 /chat setting", "info"); return; }
  const pw = await askHidden(ctx, "密码（不回显）:");
  if (pw === undefined) return;
  const hash = deriveArchiveHash(String(pw), readStoredSalt());
  safeMigrateLegacy(hash);
  let store: ConvStore | null = null;
  try { store = readConvStore(hash); } catch { ctx.ui?.notify?.("密码错误或存档损坏", "error"); return; }
  if (!store || !store.index.conversations.length) {
    if (!fs.existsSync(unifiedArchivePath()) && legacyZipFiles().length) {
      ctx.ui?.notify?.("密码错误，或有旧存档不是新的标准加密 zip，无法读取。", "error");
    } else {
      ctx.ui?.notify?.(`聊天记录为空：${unifiedArchivePath()}`, "info");
    }
    return;
  }
  let size = 0;
  try { size = fs.statSync(unifiedArchivePath()).size; } catch {}
  const list = store.index.conversations.slice().sort((a, b) => String(b.updated || "").localeCompare(String(a.updated || "")) || a.topic.localeCompare(b.topic));
  const lines = [
    "加密聊天记录（所有对话共用一个 zip）：",
    `文件：${UNIFIED_NAME}（${(size / 1024).toFixed(1)}KB，共 ${list.length} 个对话）`,
  ];
  list.forEach((c, i) => lines.push(`  ${i + 1}. ${c.topic}（${c.count} 条）`));
  lines.push("", "用法：/chat <名字> 恢复；/kill chat <名字> 删除；/name chat <旧名> <新名> 改名");
  ctx.ui?.notify?.(lines.join("\n"), "info");
}
async function restoreChat(name: string, ctx: any, opts: any): Promise<void> {
  if (!hasCredentials()) { ctx.ui?.notify?.("尚未设置盐与密码，请先输入 /chat setting", "info"); return; }
  const pw = await askHidden(ctx, "密码（不回显）:");
  if (pw === undefined) return;
  const hash = deriveArchiveHash(String(pw), readStoredSalt());
  safeMigrateLegacy(hash);
  let store: ConvStore;
  try { store = readConvStore(hash); } catch { ctx.ui?.notify?.("密码错误或存档损坏", "error"); return; }
  const entry = findConversation(store.index, name);
  if (!entry) { ctx.ui?.notify?.(`找不到对话：${name}`, "error"); return; }
  const raw = store.entries.get(entry.file);
  if (!raw) { ctx.ui?.notify?.("对话文件缺失", "error"); return; }
  const msgs = parseMessagesJsonl(raw);
  if (!msgs.length) { ctx.ui?.notify?.(`对话「${entry.topic}」为空`, "info"); return; }
  const lines = [`已解开对话「${entry.topic}」（${msgs.length} 条），正在导入...`, ""];
  for (const m of msgs.slice(-20)) {
    const role = m.role === "user" ? "你" : "尘";
    lines.push(`[${role}] ${String(m.content).replace(/\n/g, " ").slice(0, 120)}`);
  }
  ctx.ui?.notify?.(lines.join("\n"), "info");
  try {
    const now = Date.now();
    await ctx.newSession({
      withSession: async (newCtx: any) => {
        const sm = newCtx?.sessionManager;
        if (!sm?.appendMessage) return;
        for (let i = 0; i < msgs.length; i++) {
          const m = msgs[i];
          const content = [{ type: "text", text: String(m.content ?? "") }];
          let entryMsg: any;
          if (m.role === "assistant") {
            entryMsg = {
              role: "assistant", content, api: "openai-completions",
              provider: opts?.provider || "chen", model: opts?.model || "尘",
              usage: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
              stopReason: "stop", timestamp: now + i,
            };
          } else {
            entryMsg = { role: "user", content, timestamp: now + i };
          }
          try { sm.appendMessage(entryMsg); } catch {}
        }
        try {
          const sf = String(newCtx?.sessionManager?.getSessionFile?.() || "");
          if (sf) rememberSession(sf, { id: entry.id, topic: entry.topic });
        } catch {}
      },
    });
  } catch (e: any) {
    ctx.ui?.notify?.(`写入会话失败：${e?.message || e}`, "warning");
  }
}
async function renameChat(oldName: string, newName: string, ctx: any): Promise<void> {
  oldName = String(oldName || "").trim();
  newName = String(newName || "").trim();
  if (!oldName || !newName) { ctx.ui?.notify?.("用法：/name chat <旧对话名称> <新对话名称>（回车后输入密码）", "info"); return; }
  if (!hasCredentials()) { ctx.ui?.notify?.("尚未设置盐与密码，请先输入 /chat setting", "info"); return; }
  const pw = await askHidden(ctx, "密码（不回显）:");
  if (pw === undefined) return;
  const hash = deriveArchiveHash(String(pw), readStoredSalt());
  safeMigrateLegacy(hash);
  let store: ConvStore;
  try { store = readConvStore(hash); } catch { ctx.ui?.notify?.("密码错误或存档损坏", "error"); return; }
  const entry = findConversation(store.index, oldName);
  if (!entry) { ctx.ui?.notify?.(`找不到对话：${oldName}`, "error"); return; }
  const newTopic = sanitizeTopic(newName, 80);
  if (!newTopic) { ctx.ui?.notify?.("新名字为空", "error"); return; }
  if (newTopic === entry.topic) { ctx.ui?.notify?.(`对话名未变：${newTopic}`, "info"); return; }
  if (store.index.conversations.some((c) => c.id !== entry.id && c.topic === newTopic)) {
    ctx.ui?.notify?.(`目标已存在：${newTopic}`, "error"); return;
  }
  const newFile = topicToFile(newTopic);
  if (store.entries.has(newFile)) { ctx.ui?.notify?.(`目标已存在：${newTopic}`, "error"); return; }
  const raw = store.entries.get(entry.file);
  if (!raw) { ctx.ui?.notify?.("对话文件缺失", "error"); return; }
  try {
    store.entries.delete(entry.file);
    store.entries.set(newFile, raw);
    entry.topic = newTopic;
    entry.file = newFile;
    entry.updated = nowIso();
    writeConvStore(store, hash);
    ctx.ui?.notify?.(`已把「${oldName}」改名为「${newTopic}」（仍在 ${UNIFIED_NAME} 中）`, "info");
  } catch (e: any) {
    ctx.ui?.notify?.(`改名失败：${e?.message || e}`, "error");
  }
}
async function killChat(name: string, ctx: any): Promise<void> {
  name = String(name || "").trim();
  if (!name) { ctx.ui?.notify?.("用法：/kill chat <对话名称>", "info"); return; }
  if (!hasCredentials()) { ctx.ui?.notify?.("尚未设置盐与密码，请先输入 /chat setting", "info"); return; }
  const pw = await askHidden(ctx, "密码（不回显）:");
  if (pw === undefined) return;
  const hash = deriveArchiveHash(String(pw), readStoredSalt());
  safeMigrateLegacy(hash);
  let store: ConvStore;
  try { store = readConvStore(hash); } catch { ctx.ui?.notify?.("密码错误或存档损坏", "error"); return; }
  const entry = findConversation(store.index, name);
  if (!entry) { ctx.ui?.notify?.(`找不到对话：${name}`, "error"); return; }
  const ok = await askConfirm(ctx, "删除对话", `确定要删除对话「${entry.topic}」吗？（从 ${UNIFIED_NAME} 中移除，不能撤销）`);
  if (!ok) { ctx.ui?.notify?.("已取消删除", "info"); return; }
  try {
    store.index.conversations = store.index.conversations.filter((c) => c.id !== entry.id);
    store.entries.delete(entry.file);
    writeConvStore(store, hash);
    ctx.ui?.notify?.(`已删除对话「${entry.topic}」（${UNIFIED_NAME} 中剩余 ${store.index.conversations.length} 个对话）`, "info");
  } catch (e: any) {
    ctx.ui?.notify?.(`删除失败：${e?.message || e}`, "error");
  }
}

// ---------- 命令注册 ----------
export async function handleChatKill(args: string, ctx: any): Promise<boolean> {
  const raw = String(args || "").trim();
  if (raw !== "chat" && !raw.startsWith("chat ")) return false;
  const name = raw.slice(4).trim();
  await killChat(name, ctx);
  return true;
}
export function registerChatManager(pi: any, opts: any = {}): void {
  pi.on("session_start", async (_event: any, ctx: any) => {
    if (!hasCredentials()) {
      try { ctx.ui?.notify?.("尚未设置加密对话：输入 /chat setting 设置盐与密码；之后退出/切换会自动把全部聊天记录保存到 聊天记录.zip。", "info"); } catch {}
    }
  });
  pi.on("session_before_switch", async (_event: any, ctx: any) => {
    if (!hasCredentials()) {
      try { await ensureChatCredential(ctx); } catch {}
    }
  });
  pi.on("session_shutdown", async (event: any, ctx: any) => {
    try {
      const reason = String(event?.reason || "quit");
      if (reason === "reload" || reason === "fork") return;
      const r = await finalizeChatSession(ctx, { interactive: false, reason });
      if (r && !r.ok) logChat(`shutdown 归档跳过: ${r.message}`);
    } catch (e: any) {
      logChat("shutdown 归档异常: " + (e?.stack || e));
    }
  });
  pi.registerCommand("chat", {
    description: "加密对话管理：/chat setting 设置盐与密码；/chat 列对话；/chat <名字> 恢复（回车后输入密码）；删除用 /kill chat，改名用 /name chat",
    handler: async (args: string, ctx: any) => {
      cleanupCommandHistory(ctx, /^\/chat\b/);
      const raw = String(args || "").trim();
      const parts = splitArgs(raw);
      if (!raw) { await listChatArchives(ctx); return; }
      if (parts[0] === "setting") { await chatSetting(ctx); return; }
      if (parts[0] === "list") { await listChatArchives(ctx); return; }
      if (parts[0] === "kill") { await killChat(parts.slice(1).join(" "), ctx); return; }
      if (parts[0] === "restore") { await restoreChat(parts.slice(1).join(" "), ctx, opts); return; }
      // 兼容 /chat <名字> 恢复；名字含空格时先按完整 raw 匹配
      if (parts.length === 1) { await restoreChat(parts[0], ctx, opts); return; }
      if (resolveArchive(raw)) { await restoreChat(raw, ctx, opts); return; }
      await renameChat(parts[0], parts.slice(1).join(" "), ctx);
    },
  });
  pi.registerCommand("name", {
    description: "重命名加密对话：/name chat <旧对话名称> <新对话名称>（回车后输入密码，无需二次确认）",
    handler: async (args: string, ctx: any) => {
      cleanupCommandHistory(ctx, /^\/name\b/);
      const raw = String(args || "").trim();
      if (!raw.startsWith("chat ") && raw !== "chat") {
        ctx.ui?.notify?.("用法：/name chat <旧对话名称> <新对话名称>（回车后输入密码）", "info");
        return;
      }
      const rest = raw === "chat" ? "" : raw.slice(5).trim();
      const parts = splitArgs(rest);
      if (parts.length < 2) {
        ctx.ui?.notify?.("用法：/name chat <旧对话名称> <新对话名称>（回车后输入密码）", "info");
        return;
      }
      await renameChat(parts[0], parts.slice(1).join(" "), ctx);
    },
  });
}

export { chatSetting, listChatArchives, restoreChat, renameChat, killChat, readStoredSalt, readStoredKey, saveCredentials };

// Pi 会把 extensions/ 下所有 .ts 当扩展加载；共享模块自身不注册命令，仅作为 import 使用。
export default function () {}
