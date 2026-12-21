# Termux 本地部署（Pi + llama.cpp）

本页说明如何在 Android 的 Termux 里部署本地模型「尘」并进入 Pi coding agent。
**脚本没有在真实 Termux 手机上实跑过**——请先看文末「验证状态」表。

## 1. 前置

- 从 F-Droid 或 GitHub Releases 安装 Termux（避免过旧的商店版本）。
- 如果模型放在共享存储 `/storage/emulated/0/AI模型/`，先授权存储访问：
  ```bash
  termux-setup-storage
  ```
- 需要能访问 GitHub / npm（国内网络可能需要自备代理；脚本未内置代理配置）。

## 2. 克隆仓库并部署

```bash
pkg install -y git
git clone https://github.com/qingqinjun/chen-llm.git
cd chen-llm

bash termux/deploy.sh
```

`deploy.sh` 会：

1. `pkg install -y nodejs curl git fd ripgrep`（fd/ripgrep 供 Pi 的搜索工具使用，避免启动警告），并尝试 `pkg install -y llama-cpp`；
2. 检查 Node.js 版本（Pi 要求 **>= 22.19**）；
3. `npm install -g --ignore-scripts @earendil-works/pi-coding-agent@1.10.0`（版本可用 `PI_VERSION` 覆盖）；
4. 检查 `llama-server`/`libllama` 是否包含 `spark2_5` 架构支持；若没有（或未安装），则安装 `git cmake make clang` 并从源码构建最新 llama.cpp（默认目录 `~/.local/src/llama.cpp`，可用 `LLAMA_SRC` 覆盖），产物路径写入 `~/.config/chen/llama-server-path`；
5. 如果 `~/.pi/agent/models.json` 已存在，先备份为 `models.json.bak.<时间戳>`，再合并写入本地 provider `chen`（保留其他 provider）。

可覆盖的环境变量：

```bash
CHEN_PORT=8080                    # 本地端口
CHEN_PI_CONTEXT=1000000           # 写进 models.json 的 contextWindow
CHEN_PI_MAX_TOKENS=300000         # 写进 models.json 的 maxTokens
PI_VERSION=1.10.0                 # Pi 版本
PI_CODING_AGENT_DIR=$HOME/.pi/agent
LLAMA_SERVER=/path/to/llama-server
LLAMA_SRC=$HOME/.local/src/llama.cpp
```

## 3. 放置模型（脚本不包含模型文件）

`install.sh` / `deploy.sh` 会自动创建模型目录 `/storage/emulated/0/AI模型/`（可用 `CHEN_MODEL_DIR` 覆盖），没有 GGUF 时会提示你把模型放进去。默认会在该目录下递归寻找 `*.gguf`，优先选择文件名含 `chen` 或 `尘` 的文件，否则取找到的第一个。可把 GGUF 放到该目录下任意子目录，例如：

```bash
mkdir -p "/storage/emulated/0/AI模型"
# 把你的 GGUF（如 chen-Q4_K_M.gguf）复制或下载到该目录
```

模型本体不随仓库发布；可放在 ModelScope（魔搭）上下载，下载后放到上述目录即可。

也可以显式指定：

```bash
CHEN_MODEL="/storage/emulated/0/AI模型/你的模型.gguf" bash termux/start.sh
# 或：bash termux/start.sh /path/to/model.gguf
# 或：CHEN_MODEL_DIR=/path/to/models bash termux/start.sh
```

## 4. 启动

部署完成后，直接输入快捷命令即可（`deploy.sh` 会把 `$PREFIX/bin/chen` 写入当前 Termux 的 PATH）：

```bash
chen
# 等价于：bash termux/start.sh
```

也可以显式运行脚本：

```bash
bash termux/start.sh
```

`chen` / `start.sh` 会在就绪后打印模型、服务地址、上下文、思考档位与 Pi 常用命令（`/model`、`/thinking`、`/mcp`、`/help` 等），然后进入 Pi 终端对话界面。透传参数示例：

```bash
CHEN_MODEL="/path/to/model.gguf" chen
CHEN_CTX=32768 chen
```

如果移动了 `chen-llm` 仓库目录，重新运行一次 `bash termux/deploy.sh` 更新 `chen` 快捷命令的路径。

流程：

1. 后台启动 `llama-server`：
   ```text
   --model <gguf> --alias 尘 --host 127.0.0.1 --port 8080
   --ctx-size 16384 --parallel 1 --threads <nproc> --jinja --no-warmup
   ```
   `--ctx-size` 默认 **1048576**（1M，与 `models.json` 的 `contextWindow: 1000000` 对齐）；可用 `CHEN_CTX=...` 改小（如内存吃紧时 `CHEN_CTX=16384`）。
  KV 缓存默认 `q4_0`（`CHEN_KV_TYPE` 可改回 `q8_0`）；在 14GB 内存设备上 q8_0 只能到约 512k，q4_0 才能加载 1M。上下文越大内存占用越高、长对话越慢；设备内存不足时请调小 `CHEN_CTX`。
2. 轮询 `/health`，就绪后前台启动：
   ```bash
   pi --provider chen --model "尘"
   ```
3. Pi 退出时，脚本会停掉由它启动的 `llama-server`；设置 `CHEN_KEEP_SERVER=1` 可保留后台服务。
4. 若端口上已有 `/health` 正常的服务，`start.sh` 会复用它而不重复启动。

日志：`~/.local/state/chen/llama-server.log`。
浏览器也可直接打开 `http://127.0.0.1:8080` 使用 llama-server 自带的 Llama Chat。

## 5. deploy.sh 写入的 Pi 配置（`~/.pi/agent/models.json`）

格式依据 Pi 1.10.0 官方 `models-configuration.md` / `models.schema.json`：

```json
{
  "$schema": "https://pi.dev/schemas/models.schema.json",
  "providers": {
    "chen": {
      "name": "尘 (local llama.cpp)",
      "baseUrl": "http://127.0.0.1:8080/v1",
      "api": "openai-completions",
      "apiKey": "local-no-key",
      "models": [
        {
          "id": "尘",
          "name": "尘",
          "reasoning": true,
          "contextWindow": 1000000,
          "maxTokens": 300000,
          "thinkingLevelMap": {
            "minimal": null,
            "medium": null,
            "xhigh": null,
            "low": "low",
            "high": "high",
            "max": "high"
          },
          "compat": {
            "thinkingFormat": "chat-template",
            "chatTemplateKwargs": {
              "enable_thinking": { "$var": "thinking.enabled" },
              "reasoning_effort": { "$var": "thinking.effort", "omitWhenOff": true }
            },
            "maxTokensField": "max_tokens",
            "supportsReasoningEffort": false
          }
        }
      ]
    }
  }
}
```

### 上下文 / 思考等级 / 输入输出

- **上下文 = 1m**：`contextWindow` 设为 `1000000`（底座的 `max_position_embeddings=1048576` 支持该量级）。
- **最大输出 = 300k**：`maxTokens` 设为 `300000`。
- **思考四档 = off / low / high / max**：
  - `thinkingLevelMap` 把 `minimal`、`medium`、`xhigh` 设为 `null` 隐藏，只保留 `off`、`low`、`high`、`max`。
  - 请求通过 `chat_template_kwargs.enable_thinking` 与 `reasoning_effort` 传给 llama-server（`thinkingFormat: "chat-template"`）。
  - 官方 Spark 模板只接受 `low` / `high`，因此 **`max` 映射为 `high`**（界面可选 max，但实际请求与 high 相同）。这是模板限制，不是配置笔误。
- **输入 = 100k**：Pi 的 `models.json` schema **没有独立的输入 token 上限字段**（只有 `contextWindow`、`maxTokens`，以及按字节计的 `inputLimits.maxRequestBytes`）。所以“输入 100k”无法在该文件中表达/强制，脚本没有伪造这个字段；如需硬性输入上限，需要额外的代理或 Pi 扩展（本项目未提供、未测试）。
- **运行时上下文不一致提醒**：`models.json` 写的是 1m，但 `start.sh` 的 `llama-server --ctx-size` 默认只有 **16384**（手机内存限制）。这意味着 Pi 会以为可用 1m，实际 server 只接受 16k；长对话可能被 server 截断/报错。要真正用更长上下文，需同时提高 `CHEN_CTX` 并确保设备内存足够（例如 `CHEN_CTX=1048576` 对 4B Q4_K_M + KV 需要大量内存，手机上不现实）。也可在部署时用 `CHEN_PI_CONTEXT=16384` 生成与 runtime 一致的 models.json。
- 修改 `~/.pi/agent/models.json` 后可在 Pi 里打开 `/model` 重新加载；查看模型列表可用 `pi --list-models`。
- 首次进入 Pi 后可用 `/model` 选 provider `chen` / 模型 `尘`，用 `/thinking` 切四档思考等级。

## 6. MCP（Pi 原生，无需额外扩展）

Pi 1.10.0 内置 MCP 支持（`@earendil-works/pi-mcp` 已作为其依赖安装），**不需要安装 MCP 扩展**。详见 [docs/mcp.md](mcp.md)。

## 7. 验证状态（重要）

| 项目 | 状态 |
| --- | --- |
| Pi 1.10.0 `models.json` 字段、`thinkingLevelMap`、`chat-template` kwargs 语义 | 已对照官方文档/schema 核对（2026-12-17） |
| `models.json` 生成逻辑（Node 片段） | 已在本机 Node.js 环境单独验证语法、输出与保留已有 provider 的合并行为 |
| `bash -n` 检查 `termux/deploy.sh`、`termux/start.sh` | 已完成（语法通过） |
| 临时安装 Pi 1.10.0 后加载生成的 `models.json`（`pi --list-models`） | 已在 Ubuntu 24.04 aarch64（非 Termux）验证：显示 provider `chen` / model `尘`、context 1M、max-out 300K、thinking yes |
| Pi 与本地 llama-server 的一次非交互对话（`--print --thinking off`） | 已在 Ubuntu proot（非 Termux）验证成功返回「你好。」；Termux 环境未测 |
| 在真实 Termux 中 `pkg install nodejs/llama-cpp` | **未实测** |
| 在 Termux 中 `npm install -g @earendil-works/pi-coding-agent` | **未实测** |
| Termux `llama-cpp` 是否包含 `spark2_5` 支持 | **未实测**（脚本用二进制字符串检测，不支持则源码编译） |
| Termux 中源码编译 llama.cpp 回退路径 | **未实测** |
| Termux 中 `start.sh` 启动 llama-server 并进入 `pi` 的完整链路 | **未实测** |
| `chen` 快捷命令安装（`$PREFIX/bin/chen`）与启动信息面板 | **未实测**（脚本语法与信息面板文本已检查） |
| `chen --create-key` / Pi 内 `/create-key` 与 `/exit`、pi 扩展 `chen-tools.ts` | Pi 扩展已在 Ubuntu 非 Termux 用临时 Pi 1.10.0 实测 `/create-key cherry` 与 `/exit` 命令可用；Termux 内未实测 |
| 预热请求（1-token warmup）与鉴权（`--api-key-file`） | 在 Ubuntu llama.cpp b13407 实测：无 key 401、带 key 200；预热后首次对话约 5 秒。Termux 未实测 |
| pi 与本地 llama-server 的实际工具调用/MCP 联调 | **未实测**（模型工具调用能力取决于基座/微调模型） |
| 真实使用 1m 上下文 / 300k 输出 | **未实测**；默认 server 16k 上下文，1m 在手机上不现实 |
| “输入 100k”限制 | Pi 不支持该配置字段，未实现 |

（另：llama.cpp 的 python/Ubuntu 预编译版本、模型 GGUF 与本仓库的 llama-server 启动参数在开发环境中做过等价验证，但那不是 Termux 环境，不能代替上表的未实测项。）

## 8. 快捷命令、退出与 API key

部署后会安装 `$PREFIX/bin/chen`（Termux 原生）：

```bash
chen                         # 启动/复用服务 → 信息面板 → Pi
chen --thinking off|low|high|max   # 启动思考档位（默认 off，更快）
chen --ctx N / --port N / --model PATH / --keep-server
chen --create-key <名字>     # 创建/更新 API key
chen --list-keys / --status / --exit
```

Pi 内扩展（`~/.pi/agent/extensions/chen-tools.ts`，由 deploy.sh 安装）：

- `/exit`：调用 `ctx.shutdown()` 退出 Pi；`chen`/`start.sh` 的 EXIT trap 会停掉它启动的 llama-server（`CHEN_KEEP_SERVER=1` 保留）。
- `/create-key <名字>`：创建随机 48 位十六进制 key，保存到 `~/.config/chen/api-keys.txt`（600 权限；同名覆盖=轮换）。同时生成 `api-keys.bare.txt` 给 `llama-server --api-key-file` 用（每行一把 key）。
  - 外部客户端（Cherry Studio 等）：Base URL `http://127.0.0.1:8080/v1`，API Key 填生成的值，模型 id `尘`。
  - **注意**：`/create-key` 生成的 key 只有在重启本地服务（重新 `chen`）后才会被 llama-server 加载；重启前服务使用启动时已加载的旧 key 列表（新 key 暂不可用，旧 key 仍可用）。
  - 鉴权开关：默认 **强制校验**（`CHEN_REQUIRE_AUTH=1`）。start.sh 会把 `api-keys.txt` 中所有 key 导出成 bare 文件并传给 llama-server 的 `--api-key-file`；请求必须带 `Authorization: Bearer <key>`，否则 401。没有 key 文件时启动会自动创建并打印一个 `default` key。不需要鉴权时用 `CHEN_REQUIRE_AUTH=0 chen`。
  - **注意**：llama-server 只在启动时读取 key 文件；在 Pi 里 `/create-key` 新建或轮换 key 后需要 `/exit` 退出并重新 `chen` 才会生效。
  - **同一台手机上请只让一个环境占用 8080**：如果 DSH 容器里也有一个 `chen` 服务，Termux 的 `chen` 会复用那个服务；如果它的 key 文件/鉴权设置不同，Cherry 会 401。先停掉旧服务（`chen --status` 排查），再在 Termux 里重新 `chen` 启动自己的服务。
  - MCP 桥接（llama-server 内部启动的 mcp-remote）会带上 `Authorization` 与 `X-Chen-Api-Key` 头，不影响鉴权后的既有流程。
- 本地推理提速：`chen`/`start.sh` 默认 `--thinking off`；启动后发一次 1-token 预热请求，避免进入 Pi 后第一句话再等完整初始化。

## 9. 接入 Cherry Studio（OpenAI 兼容）

先确保 `chen` 正在运行，并在 Pi 里执行 `/create-key cherry` 或终端执行 `chen --create-key cherry` 生成 key（记下显示的那串 key）。然后在 Cherry Studio 里添加/自定义 **OpenAI 兼容** 的模型服务：

| 字段 | 填写 |
| --- | --- |
| 提供商类型 | OpenAI 兼容 / 自定义 OpenAI |
| **Base URL（API 地址）** | `http://127.0.0.1:8080/v1` |
| **API Key** | `chen --create-key <名字>` 或 `/create-key <名字>` 生成的那串（`chen --list-keys` 看名字） |
| 模型 ID | `尘` |
| 上下文长度（若需要手填） | `1048576` |
| 最大输出（若需要手填） | `300000` |
| 函数调用 / MCP 工具 | 若 Cherry Studio 要调用 MCP，模型能力里勾选函数调用；MCP 由 Cherry Studio 自己连接 |

注意：

- 如果提示 401：当前默认已启用强校验。请确认 Cherry Studio 填的是**本机 `~/.config/chen/api-keys.txt` 里的最新 key**（`chen --create-key cherry` 或 Pi 里 `/create-key cherry` 会显示）；新建 key 后要 `/exit` 退出并重新 `chen` 让 llama-server 重新加载 key 文件。
- 若 8080 被另一个环境里的旧 `chen` 占用（例如 DSH 容器里之前启动的测试服务），Termux 的 `chen` 会复用它；两个环境的 key 文件不同会 401。先停掉旧服务，再在 Termux 重新 `chen`。
- 如果 Cherry Studio 运行在同一台手机上，`127.0.0.1:8080` 可以直接访问；不需要把服务暴露到局域网/公网。
- 默认请求本地**必须带 key**（`CHEN_REQUIRE_AUTH=1`）；只有设置 `CHEN_REQUIRE_AUTH=0` 才关闭 `--api-key-file`，此时本地客户端可访问 `/v1/*`。
- 如果只想临时用浏览器里的 Llama Chat，直接打开 `http://127.0.0.1:8080`（如果启用了鉴权，网页的 API 调用可能需要带 key 或在服务启动时不要求 key）。

## 10. 速度优化要点

- **默认不思考**：start.sh 启动 llama-server 带 `--reasoning off`（并且 `chen` 启动 Pi 带 `--thinking off`），所以无论是 Pi 还是 Cherry Studio 等客户端，默认都不会先花时间思考再回答。
- 想在 Pi 里思考：`/thinking low` / `high` / `max`；思考越强越慢（Spark 模板只支持 low/high，`max` 映射到 high）。
- **线程只跑大核**：start.sh 会按 `/sys/devices/system/cpu/cpu*/cpu_capacity` 选择大核数量（本机 6 个大核 + 2 个小核 → 默认 6 线程）；可用 `CHEN_THREADS=N` 覆盖。
- `--flash-attn on`、`--ubatch-size 512`、KV 用 `q4_0` 已在默认参数中；1M 上下文按需保留（`CHEN_CTX=16384 chen` 可减小内存占用）。
- 如果仍然慢：先确认没有在 `/thinking high/max`；检查 `chen --status` 是否复用了另一个环境的旧服务（旧服务可能没带 `--reasoning off`）。



## 12. 上下文/线程调整与云端模型（新）

- 默认 `--ctx-size 328000`、`--threads 2`；`/ctx N`、`/t N` 会写入 `~/.config/chen/state.json` 并自动重启 llama-server，然后以同一会话文件 `pi --session <file>` 恢复，聊天记录保留。**models.json 的 contextWindow 会同步改为实际上下文**（Pi 顶部状态栏显示的 `N% / ctx` 才与 llama-server 一致；启动、/ctx 和回退时都会同步）。
- 启动/重启失败（内存不足等）时自动退回 16384（或上一次可用值 `lastGoodCtx`），并在状态与启动提示中告知。
- `/add-model` 添加 OpenAI 兼容云端模型：Base URL、模型名、API Key（输入不回显，写入 `~/.config/chen/models.json` 600 权限，加入 `.gitignore` 的本机配置不在仓库中）；模型名输入 `all` 会请求该 Base URL 的 `/models` 自动获取并加入全部模型，失败提示手动添加。
- `/model` 切换本地/云端；切换到云端会显示“内容会发送给该服务商”的警告，并默认 `ctx.newSession()` 新建会话，不携带之前的聊天记录。
- 需要 `~/.config/chen/` 下 `api-keys.txt`（本地 key）、`state.json`（ctx/threads/resumeSession）、`models.json`（云端模型与 key）等；不会进入 Git。

## 11. 身份提示（“我是尘”）

基座模型权重里没有“尘”这个身份；不告诉它名字时，它可能把用户说的“chen”当成用户的名字。

- Pi：`deploy.sh`/`start.sh` 会把仓库的 `termux/pi-config/APPEND_SYSTEM.md` 安装到 `~/.pi/agent/APPEND_SYSTEM.md`（追加到系统提示，不覆盖用户已有内容）。内容开头是“你是「尘」（Chen）…”。重启 `chen` 后，问“你是谁”它会回答“我是尘（Chen）”。
- Cherry Studio：在助手/模型设置里的**系统提示词**（System Prompt）填写例如：
  ```
  你是尘（Chen），一个运行在用户本地的中文助手，擅长中文写作与简单代码。默认回答简洁直接。
  ```
  Cherry Studio 发送的请求若没有 system 消息，llama-server 会用官方模板默认的通用 system 提示，所以不会自动知道“尘”。
- 真正把身份写进模型权重需要等 LoRA 微调完成；当前只是提示词层面的身份。

## 13. 新功能验证记录

- `/ctx` `/t`：在 RPC 模式实测 `/ctx 65536` 会写入 `~/.config/chen/state.json`（requestedCtx=65536, restartPending=true）、`restart.pending`，并退出 Pi；`start.sh` 端到端模拟（伪 llama-server + 伪 pi）验证重启 llama-server 用新 ctx/threads，并以 `--session <原会话文件>` 重新进入 Pi（聊天记录保留，已实测）。
- 回退：`maestro.sh` 模拟测试（伪 llama-server 对 ctx=999 返回内存不足）：自动回退 16384，`state.json` 记录 lastGoodCtx/fallbackNotice；start.sh 会打印回退提示。
- `/add-model`（RPC 模式）：输入三项后写入 `~/.config/chen/models.json`（600 权限）并注册为 `cloud:<id>`；隐藏输入在 TUI 中显示为圆点（`askSecret`），不回显明文；RPC 模式用 extension_ui_response 提供。
- `/model`（RPC 模式）：切到云端后当前模型变为 `cloud:<id>`，`ctx.newSession()` 新建会话（get_messages 为空，不带之前记录），并显示“内容会发送给该服务商”的警告；切回本地恢复 chen/尘。
- 所有本机配置写入 `~/.config/chen/`（api-keys.txt / models.json / state.json / restart.pending，权限 600），`.gitignore` 已排除 `.config/chen/`、`*.json` 之外不会进 Git。
- 未实测：Termux 真机上以上流程（仅 Ubuntu 容器 + 模拟环境验证）；云模型实际 API 调用（未提供真实云端 key）。
