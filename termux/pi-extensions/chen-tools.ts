// Chen tools — Pi extension installed by chen-llm termux/deploy.sh
//
// Commands
//   /exit                  gracefully quit Pi (the chen launcher then stops the
//                          local llama-server it started; CHEN_KEEP_SERVER=1 keeps it)
//   /create-key NAME       create (or rotate) an API key for the local
//                          OpenAI-compatible endpoint (external clients)
//   /kill key NAME         remove an API key by name
//   /URL setting           regenerate the random 8-char URL suffix (not free
//                          input) and restart llama-server with the new prefix
//   /ctx [N]               show or change llama-server context size (default 328000);
//                          restarts llama-server and keeps the chat history
//   /t [N]                 show or change llama-server threads (default 2);
//                          restarts llama-server and keeps the chat history
//   /model                 switch between the local model (尘) and cloud models
//   /add-model             add an OpenAI-compatible cloud model (URL, model id, API
//                          key — key input is hidden / not echoed)
//   /models  /del-model    list or remove cloud models
//   /new                   start a fresh conversation (clears history)
//
// All config/secrets live outside the repository in ~/.config/chen:
//   api-keys.txt          local llama-server keys ("<name> <key>", mode 600)
//   api-keys.bare.txt     bare keys for llama-server --api-key-file (mode 600)
//   models.json           cloud models incl. their API keys (mode 600)
//   state.json            ctx/threads/selectedCloud/restartPending/resumeSession (600)
//   chen.env              key=value written by chen/start.sh (CHEN_CTX, CHEN_THREADS, ...)

import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import * as crypto from "node:crypto";
import * as zlib from "node:zlib";
import { spawn, spawnSync } from "node:child_process";

const DEFAULT_CTX = 328000;
const FALLBACK_CTX = 16384;
const DEFAULT_THREADS = 2;
const PENDING_RESTART_FILE = "restart.pending";

function chenConfigDir(): string {
  return path.join(os.homedir(), ".config", "chen");
}
function cfg(name: string): string {
  return path.join(chenConfigDir(), name);
}
function keysFile(): string {
  return cfg("api-keys.txt");
}
function modelsFile(): string {
  return cfg("models.json");
}
function stateFile(): string {
  return cfg("state.json");
}
function urlStateFile(): string {
  return cfg("url.json");
}

// ---- URL suffix (8 random letters/digits) shared with start.sh / chen --------
function randomSuffix(): string {
  const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
  const bytes = crypto.randomBytes(8);
  let out = "";
  for (let i = 0; i < 8; i++) out += alphabet[bytes[i] % alphabet.length];
  return out;
}
function readUrlState(): { suffix: string; public_base?: string; https?: boolean } {
  const d = readJson<any>(urlStateFile(), {});
  if (typeof d.suffix !== "string" || !/^[A-Za-z0-9]{8}$/.test(d.suffix)) {
    d.suffix = randomSuffix();
    writeJson(urlStateFile(), d);
  }
  return d;
}
function scheme(): string {
  try {
    return fs.existsSync(cfg("tls/key.pem")) && fs.existsSync(cfg("tls/cert.pem")) ? "https" : "http";
  } catch {
    return "http";
  }
}
function chenUrl(path = ""): string {
  const u = readUrlState();
  const p = String(path || "").replace(/^\/+/, "");
  const base = u.public_base ? String(u.public_base).replace(/\/+$/, "") : `${scheme()}://127.0.0.1:${port()}`;
  return `${base}/${u.suffix}${p ? "/" + p : ""}`;
}
// keep Pi's local provider baseUrl in sync with the current suffix/scheme
function syncModelsBaseUrl(): void {
  try {
    const mf = path.join(agentDir(), "models.json");
    if (!fs.existsSync(mf)) return;
    const data = readJson<any>(mf, null);
    if (!data || !data.providers || !data.providers.chen) return;
    data.providers.chen.baseUrl = chenUrl("v1");
    const tmp = mf + ".tmp." + process.pid;
    fs.writeFileSync(tmp, JSON.stringify(data, null, 2) + "\n");
    fs.renameSync(tmp, mf);
  } catch {}
}

function ensureDir(): void {
  fs.mkdirSync(chenConfigDir(), { recursive: true, mode: 0o700 });
}

function writePrivate(file: string, text: string): void {
  ensureDir();
  const tmp = file + ".tmp." + process.pid;
  fs.writeFileSync(tmp, text, { mode: 0o600 });
  fs.chmodSync(tmp, 0o600);
  fs.renameSync(tmp, file);
  try {
    fs.chmodSync(file, 0o600);
  } catch {}
}

function readJson<T = any>(file: string, fallback: T): T {
  try {
    if (!fs.existsSync(file)) return fallback;
    return JSON.parse(fs.readFileSync(file, "utf8")) as T;
  } catch {
    return fallback;
  }
}
function writeJson(file: string, data: any): void {
  writePrivate(file, JSON.stringify(data, null, 2) + "\n");
}

function readEnvFile(): Record<string, string> {
  const out: Record<string, string> = {};
  try {
    const f = cfg("chen.env");
    if (!fs.existsSync(f)) return out;
    for (const line of fs.readFileSync(f, "utf8").split(/\r?\n/)) {
      const m = line.match(/^([A-Za-z_][A-Za-z0-9_]*)=(.*)$/);
      if (m) out[m[1]] = m[2];
    }
  } catch {}
  return out;
}
function envVal(key: string, dflt: string): string {
  if (process.env[key]) return String(process.env[key]);
  const e = readEnvFile();
  if (e[key]) return e[key];
  return dflt;
}

function readEntries(file: string): string[] {
  if (!fs.existsSync(file)) return [];
  return fs
    .readFileSync(file, "utf8")
    .split(/\r?\n/)
    .map((l) => l.trim())
    .filter((l) => l && !l.startsWith("#"));
}

function sanitizeName(name: string): string {
  return name.replace(/\s+/g, "-").replace(/[^A-Za-z0-9_.-]/g, "").slice(0, 64) || "client";
}

function port(): number {
  const p = envVal("CHEN_PORT", "");
  if (p) return Number(p);
  try {
    const f = cfg("port");
    if (fs.existsSync(f)) {
      const v = Number(fs.readFileSync(f, "utf8").trim());
      if (v > 0) return v;
    }
  } catch {}
  return 8080;
}

function maestroScript(): string {
  // The companion script that knows how to (re)start llama-server with fallback.
  const candidates: string[] = [];
  const root = envVal("CHEN_REPO_ROOT", "");
  if (root) candidates.push(path.join(root, "termux", "maestro.sh"));
  candidates.push(path.join(chenConfigDir(), "maestro.sh"));
  for (const c of candidates) {
    try {
      if (fs.existsSync(c)) return c;
    } catch {}
  }
  return "";
}

function cloudModels(): any[] {
  const d = readJson<any>(modelsFile(), { providers: [] });
  if (Array.isArray(d.providers)) return d.providers;
  if (Array.isArray(d.models)) return d.models;
  return [];
}
function saveCloudModels(list: any[]): void {
  writeJson(modelsFile(), { providers: list });
}

function providerConfigFor(m: any): any {
  return {
    name: `cloud: ${m.name || m.id}`,
    baseUrl: String(m.baseUrl).replace(/\/+$/, ""),
    api: "openai-completions",
    apiKey: m.apiKey || "",
    models: [
      {
        id: m.id,
        name: m.name || m.id,
        reasoning: false,
        input: ["text"],
        cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        contextWindow: Number(m.contextWindow || 128000),
        maxTokens: Number(m.maxTokens || 8192),
      },
    ],
  };
}

function readCurrentCtxThreads(): { ctx: number; threads: number } {
  const st = readJson<any>(stateFile(), {});
  // Prefer requested (pending change) → actual (from maestro) → env file → defaults.
  const ctx = Number(st.requestedCtx || st.ctx || envVal("CHEN_CTX", "") || DEFAULT_CTX);
  const threads = Number(st.requestedThreads || st.threads || envVal("CHEN_THREADS", "") || DEFAULT_THREADS);
  return { ctx, threads };
}

function agentDir(): string {
  return envVal("PI_CODING_AGENT_DIR", path.join(os.homedir(), ".pi", "agent"));
}

// Keep Pi's model metadata (models.json contextWindow) in sync with the real
// llama-server --ctx-size, so the status line and compaction use the right size.
function syncModelsContextWindow(ctxSize: number): void {
  try {
    const ad = agentDir();
    const mf = path.join(ad, "models.json");
    if (!fs.existsSync(mf)) return;
    const data = readJson<any>(mf, null);
    if (!data || !data.providers || !data.providers.chen) return;
    const models = data.providers.chen.models;
    if (!Array.isArray(models)) return;
    let changed = false;
    for (const m of models) {
      if (m && m.id === "尘" && Number(m.contextWindow) !== ctxSize) {
        m.contextWindow = ctxSize;
        changed = true;
      }
    }
    if (changed) {
      // preserve original permissions of models.json (usually 644 user-owned)
      let mode = 0o644;
      try {
        mode = fs.statSync(mf).mode & 0o777;
      } catch {}
      const tmp = mf + ".tmp." + process.pid;
      fs.writeFileSync(tmp, JSON.stringify(data, null, 2) + "\n");
      try {
        fs.chmodSync(tmp, mode);
      } catch {}
      fs.renameSync(tmp, mf);
    }
  } catch {}
}

// ---- /chat：加密会话管理（纯 Node 实现，直接解开 CSV2 加密 zip）----
function chatSessionDir(): string {
  const c = "/storage/emulated/0/AI工作区/会话";
  const c2 = "/sdcard/AI工作区/会话";
  try { if (fs.existsSync(c)) return c; } catch {}
  return c2;
}
function chatTopicOf(fn: string): string {
  const base = fn.toLowerCase().endsWith(".zip") ? fn.slice(0, -4) : fn;
  const m = base.match(/^\d{8}_(.+)$/);
  return m ? m[1] : base;
}
function chatArchivePath(name: string): string {
  const dir = chatSessionDir();
  let entries: string[] = [];
  try { entries = fs.readdirSync(dir).filter((f) => f.toLowerCase().endsWith(".zip")); } catch {}
  // 精确匹配 完整文件名 / 去 zip / 主题名
  for (const fn of entries) {
    const base = fn.slice(0, -4);
    const topic = chatTopicOf(fn);
    if (name === fn || name === base || name === topic) return path.join(dir, fn);
  }
  for (const fn of entries) {
    if (fn.includes(name) || chatTopicOf(fn).includes(name)) return path.join(dir, fn);
  }
  return "";
}
// 直接在 Node 里解开 CSV2/CSV1/普通 zip（不依赖 Termux 是否装了 Python 的 cryptography/pyzipper）
function readZipEntries(buf: Buffer): Map<string, Buffer> {
  const out = new Map<string, Buffer>();
  // 先找中央目录（EOCD）
  let eocd = -1;
  for (let i = buf.length - 22; i >= 0 && i >= buf.length - 22 - 65535; i--) {
    if (buf.readUInt32LE(i) === 0x06054b50) { eocd = i; break; }
  }
  if (eocd < 0) throw new Error("不是有效的 zip");
  const count = buf.readUInt16LE(eocd + 10);
  let cdOff = buf.readUInt32LE(eocd + 16);
  for (let n = 0; n < count; n++) {
    if (buf.readUInt32LE(cdOff) !== 0x02014b50) break;
    const method = buf.readUInt16LE(cdOff + 10);
    const compSize = buf.readUInt32LE(cdOff + 20);
    const nameLen = buf.readUInt16LE(cdOff + 28);
    const extraLen = buf.readUInt16LE(cdOff + 30);
    const commentLen = buf.readUInt16LE(cdOff + 32);
    const localOff = buf.readUInt32LE(cdOff + 42);
    const name = buf.subarray(cdOff + 46, cdOff + 46 + nameLen).toString("utf8");
    // 本地头
    const lNameLen = buf.readUInt16LE(localOff + 26);
    const lExtraLen = buf.readUInt16LE(localOff + 28);
    const dataStart = localOff + 30 + lNameLen + lExtraLen;
    const comp = buf.subarray(dataStart, dataStart + compSize);
    let data: Buffer;
    if (method === 0) data = comp;
    else if (method === 8) data = zlib.inflateRawSync(comp);
    else throw new Error("unsupported zip method " + method);
    out.set(name, data);
    cdOff += 46 + nameLen + extraLen + commentLen;
  }
  return out;
}
type ChatMsg = { role: string; content: string };
function unzipMessages(zipData: Buffer): { messages: ChatMsg[]; meta: any } {
  const entries = readZipEntries(zipData);
  const messages: ChatMsg[] = [];
  const mraw = entries.get("messages.jsonl");
  if (mraw) {
    for (const line of mraw.toString("utf8").split(/\r?\n/)) {
      const t = line.trim();
      if (!t) continue;
      try { messages.push(JSON.parse(t)); } catch {}
    }
  }
  let meta: any = {};
  const met = entries.get("meta.json");
  if (met) { try { meta = JSON.parse(met.toString("utf8")); } catch {} }
  return { messages, meta };
}
function decryptChatArchive(blob: Buffer, password: string): { messages: ChatMsg[]; meta: any } {
  const MAGIC = Buffer.from("CSV2");
  const MAGIC_V1 = Buffer.from("CSV1");
  const AAD = Buffer.from("chen-session-archive");
  const USER_SALT_LEN = 16, SALT_LEN = 16, NONCE_LEN = 12;
  const derive = (userSalt: Buffer, salt: Buffer) =>
    crypto.scryptSync(Buffer.from(password, "utf8"), Buffer.concat([userSalt, salt]), 32, { N: 16384, r: 8, p: 1, maxmem: 64 * 1024 * 1024 });
  if (blob.subarray(0, 4).equals(MAGIC)) {
    if (blob.length < 4 + USER_SALT_LEN + SALT_LEN + NONCE_LEN + 16) throw new Error("存档不完整");
    let off = 4;
    const userSalt = blob.subarray(off, off + USER_SALT_LEN); off += USER_SALT_LEN;
    const salt = blob.subarray(off, off + SALT_LEN); off += SALT_LEN;
    const nonce = blob.subarray(off, off + NONCE_LEN); off += NONCE_LEN;
    const ct = blob.subarray(off);
    const key = derive(userSalt, salt);
    const d = crypto.createDecipheriv("aes-256-gcm", key, nonce);
    d.setAAD(AAD);
    d.setAuthTag(ct.subarray(ct.length - 16));
    const pt = Buffer.concat([d.update(ct.subarray(0, ct.length - 16)), d.final()]);
    return unzipMessages(pt);
  }
  if (blob.subarray(0, 4).equals(MAGIC_V1)) {
    let userSalt: Buffer;
    const usf = path.join(chenConfigDir(), "chat", "user_salt.bin");
    if (!fs.existsSync(usf)) throw new Error("旧格式存档需要 user_salt.bin");
    userSalt = fs.readFileSync(usf);
    let off = 4;
    const salt = blob.subarray(off, off + SALT_LEN); off += SALT_LEN;
    const nonce = blob.subarray(off, off + NONCE_LEN); off += NONCE_LEN;
    const ct = blob.subarray(off);
    const key = derive(userSalt, salt);
    const d = crypto.createDecipheriv("aes-256-gcm", key, nonce);
    d.setAAD(AAD);
    d.setAuthTag(ct.subarray(ct.length - 16));
    const pt = Buffer.concat([d.update(ct.subarray(0, ct.length - 16)), d.final()]);
    return unzipMessages(pt);
  }
  // 普通 zip（初始无密码）
  return unzipMessages(blob);
}

function listChatConversations(): Array<{ file: string; topic: string; size: number; mtime: Date }> {
  const dir = chatSessionDir();
  let entries: string[] = [];
  try { entries = fs.readdirSync(dir).filter((f) => f.toLowerCase().endsWith(".zip")); } catch {}
  const out = entries.map((fn) => {
    const p = path.join(dir, fn);
    let st: fs.Stats;
    try { st = fs.statSync(p); } catch { st = null as any; }
    return { file: fn, topic: chatTopicOf(fn), size: st ? st.size : 0, mtime: st ? st.mtime : new Date(0) };
  });
  out.sort((a, b) => b.mtime.getTime() - a.mtime.getTime());
  return out;
}

function chatSafeName(s: string, limit = 80): string {
  let out = "";
  for (const c of String(s || "").trim()) {
    out += /[A-Za-z0-9\u4e00-\u9fff\-_. ]/.test(c) ? c : "_";
  }
  out = out.replace(/^[ .]+|[ .]+$/g, "").slice(0, limit).replace(/[ .]+$/g, "").replace(/^[ .]+/g, "");
  return out || "未命名";
}
function chatRenameConversation(oldName: string, newName: string): { ok: boolean; message: string } {
  const dir = chatSessionDir();
  let entries: string[] = [];
  try { entries = fs.readdirSync(dir).filter((f) => f.toLowerCase().endsWith(".zip")); } catch {}
  const newSafe = chatSafeName(newName);
  if (!newSafe) return { ok: false, message: "新名字为空" };
  let src = "";
  for (const fn of entries) {
    const base = fn.slice(0, -4);
    if (oldName === fn || oldName === base || oldName === chatTopicOf(fn)) { src = fn; break; }
  }
  if (!src) for (const fn of entries) { if (fn.includes(oldName) || chatTopicOf(fn).includes(oldName)) { src = fn; break; } }
  if (!src) return { ok: false, message: `找不到对话：${oldName}` };
  const prefix = src.includes("_") ? src.split("_")[0] : (() => { const d = new Date(); return `${d.getFullYear()}${String(d.getMonth()+1).padStart(2,"0")}${String(d.getDate()).padStart(2,"0")}`; })();
  const dst = `${prefix}_${newSafe}.zip`;
  if (dst === src) return { ok: true, message: `对话名未变：${newSafe}` };
  const dstPath = path.join(dir, dst);
  if (fs.existsSync(dstPath)) return { ok: false, message: `目标已存在：${dst}` };
  try { fs.renameSync(path.join(dir, src), dstPath); } catch (e: any) { return { ok: false, message: `改名失败：${e?.message || e}` }; }
  return { ok: true, message: `已把「${oldName}」改名为「${newSafe}」` };
}
function chatDeleteConversation(name: string): { ok: boolean; message: string } {
  const dir = chatSessionDir();
  let entries: string[] = [];
  try { entries = fs.readdirSync(dir).filter((f) => f.toLowerCase().endsWith(".zip")); } catch {}
  let target = "";
  for (const fn of entries) {
    const base = fn.slice(0, -4);
    if (name === fn || name === base || name === chatTopicOf(fn)) { target = fn; break; }
  }
  if (!target) for (const fn of entries) { if (fn.includes(name) || chatTopicOf(fn).includes(name)) { target = fn; break; } }
  if (!target) return { ok: false, message: `找不到对话：${name}` };
  try { fs.unlinkSync(path.join(dir, target)); } catch (e: any) { return { ok: false, message: `删除失败：${e?.message || e}` }; }
  return { ok: true, message: `已清掉对话「${chatTopicOf(target)}」` };
}

// Hidden key input (TUI only). The typed characters are never echoed or stored
// in the session; only the final value is returned.
async function askSecret(ctx: any, title: string): Promise<string | undefined> {
  if (ctx.mode !== "tui" || !ctx.ui?.custom) {
    // RPC / print: standard input dialog (the RPC client controls its own echo).
    try {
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
      const invalidate = () => {
        cachedWidth = undefined;
        cachedLines = undefined;
      };
      return {
        render(width: number): string[] {
          if (cachedLines && cachedWidth === width) return cachedLines;
          cachedWidth = width;
          const masked = "•".repeat(Math.min(value.length, 40)) + (value.length > 40 ? "…" : "");
          cachedLines = [
            theme.fg("accent", title),
            `  ${masked}`,
            theme.fg("dim", "输入不回显 · Enter 确认 · Esc 取消"),
          ].map((l: string) => truncate(l, Math.max(10, width)));
          return cachedLines;
        },
        handleInput(data: string): void {
          if (keybindings?.matches?.(data, "tui.select.cancel") || data === "\x1b") {
            done(undefined);
            return;
          }
          if (data === "\r" || data === "\n" || keybindings?.matches?.(data, "tui.select.confirm")) {
            done(value);
            return;
          }
          if (data === "\x7f" || data === "\b") {
            value = value.slice(0, -1);
          } else if (data === "\x15") {
            value = "";
          } else if (typeof data === "string" && data.length > 0 && data >= " ") {
            value += data;
          }
          invalidate();
          tui.requestRender();
        },
        invalidate,
      };
    },
    { blocked: { kind: "auth", message: title } },
  );
}

export default function (pi: any) {
  // Register saved cloud models + restore the selected model at session start.
  pi.on("session_start", async (_event: any, ctx: any) => {
    const st0 = readJson<any>(stateFile(), {});
    try { syncModelsBaseUrl(); } catch {}
    // ensure Pi's status line matches the actual llama-server context
    try {
      const cur0 = readCurrentCtxThreads();
      syncModelsContextWindow(cur0.ctx);
    } catch {}
    if (st0.fallbackNotice) {
      try {
        ctx.ui.notify(String(st0.fallbackNotice), "warning");
      } catch {}
      delete st0.fallbackNotice;
      writeJson(stateFile(), st0);
    }
    if (st0.restartPending && st0.restartReason === "ctx/t changed") {
      // launcher already restarted; nothing to do
    }
    const list = cloudModels();
    for (const m of list) {
      try {
        pi.registerProvider(`cloud:${m.id}`, providerConfigFor(m));
      } catch {}
      try {
        ctx.modelRegistry.registerProvider(`cloud:${m.id}`, providerConfigFor(m));
      } catch {}
    }
    const st = readJson<any>(stateFile(), {});
    if (st.selectedCloud) {
      const m = list.find((x: any) => x.id === st.selectedCloud);
      if (m) {
        try {
          const model = ctx.modelRegistry.find(`cloud:${m.id}`, m.id);
          if (model) await pi.setModel(model);
        } catch {}
      }
    }
  });

  pi.on("model_select", async (event: any, ctx: any) => {
    const model = event?.model || event?.newModel || ctx.model;
    const provider = String(model?.provider || "");
    const st = readJson<any>(stateFile(), {});
    if (provider.startsWith("cloud:")) {
      if (st.selectedCloud !== model.id) {
        st.selectedCloud = model.id;
        writeJson(stateFile(), st);
      }
      ctx.ui.notify("⚠ 当前是云端模型：你输入的内容会发送给该服务商。", "warning");
    } else if (provider === "chen" && st.selectedCloud) {
      st.selectedCloud = "";
      writeJson(stateFile(), st);
      ctx.ui.notify("已切换到本地模型 尘（llama-server）。", "info");
    }
  });

  pi.registerCommand("exit", {
    description: "退出 Pi，并关闭由 chen 启动的本地服务",
    handler: async (_args: string, ctx: any) => {
      const st = readJson<any>(stateFile(), {});
      st.restartPending = false;
      st.restartReason = "";
      writeJson(stateFile(), st);
      try {
        if (fs.existsSync(cfg(PENDING_RESTART_FILE))) fs.unlinkSync(cfg(PENDING_RESTART_FILE));
      } catch {}
      ctx.ui.notify("正在退出 Pi ...", "info");
      ctx.shutdown();
    },
  });

  pi.registerCommand("chen-new", {
    description: "开始新会话（清空聊天记录；内置 /new 也可用）",
    handler: async (_args: string, ctx: any) => {
      await ctx.newSession({});
      ctx.ui.notify("已开始新会话。", "info");
    },
  });

  pi.registerCommand("create-key", {
    description: "创建一个本地 API key，用于 Cherry Studio 等客户端：/create-key <名字>",
    handler: async (args: string, ctx: any) => {
      const name = sanitizeName(args || "client");
      const file = keysFile();
      const lines = readEntries(file);
      const key = crypto.randomBytes(24).toString("hex");
      const kept = lines.filter((l) => l.split(/\s+/)[0] !== name);
      kept.push(`${name} ${key}`);
      writePrivate(file, kept.join("\n") + "\n");
      const bare = kept.map((l) => l.split(/\s+/)[1] || "").filter(Boolean).join("\n") + "\n";
      writePrivate(cfg("api-keys.bare.txt"), bare);
      ctx.ui.notify(
        [
          `已创建/更新名为「${name}」的 API key：`,
          key,
          "",
          "客户端配置（Cherry Studio 等）：",
          `  Base URL（API 地址）：${chenUrl("v1")}`,
          `  API Key：${key}`,
          "  模型 ID：尘",
          `  完整 URL：${chenUrl("")}`,
          `  OpenAI: ${chenUrl("v1")}`,
          "如果本地 llama-server 还没有加载 key 文件，请 /exit 退出后重新运行 chen。",
          `保存位置：${file}`,
        ].join("\n"),
        "info",
      );
    },
  });

  pi.registerCommand("URL", {
    description: "重置 URL 后缀（随机 8 位，不可自由输入）：/URL setting；/URL 查看当前 URL",
    handler: async (args: string, ctx: any) => {
      const st = readJson<any>(stateFile(), {});
      const cur = readUrlState();
      if (!args.trim() || args.trim() !== "setting") {
        ctx.ui.notify(
          [
            `当前 URL：${chenUrl("")}`,
            `OpenAI：${chenUrl("v1")}`,
            `后缀：${cur.suffix}`,
            "用法: /URL setting  重置后缀（随机生成，然后重启 llama-server）",
          ].join("\n"),
          "info",
        );
        return;
      }
      const old = cur.suffix;
      const next = randomSuffix();
      while (next === old) {
        // extremely unlikely; ensure it actually changes
        cur.suffix = randomSuffix();
      }
      const st2 = readUrlState();
      st2.suffix = next;
      writeJson(urlStateFile(), st2);
      syncModelsBaseUrl();
      ctx.ui.notify(
        `URL 后缀已重置：${old} → ${next}\n新完整 URL：${chenUrl("")}\nOpenAI：${chenUrl("v1")}\n正在重启 llama-server ...`,
        "info",
      );
      // 重启 llama-server：优先通过启动器请求重启（Termux 的 start.sh 会处理 restart.pending），
      // 否则直接调用可用的 maestro.sh / start.sh。
      const sessionFile = (() => {
        try { return ctx.sessionManager?.getSessionFile?.() || ""; } catch { return ""; }
      })();
      st.restartPending = true;
      st.restartReason = "URL suffix changed";
      st.resumeSession = sessionFile;
      writeJson(stateFile(), st);
      try {
        const repoRoot = envVal("CHEN_REPO_ROOT", "");
        const cands: string[] = [];
        if (repoRoot) cands.push(path.join(repoRoot, "termux", "maestro.sh"));
        cands.push(cfg("maestro.sh"));
        cands.push("/storage/emulated/0/AI模型/06_模型/尘-基座试用/start.sh");
        let started = false;
        const underLauncher = fs.existsSync(cfg("launcher.pid"));
        if (!underLauncher) {
          const m = cands.find((c) => c.endsWith("maestro.sh") && fs.existsSync(c)) || "";
          if (m) {
            const ch = spawn("/bin/bash", [m, "restart"], { detached: true, stdio: "ignore", env: process.env });
            ch.unref(); started = true;
          } else {
            const start = cands.find((c) => c.endsWith("start.sh") && fs.existsSync(c)) || "";
            if (start) { const ch = spawn("/bin/bash", [start], { detached: true, stdio: "ignore", env: process.env }); ch.unref(); started = true; }
          }
        }
        ctx.ui.notify(
          started
            ? "URL 后缀已重置，llama-server 正在用新后缀重启（如连接失败请 /exit 后重新 chen）。"
            : "已记录 URL 后缀重置；请 /exit 后重新 chen 让 llama-server 用新后缀启动。",
          "info",
        );
      } catch (e) {
        ctx.ui.notify("重启 llama-server 失败，请手动 /exit 后重新 chen。", "warning");
      }
      ctx.shutdown();
    },
  });

  pi.registerCommand("url", {
    description: "/URL 的别名：查看或重置 URL 后缀",
    handler: async (args: string, ctx: any) => {
      const cmd = "URL";
      // reuse the URL command logic by invoking the registered handler is not exposed; duplicate minimal logic
      const cur = readUrlState();
      if (!args.trim() || args.trim() !== "setting") {
        ctx.ui.notify(`当前 URL：${chenUrl("")}\nOpenAI：${chenUrl("v1")}\n后缀：${cur.suffix}`, "info");
        return;
      }
      const next = randomSuffix();
      cur.suffix = next;
      writeJson(urlStateFile(), cur);
      syncModelsBaseUrl();
      ctx.ui.notify(`URL 后缀已重置：${next}\n新完整 URL：${chenUrl("")}\nOpenAI：${chenUrl("v1")}\n请 /exit 后重新 chen 使新后缀生效。`, "info");
    },
  });

  pi.registerCommand("kill", {
    description: "清除 API key：/kill key <名称>",
    handler: async (args: string, ctx: any) => {
      const parts = args.trim().split(/\s+/);
      if (parts[0] !== "key" || !parts[1]) {
        ctx.ui.notify("用法: /kill key <名称>", "info");
        return;
      }
      const name = parts[1];
      const file = keysFile();
      const lines = readEntries(file);
      const kept = lines.filter((l) => l.split(/\s+/)[0] !== name);
      if (kept.length === lines.length) {
        ctx.ui.notify(`没有名为「${name}」的 key`, "error");
        return;
      }
      writePrivate(file, kept.join("\n") + (kept.length ? "\n" : ""));
      const bare = kept.map((l) => l.split(/\s+/)[1] || "").filter(Boolean).join("\n") + (kept.length ? "\n" : "");
      writePrivate(cfg("api-keys.bare.txt"), bare);
      ctx.ui.notify(`已清除 API key「${name}」。正在运行的 llama-server 需重启（/exit 后重新 chen）才生效。`, "info");
    },
  });

  // ---- /chat：加密会话（zip）管理 ----
  //   /chat                          隐藏输入密码，列出全部对话（完整名字）
  //   /chat <密码>                   同上（密码参数形式；执行后从编辑器历史移除）
  //   /chat <旧名> <新名>            隐藏输入密码后改名
  //   /chat <密码> <旧名> <新名>      改名
  //   /chat kill <名字>              隐藏输入密码后删除
  //   /chat <密码> kill <名字>        删除
  //   /chat <名字>                   隐藏输入密码后恢复（解密并放进会话）
  //   /chat <密码> <名字>             恢复
  pi.registerCommand("chat", {
    description: "加密对话管理：/chat 列对话（隐藏输入密码）；/chat <旧名> <新名> 改名；/chat kill <名字> 删除；/chat <名字> 恢复",
    handler: async (args: string, ctx: any) => {
      // 命令本身不写入会话文件（不进入 LLM 上下文）；若编辑器暴露 history 则清理含密码的条目
      try {
        const ed: any = (ctx as any).editor;
        if (ed && Array.isArray(ed.history)) {
          for (let i = ed.history.length - 1; i >= 0; i--) {
            if (/^\/chat\s+\S/.test(String(ed.history[i]))) ed.history.splice(i, 1);
          }
        }
        ctx.ui?.setEditorText?.("");
      } catch {}

      const raw = args.trim();
      const parts = raw ? raw.split(/\s+/) : [];
      // 判断输入是否带“密码”形式：第一词是密码。为安全起见：
      // 1) 若 parts 为空 → 隐藏输入密码
      // 2) 若 parts.length>=2 且 parts[0] 不像操作（不是 "kill"） → 第一词当密码
      // 3) 若 parts.length===1 → 视为「恢复该对话」并隐藏输入密码
      // 4) 若 parts[0] === "kill" → 隐藏输入密码后删除 parts[1]
      // 5) 若 parts.length===2 且第二个不是 kill → 可能是「<旧名> <新名>」改名（隐藏输入密码）
      let password = "";
      let op = "";
      let target = "";
      let target2 = "";
      if (!parts.length) {
        const v = await askSecret(ctx, "密码（不回显）:");
        if (v === undefined) return;
        password = String(v).trim();
      } else if (parts[0] === "kill") {
        const v = await askSecret(ctx, "密码（不回显）:");
        if (v === undefined) return;
        password = String(v).trim();
        op = "kill"; target = parts.slice(1).join(" ");
      } else if (parts.length === 1) {
        const v = await askSecret(ctx, "密码（不回显）:");
        if (v === undefined) return;
        password = String(v).trim();
        op = "restore"; target = parts[0];
      } else if (parts.length === 2 && parts[1] !== "kill") {
        // 两种可能：<密码> <名字> 恢复，或 <旧名> <新名> 改名。
        // 用现有对话名判断：若 parts[0] 是已存在对话名 → 改名（隐藏输入密码）；否则当作密码。
        const convs0 = listChatConversations();
        const isName0 = convs0.some((c) => c.topic === parts[0] || c.file === parts[0]);
        if (isName0) {
          const v = await askSecret(ctx, "密码（不回显）:");
          if (v === undefined) return;
          password = String(v).trim();
          op = "rename"; target = parts[0]; target2 = parts[1];
        } else {
          password = parts[0]; op = "restore"; target = parts[1];
        }
      } else if (parts.length >= 3 && parts[1] === "kill") {
        password = parts[0]; op = "kill"; target = parts.slice(2).join(" ");
      } else if (parts.length >= 3) {
        password = parts[0]; op = "rename"; target = parts[1]; target2 = parts.slice(2).join(" ");
      } else {
        // parts.length===2 && parts[1]==="kill"? 视为 kill with password
        ctx.ui.notify("用法：/chat 列对话；/chat <旧名> <新名> 改名；/chat kill <名字> 删除；/chat <名字> 恢复（密码隐藏输入）", "info");
        return;
      }
      if (!password) {
        ctx.ui.notify("需要密码（隐藏输入）", "error");
        return;
      }
      const convs = listChatConversations();
      if (!op) {
        if (!convs.length) {
          ctx.ui.notify(`会话目录为空：${chatSessionDir()}`, "info");
          return;
        }
        // 用密码真正解开每个 zip：验证密码并列出可解开的对话
        const okList: string[] = [];
        const badList: string[] = [];
        for (const c of convs) {
          try {
            const blob = fs.readFileSync(path.join(chatSessionDir(), c.file));
            decryptChatArchive(blob, password);
            okList.push(c.topic);
          } catch {
            badList.push(c.topic);
          }
        }
        if (okList.length === 0) {
          ctx.ui.notify("密码错误或存档损坏：没有任何对话能用该密码解开。", "error");
          return;
        }
        const lines = ["对话列表（完整名字）："];
        okList.forEach((t, i) => {
          const c = convs.find((x) => x.topic === t)!;
          lines.push(`  ${i + 1}. ${t}    (${c.file}, ${(c.size / 1024).toFixed(1)}KB)`);
        });
        if (badList.length) lines.push("", `无法用该密码解开：${badList.join("、")}`);
        lines.push("");
        lines.push("用法：/chat <旧名> <新名> 改名；/chat kill <名字> 删除；/chat <名字> 恢复");
        ctx.ui.notify(lines.join("\n"), "info");
        return;
      }
      if (op === "kill") {
        if (!target) { ctx.ui.notify("用法：/chat kill <名字>", "info"); return; }
        const r = chatDeleteConversation(target);
        ctx.ui.notify(r.message, r.ok ? "info" : "error");
        return;
      }
      if (op === "rename") {
        if (!target2) { ctx.ui.notify("用法：/chat <旧名> <新名>", "info"); return; }
        const r = chatRenameConversation(target, target2);
        ctx.ui.notify(r.message, r.ok ? "info" : "error");
        return;
      }
      // restore: 解密并恢复对话到会话
      const arch = chatArchivePath(target);
      if (!arch) {
        ctx.ui.notify(`找不到对话：${target}\n现有：${convs.map((c) => c.topic).join("、") || "（空）"}`, "error");
        return;
      }
      try {
        const blob = fs.readFileSync(arch);
        let dec: { messages: ChatMsg[]; meta: any };
        try { dec = decryptChatArchive(blob, password); } catch { ctx.ui.notify("密码错误或存档损坏", "error"); return; }
        const msgs = Array.isArray(dec.messages) ? dec.messages : [];
        if (!msgs.length) { ctx.ui.notify(`对话「${target}」为空`, "info"); return; }
        const lines = [`已恢复对话「${target}」（${msgs.length} 条）：`, ""];
        for (const m of msgs.slice(-200)) {
          const role = m.role === "user" ? "你" : m.role === "assistant" ? "尘" : String(m.role || "?");
          const text = String(m.content ?? "").replace(/\n/g, " ").slice(0, 200);
          lines.push(`[${role}] ${text}`);
        }
        ctx.ui.notify(lines.join("\n"), "info");
        try {
          const now = Date.now();
          await ctx.newSession({
            withSession: async (newCtx: any) => {
              const sm = newCtx?.sessionManager;
              if (!sm?.appendMessage) return;
              for (let i = 0; i < msgs.length; i++) {
                const m = msgs[i];
                const content = [{ type: "text", text: String(m.content ?? "") }];
                let entry: any;
                if (m.role === "assistant") {
                  entry = {
                    role: "assistant",
                    content,
                    api: "openai-completions",
                    provider: "chen",
                    model: "尘",
                    usage: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
                    stopReason: "stop",
                    timestamp: now + i,
                  };
                } else {
                  entry = { role: "user", content, timestamp: now + i };
                }
                try { sm.appendMessage(entry); } catch {}
              }
            },
          });
        } catch (e: any) {
          ctx.ui.notify(`写入会话失败：${e?.message || e}`, "warning");
        }
        return;
      } catch (e: any) {
        ctx.ui.notify(`恢复失败：${e?.message || e}`, "error");
      }
    },
  });

  // ---- /ctx and /t: write settings, exit; the chen launcher restarts llama-server
  // and re-opens Pi with the same session file (chat history preserved).
  async function changeCtxOrT(ctx: any, kind: "ctx" | "t", args: string) {
    const st = readJson<any>(stateFile(), {});
    const cur = readCurrentCtxThreads();
    const arg = args.trim();
    if (!arg) {
      ctx.ui.notify(
        `当前上下文: ${cur.ctx} tokens；线程数: ${cur.threads}\n用法: /ctx <数字> 或 /t <数字>` +
          `（默认上下文 ${DEFAULT_CTX}，线程 ${DEFAULT_THREADS}；修改后自动重启 llama-server 并保留聊天记录）`,
        "info",
      );
      return;
    }
    const n = Number(arg);
    if (!Number.isFinite(n) || n <= 0 || !Number.isInteger(n)) {
      ctx.ui.notify(`请输入正整数，例如 /${kind} ${kind === "ctx" ? DEFAULT_CTX : DEFAULT_THREADS}`, "error");
      return;
    }
    if (kind === "ctx" && n < 256) {
      ctx.ui.notify("上下文太小，至少 256", "error");
      return;
    }
    if (kind === "t" && n > 64) {
      ctx.ui.notify("线程数太大（最多 64）", "error");
      return;
    }
    const newCtx = kind === "ctx" ? n : cur.ctx;
    const newT = kind === "t" ? n : cur.threads;
    const sessionFile = (() => {
      try {
        return ctx.sessionManager?.getSessionFile?.() || "";
      } catch {
        return "";
      }
    })();
    syncModelsContextWindow(newCtx);
    ctx.ui.notify(`正在修改：上下文 ${newCtx}，线程 ${newT}。\n正在退出 Pi，随后自动重启 llama-server 并恢复当前会话（保留聊天记录）...`, "info");
    // Write request first so the chen launcher sees it after Pi exits.
    st.requestedCtx = newCtx;
    st.requestedThreads = newT;
    st.restartPending = true;
    st.restartReason = kind === "ctx" ? "ctx changed" : "threads changed";
    st.resumeSession = sessionFile;
    writeJson(stateFile(), st);
    try {
      fs.writeFileSync(cfg(PENDING_RESTART_FILE), JSON.stringify({ ctx: newCtx, threads: newT }) + "\n", { mode: 0o600 });
    } catch {}
    // If we are NOT running under the chen launcher (no chen-start.sh process),
    // restart llama-server ourselves right now so the next run uses the new ctx.
    const underLauncher = fs.existsSync(cfg("launcher.pid"));
    if (!underLauncher) {
      const maestro = maestroScript();
      if (maestro) {
        // spawn detached so it continues after Pi exits
        try {
          const out = fs.openSync(cfg("maestro.log"), "a");
          const ch = spawn("/bin/bash", [maestro, "restart", String(newCtx), String(newT)], {
            detached: true,
            stdio: ["ignore", out, out],
            env: { ...process.env, CHEN_PORT: String(port()) },
          });
          ch.unref();
        } catch {}
      } else {
        ctx.ui.notify("未找到 maestro.sh，请在退出后运行 chen 重启服务。", "warning");
      }
    }
    ctx.shutdown();
  }

  pi.registerCommand("ctx", {
    description: "查看或修改上下文大小（修改后自动重启 llama-server 并保留聊天记录）：/ctx <tokens>",
    handler: async (args: string, ctx: any) => changeCtxOrT(ctx, "ctx", args),
  });
  pi.registerCommand("t", {
    description: "查看或修改线程数（修改后自动重启 llama-server 并保留聊天记录）：/t <线程数>",
    handler: async (args: string, ctx: any) => changeCtxOrT(ctx, "t", args),
  });

  // ---- cloud models ---------------------------------------------------------------
  pi.registerCommand("models", {
    description: "列出本地和云端模型",
    handler: async (_args: string, ctx: any) => {
      const st = readJson<any>(stateFile(), {});
      const cur = readCurrentCtxThreads();
      const lines = [
        `本地: 尘 (provider chen, http://127.0.0.1:${port()}/v1, ctx=${cur.ctx}, threads=${cur.threads})`,
      ];
      const list = cloudModels();
      if (list.length) {
        lines.push("云端:");
        for (const m of list) lines.push(`  - ${m.id}  ← ${m.baseUrl}  (key: ${m.apiKey ? "已配置" : "未配置"})`);
      } else {
        lines.push("云端: （还没有，用 /add-model 添加）");
      }
      lines.push(`当前选择的云端模型: ${st.selectedCloud || "无（本地尘）"}`);
      ctx.ui.notify(lines.join("\n"), "info");
    },
  });

  pi.registerCommand("add-model", {
    description: "添加一个 OpenAI 兼容的云端模型（接口地址、模型名、API Key；Key 不回显）",
    handler: async (_args: string, ctx: any) => {
      const url = await ctx.ui.input("接口地址（Base URL，如 https://api.example.com/v1）:");
      if (!url) return;
      const id = await ctx.ui.input("模型名（model id，如 gpt-4o-mini）:");
      if (!id) return;
      const key = await askSecret(ctx, "API Key（不回显）:");
      if (key === undefined) return;
      const list = cloudModels();
      const entry = { id: id.trim(), name: id.trim(), baseUrl: url.trim(), apiKey: (key || "").trim() };
      const kept = list.filter((m: any) => m.id !== entry.id);
      kept.push(entry);
      saveCloudModels(kept);
      try {
        pi.registerProvider(`cloud:${entry.id}`, providerConfigFor(entry));
      } catch {}
      try {
        ctx.modelRegistry.registerProvider(`cloud:${entry.id}`, providerConfigFor(entry));
      } catch {}
      ctx.ui.notify(
        `已保存云端模型「${entry.id}」（API Key 已保存到本机配置，600 权限，不回显）。\n用 /model 切换（切到云端时内容会发给该服务商，默认新建会话不带之前记录）。`,
        "info",
      );
    },
  });

  pi.registerCommand("del-model", {
    description: "删除一个云端模型：/del-model <模型名>",
    handler: async (args: string, ctx: any) => {
      const id = args.trim();
      if (!id) {
        ctx.ui.notify("用法: /del-model <模型名>", "info");
        return;
      }
      const list = cloudModels().filter((m: any) => m.id !== id);
      saveCloudModels(list);
      try {
        pi.unregisterProvider(`cloud:${id}`);
      } catch {}
      try {
        ctx.modelRegistry.unregisterProvider(`cloud:${id}`);
      } catch {}
      ctx.ui.notify(`已删除云端模型「${id}」。`, "info");
    },
  });

  pi.registerCommand("chen-model", {
    description: "切换模型：本地 尘 或已添加的云端模型（/model 内置为模型选择器）",
    handler: async (_args: string, ctx: any) => {
      const list = cloudModels();
      const options = ["本地 尘 (llama-server)"];
      for (const m of list) options.push(`云端: ${m.id} (${m.baseUrl})`);
      const choice = await ctx.ui.select(
        "选择模型（切到云端时内容会发送给该服务商，默认不带之前的聊天记录）",
        options,
      );
      if (!choice) return;
      if (choice.startsWith("本地")) {
        const model = ctx.modelRegistry.find("chen", "尘");
        if (!model) {
          ctx.ui.notify("找不到本地模型 尘", "error");
          return;
        }
        const ok = await pi.setModel(model);
        if (!ok) {
          ctx.ui.notify("切换本地模型失败（缺少认证或模型未加载）", "error");
          return;
        }
        const st = readJson<any>(stateFile(), {});
        st.selectedCloud = "";
        writeJson(stateFile(), st);
        ctx.ui.notify("已切换到本地模型 尘。", "info");
        return;
      }
      const id = choice.replace(/^云端:\s*/, "").split(" ")[0];
      const m = list.find((x: any) => x.id === id);
      if (!m) return;
      ctx.ui.notify("⚠ 云端模型：接下来的对话内容会发送到该服务商。", "warning");
      try {
        pi.registerProvider(`cloud:${m.id}`, providerConfigFor(m));
      } catch {}
      try {
        ctx.modelRegistry.registerProvider(`cloud:${m.id}`, providerConfigFor(m));
      } catch {}
      const st = readJson<any>(stateFile(), {});
      st.selectedCloud = m.id;
      writeJson(stateFile(), st);
      ctx.ui.notify("已切换到云端模型并新建会话（不带之前的聊天记录）。", "info");
      try {
        await ctx.newSession({
          withSession: async (newCtx: any) => {
            const model = newCtx.modelRegistry.find(`cloud:${m.id}`, m.id);
            if (model) await pi.setModel(model);
          },
        });
      } catch {
        const model = ctx.modelRegistry.find(`cloud:${m.id}`, m.id);
        if (model) await pi.setModel(model);
      }
    },
  });
}
