# 尘（Chen）— Spark-X2.6-4B 小说/代码 LoRA 与 Termux 本地部署

[![License](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)

「尘」是一个基于 **[Spark-X2.6-4B](https://huggingface.co/XHToken/Spark-X2.6-4B)** 的本地小模型项目：  
用章节「章纲 + 前情摘要 → 正文原文」整理训练数据，LoRA 微调、合并、转 GGUF/Q4_K_M，并可以在 Android 的 **Termux** 里用 Pi coding agent 连接本地推理服务；Pi 自带 MCP 支持。

> **仓库只含代码与文档**：不包含任何小说正文、训练数据、模型权重、适配器或检查点（详见 [.gitignore](.gitignore)）。
> 底座模型 **Spark-X2.6-4B** © SparkLLM / XHToken Team，Apache-2.0；本项目与其无隶属关系。来源与版本见 [docs/base_model.md](docs/base_model.md)。

## 目录

- [特性](#特性)
- [目录结构](#目录结构)
- [数据流程](#数据流程)
- [训练 / 合并 / 量化](#训练--合并--量化)
- [Termux 部署（从 git clone 到运行）](#termux-部署从-git-clone-到运行)
- [尘的 Pi 模型配置说明](#尘的-pi-模型配置说明)
- [MCP](#mcp)
- [验证状态](#验证状态)
- [许可证与致谢](#许可证与致谢)

## 特性

- **数据脚本**：只读导出章节备份；`章纲 + 前情摘要 → 正文` 的 JSONL；长章按段落边界切块；测试集自动隔离最后 N 章；章纲来源可标注（作者提供 / 由原文生成）。
- **训练到量化**：LLaMA-Factory（官方 fork，`spark` 模板）LoRA、合并、f16 GGUF、Q4_K_M。
- **Termux 部署**：`deploy.sh` 安装 Node.js、llama-cpp、Pi（`@earendil-works/pi-coding-agent`）；检测 `spark2_5` 支持，必要时源码编译最新 llama.cpp；生成 Pi 的 `~/.pi/agent/models.json`（已有文件先备份）。
- **本地推理**：`start.sh` 后台启动 llama-server（`--jinja`，上下文默认 16384 可改），就绪后进入 Pi；模型从 `/storage/emulated/0/AI模型/` 读取，可改路径。
- **MCP**：Pi 1.10.0 **内置 MCP，无需额外扩展**；用 `pi mcp add` 或 `~/.pi/agent/mcp.json` 配置。详见 [docs/mcp.md](docs/mcp.md)。

## 目录结构

```
.
├── LICENSE                     Apache License 2.0
├── NOTICE                      底座模型与第三方工具归属
├── README.md
├── requirements.txt            Python 依赖（锁 transformers==4.57.1）
├── .gitignore                  排除数据/模型/适配器/检查点/日志/密钥
├── configs/
│   ├── train_lora.yaml         LoRA 微调配置（Spark-X2.6-4B + spark 模板）
│   └── dataset_info.json       LLaMA-Factory 数据集定义
├── scripts/
│   ├── data/
│   │   ├── export_chapters.py  只读导出章节 JSON → Markdown 备份 + manifest
│   │   ├── build_dataset.py    章纲+前情摘要 → JSONL 对话（train/test/pilot）
│   │   ├── inspect_chapters.py 按章打印正文（准备章纲用）
│   │   └── merge_metadata.py   合并章纲/摘要片段
│   ├── train_lora.sh
│   ├── merge_lora.sh
│   ├── convert_to_gguf.sh
│   └── quantize_gguf.sh
├── termux/
│   ├── deploy.sh               Termux 一键部署 + 生成 Pi models.json
│   └── start.sh                后台启动 llama-server → 进入 Pi
├── docs/
│   ├── base_model.md           底座模型来源、模板、依赖版本
│   ├── data_pipeline.md        数据格式与流程
│   ├── training_and_export.md  训练/合并/GGUF/量化
│   ├── termux.md               Termux 部署与验证状态
│   └── mcp.md                  Pi 的 MCP 配置
└── examples/
    └── metadata.example.json   章纲/摘要示例（占位内容）
```

## 数据流程

需要 Python 3（只用标准库）。以下命令都在仓库根目录执行；生成的数据会被 `.gitignore` 忽略。

```bash
# 1) 只读导出章节（章节 JSON 目录 → backup/）
python3 scripts/data/export_chapters.py --source /path/to/chapter-json-tree --out ./backup

# 2) 写 metadata.json（章纲/摘要）：格式见 docs/data_pipeline.md 与 examples/metadata.example.json
#    逐章看正文可用：
python3 scripts/data/inspect_chapters.py --backup ./backup 1 2 3

# 3) 先试跑前 3 章，确认样本
python3 scripts/data/build_dataset.py --backup ./backup --metadata ./metadata.json --out-dir ./data --pilot

# 4) 全量：最后 3 章只进 test.jsonl
python3 scripts/data/build_dataset.py --backup ./backup --metadata ./metadata.json --out-dir ./data --test-last 3
```

样例格式（每行一个 JSON）：

```json
{
  "messages": [
    {"role": "system", "content": "…"},
    {"role": "user", "content": "【作品】…\n【章纲】…\n【前情摘要】…\n【任务】…"},
    {"role": "assistant", "content": "本章正文原文…"}
  ],
  "metadata": {"chapterNo": 1, "chunk": 1, "chunks": 2, "outlineSource": "author_provided"}
}
```

详见 [docs/data_pipeline.md](docs/data_pipeline.md)。

## 训练 / 合并 / 量化

需要 GPU（bf16 推荐）；依赖安装、数据放置、命令细节见 [docs/training_and_export.md](docs/training_and_export.md)。

```bash
# 环境：克隆并使用 official fork
git clone https://github.com/XHToken/LlamaFactory
cd LlamaFactory && pip install -e ".[torch,metrics]"
pip install -r /path/to/chen-llm/requirements.txt   # 含 transformers==4.57.1
cd /path/to/chen-llm

# 数据放到 data/train.jsonl、data/test.jsonl、data/code_samples.jsonl
bash scripts/train_lora.sh        # -> outputs/chen-lora
bash scripts/merge_lora.sh        # -> outputs/chen-merged
bash scripts/convert_to_gguf.sh   # -> outputs/chen-f16.gguf   需 llama.cpp
bash scripts/quantize_gguf.sh     # -> outputs/chen-Q4_K_M.gguf
```

> 本仓库没有执行过一次真实 GPU 训练；这些脚本/配置未在 GPU 机器上端到端实测，训练前请按你的环境核对显存、batch、cutoff_len 等参数。

## Termux 部署（从 git clone 到运行）

要求在 Termux 中执行（不是 Ubuntu proot）。需要 `termux-setup-storage` 授权共享存储访问（如果模型放在 `/storage/emulated/0/`）。

### 一键安装（推荐，跳过手动 bash 步骤）

在 Termux 里直接粘贴这一行：

```bash
curl -fsSL https://raw.githubusercontent.com/qingqinjun/chen-llm/main/termux/install.sh | bash
```

它会安装 git/curl、克隆（或更新）仓库到 `~/chen-llm`，执行 `termux/deploy.sh`（Node.js / llama-cpp / Pi / models.json / `chen` 快捷命令 / Pi 扩展），然后直接启动 `chen` 进入对话。
如果 8080 端口上已经有尘的服务，会复用它。

同时会**自动创建模型目录** `/storage/emulated/0/AI模型/`（可用 `CHEN_MODEL_DIR` 覆盖），如果里面还没有 GGUF，会打印提示，让你把模型文件（如 `chen-Q4_K_M.gguf`）放到该目录（或任意子目录）。快捷命令 `chen` / `start.sh` 会自动在这个目录里找 `*.gguf`（优先名字含 `chen` 或 `尘` 的）。

### 手动步骤（等价）

```bash
pkg install -y git
git clone https://github.com/qingqinjun/chen-llm.git
cd chen-llm

# 一键部署（安装 Node.js / llama-cpp / Pi；检查或源码构建 llama.cpp；写 Pi models.json）
bash termux/deploy.sh

# 把 GGUF 放到 /storage/emulated/0/AI模型/（或其任意子目录）；脚本不包含模型文件，路径可改：
# CHEN_MODEL="/path/to/model.gguf" bash termux/start.sh

# 启动 llama-server 并进入 Pi
chen
```

### 模型切换、上下文/线程与云端模型

- **默认上下文 328000、线程 2**（`CHEN_CTX` / `CHEN_THREADS` 可覆盖）；在 Pi 里用 `/ctx <数字>`、`/t <数字>` 修改。修改后会自动重启 llama-server，并保留当前聊天记录（同一 Pi 会话文件恢复）。
- 启动失败或内存不足时（例如上下文设得太大），会自动回退到 **16384**（或上一次可用的值）并给出提示；提示里会显示实际使用的上下文/线程。
- `/model`：在本地「尘」和其他云端模型间切换。切到云端时会提示“内容会发送给该服务商”，并**默认新建会话、不带之前的聊天记录**。
- `/add-model`：添加 OpenAI 兼容的云端模型（接口地址 Base URL、模型名、API Key）。模型名输入 `all` 会自动请求该 Base URL 的 `/models` 获取全部模型并全部加入云端列表；获取失败会提示「请手动添加模型名」。API Key 输入时**不回显**，保存在本机 `~/.config/chen/models.json`（权限 600），不写入代码/日志/Git（`.gitignore` 已排除本机配置目录）。
- `/models` 查看列表、`/del-model <名字>` 删除、`/new` 新开会话。

### `chen` 快捷命令

`deploy.sh` 会把 `chen` 安装到 `$PREFIX/bin/chen`，之后任意目录都能用：

```bash
chen                          # 启动服务（若未运行）→ 显示信息 → 进入 Pi
chen --thinking low           # 启动时思考档位：off/low/high/max（默认 off，更快）
chen --ctx 32768              # 本次 llama-server 上下文（默认 16384）
chen --create-key cherry      # 创建/更新 API key（给 Cherry Studio 等外部客户端）
chen --list-keys              # 只列 key 名字
chen --status                 # 看本地服务是否在跑
chen --exit                   # 请求退出正在运行的 Pi
```

在 Pi 里（由 `chen-tools` 扩展提供）：

- `/exit` — 退出 Pi；若 llama-server 是由 `chen` 启动的，会一并关闭（`CHEN_KEEP_SERVER=1` 可保留）。
- `/create-key <名字>` — 创建/更新 API key 并显示；可用在 Cherry Studio 的 OpenAI 兼容连接。

**Cherry Studio 接入填法：** Base URL / API 地址填 `http://127.0.0.1:8080/v1`，API Key 填 `chen --create-key cherry`（或 Pi 里 `/create-key cherry`）生成的那串，模型 ID 填 `尘`。

**关于“尘”的身份：** 当前跑的是 Spark-X2.6-4B 基座模型（不是微调版），模型权重里没有“尘”这个名字，身份来自系统提示词。`deploy.sh`/`start.sh` 会把 `termux/pi-config/APPEND_SYSTEM.md` 安装到 Pi 的 `~/.pi/agent/APPEND_SYSTEM.md`，告诉它“你是尘（Chen）”。在 Cherry Studio 等客户端里，请在助手/系统提示词里也填上“你是尘（Chen），一个本地中文写作与简单代码助手”，否则它会按通用助手自称。训练完成后身份才会内化进模型。

**API Key 强校验（默认开启）：** start.sh 默认 `CHEN_REQUIRE_AUTH=1`，llama-server 启动时用 `--api-key-file` 加载 `~/.config/chen/api-keys.txt` 中的所有 key；没有 key 时会自动创建并打印一个名为 `default` 的 key。`/create-key` 或 `chen --create-key <名字>` 新建/轮换 key 后需要 `/exit` 退出并重新 `chen` 才生效。若确实不需要鉴权，可用 `CHEN_REQUIRE_AUTH=0 chen` 临时关闭。

### 本地推理加速说明

- `chen` 默认 `--thinking off`（本地 CPU 推理快很多）；需要思考时在 Pi 里 `/thinking` 切到 `low`/`high`/`max`，或 `chen --thinking high`。
- 启动后会自动发一个 1-token 的预热请求，提前完成模型首次 prompt 处理，所以进入 Pi 后第一句话通常不用再等首次初始化（约 30 秒）。

说明：

- `deploy.sh` 会尝试 `pkg install -y llama-cpp`；如果已安装的 `llama-server`/`libllama` 不含 `spark2_5` 架构字符串，会安装 `git cmake make clang` 并从源码构建最新 `llama.cpp`（默认 `~/.local/src/llama.cpp`，可用 `LLAMA_SRC` 改）。
- `deploy.sh` 生成/更新 `~/.pi/agent/models.json`：本地 provider `chen`，模型 `尘`，`baseUrl: http://127.0.0.1:8080/v1`；已有的 `models.json` 先备份为 `models.json.bak.<时间戳>`，并保留其他 provider。
- `deploy.sh` 还会安装快捷命令 `chen`（`$PREFIX/bin/chen`）：直接输入 `chen` 就会启动服务并在进入 Pi 前显示模型/服务/上下文等信息；支持 `CHEN_CTX=... chen`、`CHEN_MODEL=... chen`。
- `start.sh` 默认 `--ctx-size 16384`（`CHEN_CTX` 可改），用 `CHEN_MODEL`/`CHEN_MODEL_DIR`/位置参数改模型路径，就绪后运行 `pi --provider chen --model "尘"`。
- 完整变量、配置内容、常见问题见 [docs/termux.md](docs/termux.md)。

## 尘的 Pi 模型配置说明

`termux/deploy.sh` 生成的 `models.json`（依据 Pi 1.10.0 官方 schema）：

| 需求 | 配置 | 说明 |
| --- | --- | --- |
| 上下文 1m | `contextWindow: 1000000` | 底座 `max_position_embeddings=1048576`，1m 在此量级内 |
| 最大输出 300k | `maxTokens: 300000` | Pi 的 `maxTokens` 字段 |
| 思考四档 `off/low/high/max` | `reasoning: true` + `thinkingLevelMap` 隐藏 `minimal/medium/xhigh` | `off` 由 Pi 关闭思考；请求经 `chat_template_kwargs`（`enable_thinking` + `reasoning_effort`）传给 llama-server |
| 输入 100k | **未写入** | Pi 的 `models.json` 没有独立的输入 token 上限字段；只有 `contextWindow`、`maxTokens` 和按字节的 `inputLimits.maxRequestBytes`。如需硬性输入 100k，需要代理/扩展（本项目未提供、未测试） |

特别注意：

- **`max` 映射为 `high`**：官方 Spark `chat_template.jinja` 只接受 `reasoning_effort` 的 `low` / `high`，传入其他值会报错。因此界面上有四档（`off/low/high/max`），但 `max` 实际发送 `high`。想要真正不同档位只能改模型模板/底座，不属于本仓库。
- **1m 是模型配置值**：`start.sh` 的 llama-server 默认 `--ctx-size 1048576`（1M），与 `models.json` 的 `contextWindow` 一致；KV 缓存用 `q4_0`（`CHEN_KV_TYPE` 可改）以便在 14GB 内存设备上装下。内存不足时用 `CHEN_CTX=16384` 等调小。
- 300k 是 `maxTokens` 配置值，实际生成长度还受 llama-server 上下文与设备速度限制。

## MCP

- **Pi 1.10.0 内置 MCP 支持**（`@earendil-works/pi-mcp` 已随 `@earendil-works/pi-coding-agent` 安装），**无需额外安装 MCP 扩展**。
- 用户级配置：`~/.pi/agent/mcp.json`；或使用 `pi mcp add ...`。
- 示例：

  ```bash
  pi mcp add filesystem -- npx -y @modelcontextprotocol/server-filesystem .
  pi mcp add example --url https://example.com/mcp --bearer-token-env-var EXAMPLE_TOKEN
  pi mcp list
  ```

- 在 Pi 里用 `/mcp` 查看/重连/启用服务器。工具默认以 `codemode` 方式暴露，也可在配置里设 `exposure: "direct"`。
- 第三方扩展 `pi-mcp-adapter` 只是内置 MCP 的替代实现，**不需要安装**；安装它会接管 `/mcp` 并不再读取 `mcp.json`。
- 完整说明（含 JSON 示例、传输方式、工具暴露）见 [docs/mcp.md](docs/mcp.md)。

## 验证状态

**未在真实 Termux 手机上实测**的步骤（详见 [docs/termux.md](docs/termux.md) 的表格）：

- `pkg install nodejs / llama-cpp`、`npm install -g @earendil-works/pi-coding-agent` 在 Termux 中的执行；
- `llama-cpp` 包是否含 `spark2_5` 支持，以及源码编译 llama.cpp 的回退路径；
- Termux 下 `start.sh` → llama-server → `pi` 的完整联调、MCP 实际调用；
- 真实 1m 上下文 / 300k 输出，以及“输入 100k”（Pi 无此字段，未实现）。

**已核对/已验证**（开发环境，不是 Termux）：

- Pi 1.10.0 官方文档与 `models.schema.json`、`thinkingLevelMap`、`chat-template` kwargs 的字段语义；
- 本仓库 Python 数据脚本在合成数据上的导出、切块、逐字还原与 train/test 隔离；
- `models.json` 生成逻辑与 Node 语法；
- `bash -n` 语法检查；
- 底座 Spark-X2.6-4B Q4_K_M 在 llama.cpp（b13407）Ubuntu arm64 环境可加载并对话（非 Termux、非本仓库脚本直跑）；
- 临时安装 Pi 1.10.0 后加载生成的 `models.json`：`--list-models` 显示 `chen / 尘 / 1M / 300K / thinking yes`；并以 `--print --thinking off` 与本地 llama-server 完成一次对话（均在 Ubuntu 24.04 aarch64 非 Termux 环境）。

## 许可证与致谢

- 本项目代码与文档：**Apache License 2.0**，见 [LICENSE](LICENSE)。
- 底座模型：[Spark-X2.6-4B](https://huggingface.co/XHToken/Spark-X2.6-4B)，© SparkLLM / XHToken Team，Apache-2.0；模型来源、对话模板与依赖版本见 [docs/base_model.md](docs/base_model.md) 和 [NOTICE](NOTICE)。
- 感谢 llama.cpp、LLaMA-Factory、Pi 等开源项目。
- 本项目与 SparkLLM / XHToken 无隶属或背书关系。
