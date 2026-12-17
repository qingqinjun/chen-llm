# MCP 说明（Pi 1.10.0）

## 需要装什么扩展？

**不需要额外扩展。** Pi 1.10.0 已经内置 MCP 客户端：

- 依赖 `@earendil-works/pi-mcp` 随 `@earendil-works/pi-coding-agent` 自动安装；
- 内置扩展源码在 `dist/extensions/mcp`；
- `pi mcp add / list / remove` 和交互式 `/mcp` 都可直接用。

官方文档：`docs/mcp.md`（包内路径）或 https://github.com/earendil-works/pi 。
如果你安装的是更老的 Pi 版本而没有内置 MCP，请先升级到 1.10.0；`pi-mcp-adapter` 是一个可替换内置 MCP 的扩展，但**不是必需**，安装它反而会接管 `/mcp` 并停止读取 `mcp.json`。

## 配置服务器

用户级配置（对所有项目生效）：`~/.pi/agent/mcp.json`
项目级配置（需要项目信任）：`<project>/.pi/mcp.json`

最小示例：

```json
{
  "$schema": "https://pi.dev/schemas/mcp.schema.json",
  "mcpServers": {
    "filesystem": {
      "command": "npx",
      "args": ["-y", "@modelcontextprotocol/server-filesystem", "."]
    }
  }
}
```

HTTP（Streamable HTTP）示例：

```json
{
  "mcpServers": {
    "example-http": {
      "url": "https://example.com/mcp",
      "headers": { "Authorization": "Bearer ${EXAMPLE_MCP_TOKEN}" }
    }
  }
}
```

- 只支持 stdio 与 Streamable HTTP；不支持旧的 SSE 传输。
- stdio 条目使用 `command` / `args` / `env` / `cwd`。
- 令牌/密钥请用环境变量插值（`${NAME}`）或 `!command`，不要把真实密钥写进仓库或提交 `mcp.json`。
- `enabled: false` 可临时停用；`exposure` 控制暴露方式（默认 `codemode`，适合工具多、避免每次请求都带全部定义；工具少可设 `direct`，用 `toolExposure` 可精确控制）。

## 命令行用法

```bash
# 添加本地 stdio 服务器
pi mcp add filesystem -- npx -y @modelcontextprotocol/server-filesystem .

# 添加远程 HTTP 服务器，令牌从环境变量读取
pi mcp add example --url https://example.com/mcp --bearer-token-env-var EXAMPLE_MCP_TOKEN

# 查看连接状态与工具
pi mcp list

# 交互式会话内
/mcp
/reload
```

修改配置后可在会话里 `/reload`；会话内 `/mcp` 可查看、重连、启停和调整工具暴露方式。

## 与本地模型的关系

- MCP 工具由 Pi 连接、以 `mcp__<server>__<tool>` 暴露；模型是否调用得到它们，还取决于模型的 tool calling 能力。本项目通过 `llama-server --jinja` + Pi 的 chat-template kwargs 支持工具调用。
- 工具的完整定义会进入提示词，工具越多 prompt 越长；在本地 CPU 推理时建议先用少量工具验证，再增加。
- 本项目 `termux/start.sh` 没有在 llama-server 层配置 MCP 服务器；MCP 统一由 Pi 管理。这样同一个本地模型也可以被其他 MCP 客户端使用。
- MCP 调用会经过 Pi 的工具管线；敏感操作建议确认/审批配置由你自行管理。
