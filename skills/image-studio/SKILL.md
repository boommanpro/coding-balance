---
name: image-studio
description: 通过本地 Coding Balance 网关生成图片（可接多家供应商，目前接入 Venice）：本地 MCP（image_generate 等 9 个工具，带提示词库检索、文生文优化提示词与参考图）+ OpenAI 形状的 HTTP 接口 + Web 工作台。当用户要求生成图片/画图/出图/海报/插画/分镜图、按一张图改图、找生图提示词、照着一条提示词的写法换成自己的内容、按某个方向优化/改写生图提示词，或询问如何把生图 MCP 注册到 ZCode/其他项目时使用——即使只说「生成一张图」也要优先用本 skill。网关默认在 http://127.0.0.1:18790，只监听本机，用客户端 Key 鉴权。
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

## 使用（9 个 MCP 工具）

| 工具 | 说明 |
|---|---|
| `image_generate` | 生成图片并落盘，返回文件绝对路径。参数：`prompt`（必填）、`model`、`negative_prompt`、`aspect_ratio`、`resolution`、`width`/`height`、`quality`、`format`、`seed`、`n`（1～模型上限）、`params`（供应商特有参数）、`save_dir`（绝对路径）、`return_inline`（内联返回图片内容，大图自动压成 ≤5MB 的 JPEG 预览）、`wait_seconds`（同步等待 5-25 秒，默认 20）、`images` / `image`（参考图，见下） |
| `get_image_result` | 继续等待一次后台生图任务（`task_id` 来自 image_generate），每次最多再等 25 秒，可反复调用 |
| `image_prompt_search` | 在提示词库里找提示词：`query`（中英文都可以，空格分开的词都要命中）、`category`、`favorites`（只看收藏）、`limit`（默认 8，最多 50）。返回标题、标签、缩略图地址与命中位置附近的一段，不带全文 |
| `image_prompt_get` | 取一条的全文（`id` 来自搜索），以及相似提示词、这类画面的写法指南（适用场景、要点、常见的坑） |
| `image_prompt_refine` | 文生文：让对话模型改写一条提示词，返回新的提示词，不生成图片。`prompt`、`direction` 必填（`embed` 套用风格，嵌入指定内容 / `detail` 丰富细节 / `realistic` 提升真实感 / `composition` 优化构图 / `style` 强化风格 / `light` 光影氛围 / `concise` 精简 / `text` 文字排版 / `fix` 检查修正 / `translate` 译成英文 / `custom` 自定义），`note` 在 `embed` 时是指定内容、`custom` 时是优化要求（都必填），其余方向是可选的补充要求；`model` 只能是 `deepseek-v4-1-flash-1017`（默认）或 `claude-opus-5-5`。每次调用计入一次对话用量；不传 `prompt` 时返回可选的方向、模型与价格 |
| `image_models` | 可用模型与各自的能力：所属供应商、尺寸怎么指定、支持哪些质量和参数、能不能带参考图、价格 |
| `image_recent` | 最近生成记录（id / 时间 / 模型 / 提示词摘要 / 文件路径） |
| `image_delete` | 删除记录及默认目录里的图片 |
| `image_config` | 网关地址、图片目录、哪些供应商可用（不含任何 Key） |

怎么选参数：

- **超时与后台任务**：上游生成一般要 30-90 秒，而 MCP 工具调用 30 秒必超时。`image_generate` 默认等 20 秒，没完成会返回 `task_id`（不是报错）——这时改调 `get_image_result` 轮询即可，**不要重复提交 image_generate，会重复扣费**。返回丢失时也可用 `image_recent` 找回已完成图片的路径。
- 不传 `model` 用推荐的默认模型。模型名可以写「供应商/模型」指定走哪一家，与对话接口的约定一致。
- **先看 `image_models`**：每个模型的 `sizing.mode`（`tiered` 比例加档位 / `aspect` 只选比例 / `pixel` 像素尺寸 / `freeform` 不约束）、`qualities`、`passthroughParams` 决定哪些参数有效。模型不支持的参数会被忽略，不会报错。
- `params` 只写该模型 `passthroughParams` 列出的键（为 `null` 表示这家不限制）。
- **提示词长度有上限**：每个模型的 `promptLimit`（见 `image_models`），超出的部分会被截断。从案例库里拿的长提示词先删减，或者只留一种语言。
- 默认保存到 `~/Library/Application Support/CodingBalance/images/`。要给用户展示时优先传 `save_dir` 到项目目录（如 `<项目>/out/`），或用返回的路径直接读图。存到其他目录时网关会自动在默认目录留一份同名副本，Web 工作台的历史缩略图照常显示；副本随记录删除时一并清理。

## 写提示词：先找同类案例，再在它上面改

提示词库有两部分：随应用打包的精选预设，加上开源项目 awesome-gpt-image-2 的五百多条案例（带预览图、作者署名与原帖地址，MIT）；用户在网页工作台左上角点过「更新」后，还会多出另外六个开源仓库的一千多条案例（`source` 依次是 `stl`、`gpt4o`、`nano`、`seedream`、`nbpro`、`evolink`，许可从 MIT 到 CC0 不等，每条都带作者署名或原帖地址）。MCP 不能触发更新，搜到的案例明显不够多时，请用户在工作台里点一下「更新」。写提示词之前：

1. `image_prompt_search` 用画面类型和题材搜（「海报」「infographic」「logo」都行），看标题、标签、缩略图与命中片段，挑一条对路的。带 `source` 可以只看某一家；标着「需要参考图」的案例要先把那张图找来当参考图，没有就别选它。
2. `image_prompt_get` 取它的全文、相似提示词与写法指南。指南是这一类画面的要点与常见的坑，照着检查自己的提示词。有中英文两版的提示词是 `[中文]` / `[English]` 两段，按需要只留一段。
3. 在现成的写法上改：换主体、换风格、删掉不要的部分，也可以把相似案例里的句子并进来。案例里的 `{argument name="…" default="…"}` 是作者留的变量——送模型之前换成你要的值，不变就换默认值，不要原样留着花括号。
4. 再调 `image_generate`。多个词的搜索没有结果时减少关键词；`category` 的取值见搜索返回的 `categories`。

在网页工作台里这一套是手动的：点开一条提示词，右侧面板分段修改、填变量、只留一种语言、从相似提示词里借句子，还能点「查看原图」看作者出的那张大图；提示词框和详情面板右上角的「AI 优化」可以保留这条的写法、把画面换成你指定的内容，也可以按其他方向交给对话模型改写一轮。

## 文生文：套用一条提示词的写法，或按方向优化

`image_prompt_refine` 是文本到文本：把一条提示词交给对话模型，拿回一条新的提示词，这一步不生成图片。请求由网关自己发起，按对话模型的 token 计费，照常记进「请求」页。两种用法：

- **套用风格，嵌入指定内容（`direction: "embed"`）**：看中一条案例的写法（版式、段落结构、比例与质量要求），想画别的内容。`prompt` 传那条案例，`note` 写要画什么（必填）：主体、场景、要出现在画面上的文字。新提示词保留案例的语言、结构、用语与技术要求，把描述画面的部分换成 `note` 的内容：占位（`[SUBJECT]`、`{argument …}`）直接换成具体内容，可以原样拿去生成；`note` 里写明要出现在画面上的文字（标题、书名、标语）会原样保留，不被翻译。

  ```json
  {"prompt": "<一条信息图案例的全文>", "direction": "embed", "note": "深海生物图鉴，主角是大王乌贼，标题写「大王乌贼」"}
  ```

- **在原提示词上润色**：补细节用 `detail`，太假用 `realistic`，构图乱用 `composition`，风格不鲜明用 `style`，氛围不对用 `light`，太长用 `concise`，画面里有文字用 `text`，要求自相矛盾或图像模型做不到用 `fix`，要英文用 `translate`；都不贴合就用 `custom`，把要求写在 `note` 里（比如「改成雨夜的街道，霓虹灯在湿地面上的反光」）。
- **模型只有两个**：`deepseek-v4-1-flash-1017`（默认）与 `claude-opus-5-5`，不传 `model` 用前者。两者都要在可调度账户的模型目录里才可用。
- **结果直接可用**：返回 JSON，`prompt` 是新提示词，原提示词的语言、结构、引号里的画面文字和 `{argument …}` 变量都保留（套用风格时占位换成具体内容）。可以反复调用，把上一轮的 `prompt` 当这一轮的输入，换个方向接着改。
- 改完记得检查长度：图片模型有 `promptLimit`，超出的部分会被截断。超了就再跑一轮 `concise`。

## 参考图（改图、合成、按风格出图）

- `images` 是数组，`image` 是只带一张时的简写。每一项可以写本机图片的**绝对路径**（MCP 里最省事）、`data:image/png;base64,…` 或裸 base64（PNG / JPEG / WebP）、`https://…` 网址（网关不去抓，交给上游去取），或者 `{"image": "…", "strength": 0.6}`。
- **先看模型能不能带图**：`image_models` 里 `references.limit` 是最多几张，0 表示不支持，没有这个字段表示这家没声明。超了张数或模型不支持，网关直接回 400，不会悄悄丢掉图——这时换一个支持的模型，或者少带几张，不要原样重试。
- 第一张是底图。`references.autoAspect` 为真时 `aspect_ratio` 可以写 `auto`，沿用第一张图的宽高比。
- `strength` 只在 `references.strength` 为真时生效（风格参考）。带图时不生效的参数列在 `references.omits` 里，写了也没用。带图的请求可能由同族的另一个模型承接（`references.via`），参数照常写。
- 单张不超过 10MB，合计不超过 20MB。历史记录里带着这次用的参考图，网页工作台点一条历史会把图一起填回来。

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
- **提示不支持参考图 / 参考图太多（400）**：换 `references.limit` 大于 0 的模型，或者减少张数。
- **优化提示词失败**：`没有可用的对话模型`（503）是可调度账户的模型目录里没有 `deepseek-v4-1-flash-1017` 与 `claude-opus-5-5`（账户没填推理凭据、没打开调度，或没刷新出模型目录）；`上游没有接受账户凭据`（502）是这家供应商的 Key 不对了；`没有返回改写结果` 多半是所选模型不听「只输出新提示词」，换另一个模型再试。
- **手动调参**：菜单栏右键「生图工作台…」打开网页工作台，打开即用，不需要填 Key（应用自动提供一把只能用于生图的「本地工作台」专用 Key）。提交生成不用等：点「生成图像」马上排进后台（历史里先出现一条「生成中」），可以接着改提示词、连着发几单，好了自动显示并提示，失败会写明原因并可一键重试。里面可以拖图、粘贴图当参考图，搜提示词库并在它上面改，点「AI 优化」按选定的方向让对话模型改写（默认是保留这条的写法、画面换成你指定的内容；结果留成版本，满意再填回提示词框），翻历史记录回填参数。
