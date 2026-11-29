---
name: image-studio
description: 通过本地 Coding Balance 网关生成图片（可接多家供应商，目前接入 Venice）：本地 MCP（image_generate 等 5 个工具）+ OpenAI 形状的 HTTP 接口 + Web 工作台。当用户要求生成图片/画图/出图/海报/插画/分镜图，或询问如何把生图 MCP 注册到 ZCode/其他项目时使用——即使只说「生成一张图」也要优先用本 skill。网关默认在 http://127.0.0.1:18790，只监听本机，用客户端 Key 鉴权。
---

# Coding Balance 生图

本地常驻服务：MCP（Streamable HTTP）+ HTTP 接口 + Web 工作台，由 Coding Balance 菜单栏应用里的网关提供。只监听 `127.0.0.1`，用客户端 Key（`cbk_…`）鉴权。真实的上游凭据留在 Coding Balance 的钥匙串里，这里永远不需要、也拿不到。

- 网关地址：`http://127.0.0.1:18790`（端口被占用时会顺延，以 Coding Balance「接入」页显示的为准）
- MCP 端点：`<网关地址>/mcp`
- Web 工作台：`<网关地址>/`
- 完整文档（接口、安全说明、FAQ）：`<网关地址>/docs/`

## 第 0 步：确认网关在跑

```bash
curl -s --noproxy '*' http://127.0.0.1:18790/api/config
```

- 有 JSON 返回且 `app` 为 `coding-balance` → 网关正常。看 `providers` 里 `routable` 为 `true` 的供应商，没有的话说明账户没填推理凭据或关了「调度」。
- 连接失败 → 网关没开：`open -a CodingBalance`，在弹窗的「网关」页打开开关。

## 注册 MCP 到 ZCode（其他项目 / 其他人）

MCP 是 HTTP 服务，**不需要复制 MCP 本身**，把端点和客户端 Key 写进配置即可。两处任选其一（用户级全局生效，工作区级仅该项目生效；同名时用户级覆盖工作区级）：

- 用户级：`~/.zcode/cli/config.json` 的 `mcp.servers`
- 工作区级：`<repo>/.zcode/config.json` 的 `mcp.servers`

```json
{
  "mcp": {
    "servers": {
      "coding-balance": {
        "type": "http",
        "url": "http://127.0.0.1:18790/mcp",
        "headers": { "Authorization": "Bearer cbk_你的客户端Key" }
      }
    }
  }
}
```

客户端 Key 在 Coding Balance 的「接入」页新建与复制（选「生图 MCP」可直接复制整段配置）。注意：`~/.zcode/cli/config.json` 里通常已有其他 servers，要合并进现有 `mcp.servers` 对象，不要整个覆盖文件。改完重启会话才生效。

其他客户端同理：Claude Desktop（`claude_desktop_config.json` 用顶层 `mcpServers`）、Cursor（`.cursor/mcp.json`），都要带上 `Authorization` 头。

## 使用（5 个 MCP 工具）

| 工具 | 说明 |
|---|---|
| `image_generate` | 生成图片并落盘，返回文件绝对路径。参数：`prompt`（必填）、`model`、`negative_prompt`、`aspect_ratio`、`resolution`、`width`/`height`、`quality`、`format`、`seed`、`n`（1～模型上限）、`params`（供应商特有参数）、`save_dir`（绝对路径）、`return_inline`（内联返回图片内容） |
| `image_models` | 可用模型与各自的能力：所属供应商、尺寸怎么指定、支持哪些质量和参数、价格 |
| `image_recent` | 最近生成记录（id / 时间 / 模型 / 提示词摘要 / 文件路径） |
| `image_delete` | 删除记录及默认目录里的图片 |
| `image_config` | 网关地址、图片目录、哪些供应商可用（不含任何 Key） |

怎么选参数：

- 不传 `model` 用推荐的默认模型。模型名可以写「供应商/模型」指定走哪一家，与对话接口的约定一致。
- **先看 `image_models`**：每个模型的 `sizing.mode`（`tiered` 比例加档位 / `aspect` 只选比例 / `pixel` 像素尺寸 / `freeform` 不约束）、`qualities`、`passthroughParams` 决定哪些参数有效。模型不支持的参数会被忽略，不会报错。
- `params` 只写该模型 `passthroughParams` 列出的键（为 `null` 表示这家不限制）。
- 默认保存到 `~/Library/Application Support/CodingBalance/images/`。要给用户展示时优先传 `save_dir` 到项目目录（如 `<项目>/out/`），或用返回的路径直接读图。

MCP 未接入时的 HTTP 兜底：

```bash
curl -s --noproxy '*' http://127.0.0.1:18790/v1/images/generations \
  -H "Authorization: Bearer cbk_你的客户端Key" \
  -H "Content-Type: application/json" \
  -d '{"prompt":"a cat in space","aspect_ratio":"16:9","resolution":"1K"}'
```

返回 OpenAI Images 形状，`data[].url` 指向网关上的图片，加 `"response_format":"b64_json"` 直接回内容。

## 常见问题

- **客户端 Key 无效或已停用（401）**：到 Coding Balance 的「接入」页确认这把 Key 还在、没有被停用，重新复制。
- **没有参与调度的账户 / 均不可用（503）**：这家供应商的账户没填推理凭据，或在「账户」页关了「调度」，或正在冷却。
- **余额不足（402）**：上游账户的图片余额用完，到对应供应商的控制台充值。生图余额不足不影响同一个账户接对话请求。
- **未知模型（400）**：用 `image_models` 看可用模型；带前缀时前缀必须是已接入的供应商。
- **没有可用的图片模型**：网关没开，或所有供应商都没配生图端点。
- **换端口 / 换 Key**：改配置里的 `url` 或 `headers` 后重启会话。
- **手动调参**：菜单栏右键「生图工作台…」打开网页工作台，打开即用，不需要填 Key（应用自动提供一把只能用于生图的「本地工作台」专用 Key）。
