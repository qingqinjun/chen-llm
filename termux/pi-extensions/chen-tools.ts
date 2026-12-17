// Chen tools — Pi extension installed by chen-llm termux/deploy.sh
//
// Commands:
//   /exit            gracefully quit Pi (the chen launcher then stops the local
//                    llama-server it started; CHEN_KEEP_SERVER=1 keeps it)
//   /create-key NAME create (or rotate) an API key for the local OpenAI-compatible
//                    endpoint, so clients such as Cherry Studio can connect.
//
// Keys are stored as plain lines "<name> <key>" in ~/.config/chen/api-keys.txt
// (mode 600).  termux/start.sh passes the same file to llama-server via
// --api-key-file; restart the local server after creating a key if it was not
// started with the key file yet.

import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import * as crypto from "node:crypto";

function chenConfigDir(): string {
  return path.join(os.homedir(), ".config", "chen");
}

function keysFile(): string {
  return path.join(chenConfigDir(), "api-keys.txt");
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

export default function (pi: any) {
  pi.registerCommand("exit", {
    description: "退出 Pi，并关闭由 chen 启动的本地服务",
    handler: async (_args: string, ctx: any) => {
      ctx.ui.notify("正在退出 Pi ...", "info");
      ctx.shutdown();
    },
  });

  pi.registerCommand("create-key", {
    description: "创建一个本地 API key，用于 Cherry Studio 等客户端：/create-key <名字>",
    handler: async (args: string, ctx: any) => {
      const name = sanitizeName(args || "client");
      const dir = chenConfigDir();
      fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
      const file = keysFile();
      const lines = readEntries(file);
      const key = crypto.randomBytes(24).toString("hex");
      const entry = `${name} ${key}`;
      // replace an existing entry with the same name (rotate)
      const kept = lines.filter((l) => l.split(/\s+/)[0] !== name);
      kept.push(entry);
      fs.writeFileSync(file + ".tmp", kept.join("\n") + "\n", { mode: 0o600 });
      fs.renameSync(file + ".tmp", file);
      try {
        fs.chmodSync(file, 0o600);
      } catch {}
      const port = process.env.CHEN_PORT || "8080";
      ctx.ui.notify(
        [
          `已创建/更新名为「${name}」的 API key：`,
          key,
          "",
          "客户端配置（Cherry Studio 等）：",
          `  Base URL（API 地址）：http://127.0.0.1:${port}/v1`,
          `  API Key：${key}`,
          "  模型 ID：尘",
          "如果本地 llama-server 还没有加载 key 文件，请 /exit 退出后重新运行 chen。",
          `保存位置：${file}`,
        ].join("\n"),
        "info",
      );
    },
  });
}
