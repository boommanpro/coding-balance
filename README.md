# Coding Balance

<p align="center">
  <img src="docs/logo.png" width="88" height="88" alt="Coding Balance logo">
</p>

<p align="center">
  <strong>火山方舟 Coding Plan 额度 &amp; Venice 余额 · macOS 菜单栏实时监控 · 本地 AI 网关</strong>
</p>

<p align="center">
  <a href="https://github.com/boommanpro/coding-balance/actions/workflows/build.yml"><img src="https://github.com/boommanpro/coding-balance/actions/workflows/build.yml/badge.svg" alt="Build"></a>
  <a href="https://boommanpro.github.io/coding-balance/"><img src="https://github.com/boommanpro/coding-balance/actions/workflows/pages.yml/badge.svg" alt="Pages"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue" alt="License"></a>
  <img src="https://img.shields.io/badge/platform-macOS%2013%2B-lightgrey" alt="Platform">
  <img src="https://img.shields.io/badge/made_with-Swift-orange" alt="Swift">
</p>

<p align="center">
  <a href="https://boommanpro.github.io/coding-balance/">🌐 项目官网（下载 / 使用 / 更新历史）</a>
  ·
  <a href="https://github.com/boommanpro/coding-balance/releases">⬇ 下载最新版</a>
  ·
  <a href="CHANGELOG.md">📝 更新历史</a>
</p>

菜单栏实时监控额度与余额：**火山方舟**显示近 5 小时剩余进度环与百分比，**Venice** 显示美元余额；点击查看明细与模型列表，支持多平台多账户切换。数据来自各平台官方 API，与控制台 1:1。

从 v2.0 起，它还是一个**本地 AI 网关**：本机的 Claude Code、Codex、ZCode 等工具只认识 `http://127.0.0.1:18790` 和一把客户端 Key，真实上游密钥只存在钥匙串里；多个账户之间按剩余额度自动调度，用尽或出错自动切换。

![菜单栏状态项](docs/screenshots/menubar.png)

## 支持平台

| 平台 | 凭据 | 额度/余额展示 | 模型列表 | 默认刷新频率 |
|---|---|---|---|---|
| [火山方舟](https://www.volcengine.com/product/ark) | AK/SK（IAM 子账号即可） | Coding Plan 各周期已用百分比 / Agent Plan AFP 绝对值 | 套餐模型 + QPS/RPM/TPM 限流 + 元价格 | 60 秒 |
| [Venice](https://venice.ai) | API Key（[Inference/Admin 均可](https://venice.ai/settings/api)） | USD/DIEM/附赠余额、可消费状态、Key 层级与到期 | 当前 Key 可用的全模态模型 + RPM/TPM 限流 + $ 价格 | 20 分钟 |

> 各平台刷新频率可用 `defaults write com.codingbalance.menu codingbalance.refreshInterval.<ark|venice> -int <秒>` 覆盖；接入新平台只需实现 `Provider` 协议并在 `ProviderKind` / `makeProvider` 注册。

## 功能

- **菜单栏圆形指示**：近 5 小时剩余进度环 + 百分比（绿 ≥50%、橙 20–50%、红 <20%）
- **左键详情弹窗**：5h 大圆环主视觉 + 周/月统计 + 三个额度窗口明细（已用/剩余进度条、下次重置时间）
- **右键快捷菜单**：刷新 / 管理账户 / 退出
- **多平台**：火山方舟（AK/SK，套餐额度）与 Venice（API Key，按量美元余额）混用，账户编辑表单按平台自动切换
- **Venice 余额**：USD / DIEM / 附赠额度明细、可消费状态、Key 层级与到期时间、限额周期重置时间；菜单栏直接显示余额金额
- **Venice 账单日**：附赠额度按月刷新且日期与账户绑定（接口不返回），可按账户自定义「每月几号刷新」，余额卡显示本期账单周期、已过进度与距刷新天数
- **账户禁用**：临时下线某个账户无需删除——禁用后保留配置、停止刷新并移出账户切换，可随时启用
- **Venice 模型**：展示当前 Key 可用的全部模态模型（文本/图像/视频/语音…），RPM/TPM 限流与价格（$/百万tokens，图像按张/档），支持模态过滤与模态徽标
- **多账户**：切换「当前使用账户」即刷新并持久化，账户总览一键切换
- **本地网关**：在本机起一个只监听 `127.0.0.1` 的代理，Anthropic（`/v1/messages`）与 OpenAI（`/v1/*`）两种协议直接透传，流式响应逐块转发。工具里只填网关地址和一把客户端 Key
- **多账户按额度调度**：策略可选「优先级」或「额度优先」；同一段对话固定走同一账户，账户用尽或出错时自动转移到下一个。额度快照显示某个窗口已用尽的账户不再被尝试，收到 429 会立即刷新额度
- **客户端 Key**：每个工具单独一把，可停用、删除，泄露时不用换上游密钥
- **请求日志**：每次请求走了哪个账户、状态码、耗时、是否发生转移、token 用量；不记录请求头、请求体和对话内容
- **生图**：在同一套账户与客户端 Key 之上提供图片生成：OpenAI Images 形状的统一接口、MCP（`image_generate` 等 9 个工具，带提示词库检索、文生文优化提示词与参考图）和网页工作台。入口只认与供应商无关的统一模型，接新供应商只需实现一个适配器。目前接入 Venice
- **凭据存钥匙串**：上游密钥与客户端 Key 都存在 macOS 钥匙串，账户配置文件里不再有明文
- **模型速查**：弹窗「模型」页展示套餐可用模型及 QPS（≈RPM/60）、RPM/TPM 限流与单价
- **自动刷新**：按平台差异化频率——方舟每 60 秒、Venice 每 20 分钟（可用 `defaults write com.codingbalance.menu codingbalance.refreshInterval.<平台> -int <秒>` 覆盖，默认优先）；支持 Coding Plan（百分比额度）与 Agent Plan（AFP 绝对值）
- **隐私安全**：凭据存本机钥匙串，不上传第三方；网关只监听回环地址，拒绝来自其他网页的请求（只放行它自己托管的工作台页面）

![详情弹窗](docs/screenshots/popover.png)

## 下载与安装

1. 前往 [GitHub Releases](https://github.com/boommanpro/coding-balance/releases) 下载 `CodingBalance-macOS-vX.Y.Z.zip`
2. 解压后将 `CodingBalance.app` 拖入「应用程序」
3. 首次打开在「系统设置 → 隐私与安全性」允许，或右键应用 → 打开
4. 点击菜单栏齿轮 ⚙ → 添加账户 → 填入 AK/SK → 测试连接 → 保存

> 从 v1.5 及更早版本升级：首次启动会把凭据从 `accounts.json` 迁入 macOS 钥匙串，并重写该文件去掉明文。建议升级前先备份这个文件。应用用 Apple Development 身份签名（`make_app.sh` 自动找；找不到时退回 ad-hoc）：钥匙串条目按签名授权信任应用，签名不变就不用重新授权。从 ad-hoc 换到身份签名的那一次（或 ad-hoc 时代每次重新构建后的第一次）读取钥匙串时系统会要求授权，选「始终允许」——注意屏幕休眠时（dark wake）系统弹不出授权框，读取会失败并在应用日志里记 `In dark wake, no UI possible`，屏幕亮起来后重启应用再点即可。所有凭据合并在一个钥匙串条目里，所以只需授权一次。

> 从源码构建：`cd macos && ./make_app.sh`（需 Swift 工具链；装了 npm 时会同时构建工作台前端 `macos/web-src/`，没装就用仓库里已构建好的那一份）。

## 使用说明

- **AK/SK 获取（方舟）**：[火山引擎 · API 访问密钥管理](https://console.volcengine.com/iam/keymanage)（建议 IAM 子账号并授予 `ark:GetCodingPlanUsage` 权限）
- **API Key 获取（Venice）**：[venice.ai/settings/api](https://venice.ai/settings/api) 生成，Inference / Admin 类型均可查询余额与限流
- **网络代理（Venice）**：api.venice.ai 需可直连；不可直连时在设置窗口「通用」区填写 HTTP 代理（如 `http://127.0.0.1:7897`），仅 Venice 请求使用，留空走系统代理
- **刷新频率**：默认方舟 60 秒、Venice 20 分钟；可后台覆盖，如 `defaults write com.codingbalance.menu codingbalance.refreshInterval.venice -int 600`（ark/venice，单位秒，<30 视为无效回落默认）
- **交互**：左键=详情，右键=菜单，悬停=账户名与 5h 剩余/余额，弹窗内切换多账户
- **数据源**：方舟 `GetCodingPlanUsage`（Coding Plan，5h/周/月 已用百分比）、`GetAFPUsage`（Agent Plan，AFP 绝对值）、`GetPersonalPlan`（套餐信息）；Venice `GET /api_keys/rate_limits`（余额/层级/每模型限流）、`GET /models?type=all`（模型目录与价格）

### 网关接入

1. **给账户填推理凭据**：编辑方舟账户，在「网关转发」里填入方舟控制台「API Key 管理」创建的 API Key（调用走 Coding Plan 额度）。不填的账户只监控额度。Venice 账户的 API Key 自动可用于转发
2. **打开网关**：弹窗切到「网关」页，打开开关。首次会自动生成一把客户端 Key 并打开「接入」页
3. **接入工具**：在「接入」页选工具和客户端 Key，复制配置片段

| 工具 | 地址 | 鉴权 |
|---|---|---|
| Claude Code 等 Anthropic 兼容工具 | `http://127.0.0.1:18790` | `ANTHROPIC_AUTH_TOKEN=<客户端 Key>` |
| Codex、OpenAI SDK 等 OpenAI 兼容工具 | `http://127.0.0.1:18790/v1` | `Authorization: Bearer <客户端 Key>` |

- 统一入口按模型名选供应商：模型在哪个供应商的模型列表里就归哪个，都不在则归排在前面的供应商。也可以用模型名前缀 `ark/`、`venice/`，或显式路径 `/ark/anthropic/*`、`/ark/openai/*`、`/venice/*`
- 端口默认 18790，被占用时自动改用下一个可用端口，以「接入」页显示的地址为准
- 网关只做同协议透传，不做格式转换。Claude Code 只能接方舟（Venice 不提供 Anthropic 协议）
- 网关开着时应用需要保持运行；退出应用后指向它的工具会连接失败

### 生图

生图与对话走同一个网关、同一套客户端 Key，目前接入 Venice。三种用法：

| 入口 | 地址 | 鉴权 |
|---|---|---|
| 网页工作台 | `http://127.0.0.1:18790/` | 打开即用，不需要填 Key（见下） |
| MCP | `http://127.0.0.1:18790/mcp` | `Authorization: Bearer <客户端 Key>` |
| HTTP 接口 | `POST http://127.0.0.1:18790/v1/images/generations`、`GET /v1/images/models` | `Authorization: Bearer <客户端 Key>` |

- 模型可以不填（用推荐的默认模型），也可以写「供应商/模型」指定走哪一家，与对话的约定一致
- 每个模型的能力（尺寸怎么指定、支持哪些质量和参数、价格）见 MCP 的 `image_models` 或 `/v1/images/models`；模型不支持的参数会被忽略，供应商特有的参数通过 `params` 原样交给上游
- HTTP 接口是 OpenAI Images 的形状，另有扩展键 `aspect_ratio`、`resolution`、`negative_prompt`、`seed`、`format`、`params`；默认回 `url`，`response_format=b64_json` 直接回内容
- 上游生成一般要 30～90 秒。`image_generate` 默认同步等 20 秒，没完成会返回 `task_id`，改调 `get_image_result` 继续等，不要重复提交
- **参考图**：`images`（或单张的 `image`）可以写本机文件的绝对路径、base64、http(s) 网址或带 `strength` 的对象，用来照着一张图改、合成几张图、按风格出图。能不能带、最多几张、带图时哪些参数不生效，看 `image_models` 返回的 `references`；超了张数或模型不支持直接回 400
- **提示词库**：随应用打包 awesome-gpt-image-2 的 546 个案例（MIT，带预览图、作者与原帖地址）、22 份写法指南和 41 条精选预设。工作台左上角点「更新」可以让网关从七个开源仓库拉最新的内容（再加 awesome-prompts、awesome-gpt4o-images、Awesome-Nano-Banana-images、Awesome-Seedream-Four-Images、awesome-nanobanana-pro、awesome-gpt-image-2-API-and-Prompts，许可见内置文档），一共一千四百多条；导入的那份存在数据目录的 `image-prompt-library/`。写提示词之前先用 `image_prompt_search` 找同类案例、`image_prompt_get` 取全文、相似案例与指南，在现成的写法上改
- **AI 优化提示词**：文生文——把一条提示词交给对话模型，拿回一条新的提示词。最常用的方向是「套用风格，嵌入指定内容」：看中一条案例的写法，写上要画的内容，新提示词沿用它的语言、结构与技术要求，画面换成你指定的；其余方向（丰富细节、提升真实感、优化构图、强化风格、光影氛围、精简、文字排版、检查修正、译成英文、自定义要求）在原提示词上润色。用来改写的对话模型只有 `deepseek-v4-1-flash-1017`（默认）与 `claude-opus-5-5`。MCP 用 `image_prompt_refine`，工作台点提示词框右上角的「AI 优化」。每次优化按对话模型的 token 计费，照常记进「请求」页
- 图片默认保存到 `~/Library/Application Support/CodingBalance/images/`，MCP 可以用 `save_dir` 另存（默认目录留一份副本，工作台的历史才看得到）；最近 500 条记录可用 `image_recent` 查看、`image_delete` 删除
- 生图请求会出现在「请求」页并带「生图」标签。图片余额不足（402）只回给这次请求，不会冷却账户
- ZCode 的 MCP 配置可在「接入」页选「生图 MCP」直接复制；给 AI 用的说明见 `skills/image-studio/SKILL.md`，装到 `~/.agents/skills/` 即可
- 网页工作台：左侧提示词库即时搜索、按段修改与借鉴相似提示词；中间是提示词、参考图（选文件 / 拖入 / 粘贴 / 从结果或历史取）与结果；右侧参数随模型能力变化。「AI 优化」面板把提示词交给对话模型按选定方向改写，结果留成版本，满意再填回提示词框。草稿自动保存，历史点一条即可回填；结果、历史与提示词库里的图可以放大看，提示词库还能看原图。界面为亮色主题，用 React + Semi UI 构建（源码在 `macos/web-src/`，`npm run dev` 起开发服务器、`npm run build` 构建进 `Resources/web`）。
- 网页工作台不要求填 Key：应用开启网关时自动创建一把「本地工作台」专用 Key（在「接入」页带「工作台」标记），网关在返回工作台页面时把它写进页面。这把 Key 只能用于生图与工作台接口，直接调不了对话（工作台里的「AI 优化」经由网关调用对话模型）；停用它工作台会提示怎么恢复，删除它下次开启网关会重新创建
- **接新供应商**：实现 `ImageProviderAdapter` 的三个纯函数（目录翻译、请求翻译、响应解析），在 `InferenceEndpoints.image` 配上生图端点，再到 `ImageAdapters.table()` 登记。入口、工作台、skill、历史都不用改。方舟的适配器（OpenAI 形状）已就位，但它的图片接口地址尚未确认，没有启用

### 应用命令行

直接运行应用的可执行文件，可以不经过界面做两件事。用应用自己的进程来做，钥匙串条目才归应用所有：

```bash
APP=/Applications/CodingBalance.app/Contents/MacOS/CodingBalance
"$APP" --issue-client-key "Claude Code"   # 新建一把客户端 Key，明文打印到标准输出
"$APP" --register-login-item               # 注册为登录时启动，打印注册状态
```

应用运行期间用 `--issue-client-key` 签发的 Key 不用重启就能生效。登录时启动要求应用放在「应用程序」文件夹。网关的开关状态会记住：开着时退出应用，下次登录启动后网关自动开启。

![管理账户](docs/screenshots/settings.png)

## Python CLI（可选）

环境要求：Python 3.8+（仅标准库）。

```bash
export ARK_ACCESS_KEY=<你的AK>  ARK_SECRET_KEY=<你的SK>
python3 coding_balance.py auth-check      # 验证凭据
python3 coding_balance.py quota           # 查看剩余额度
python3 coding_balance.py quota --watch 10  # 每 10 秒刷新
python3 coding_balance.py models --coding-plan
python3 coding_balance.py pricing --coding-plan
python3 coding_balance.py ratelimit            # 查看模型限流（RPM/TPM，QPS≈RPM/60）
python3 coding_balance.py ratelimit --search doubao
python3 coding_balance.py selftest        # 校验签名实现
```

## 实现原理

- **签名**：按官方《签名方法》实现火山引擎 HMAC-SHA256（AK/SK → 逐级派生 kSigning）
- **API**：`GetCodingPlanUsage`（公网 OpenAPI）、`GetAFPUsage`、`GetPersonalPlan`、`ListArkCodingPlanModel`、`ListFoundationModels`、`ListModelActivations`
- **桌面端**：SwiftUI + AppKit `NSStatusItem`，无第三方依赖
- **网关**：Network.framework 上的精简 HTTP/1.1 监听 + `URLSession` 流式转发；账户选择、会话粘性与冷却在 `GatewayRouter`（actor）里，界面状态在 `GatewayStore`
- **测试**：`cd macos && swift test`。端到端测试在本机起模拟上游，不访问真实接口
- **平台扩展**：`Provider` 协议抽象，`ProviderKind` / `makeProvider` 中注册新平台即可
- **生图**：`Gateway/Images/`。`ImageRequest` / `ImageModelSpec` / `ImageResult` 是与供应商无关的统一模型；`ImageProviderAdapter` 约定某一家怎么调（`VeniceImageAdapter`、`OpenAIImagesAdapter`）；`ImageService` 管目录缓存、校验、落盘、历史、提示词库与收藏；`ImagePromptSources` / `ImagePromptLibraryBuilder` / `ImagePromptUpdater` 把七个开源仓库的内容解析、合成成提示词库，并在应用里更新；`ImagePrompts.swift` 是提示词库的类型与检索（HTTP、MCP 与工作台共用同一套打分）；`ImageRoutes` 是各个入口（HTTP 接口、MCP、工作台静态页）；`ImageRefine.swift` 是提示词二次优化的方向、消息组装与结果清洗，发请求的 `GatewayEngine+Chat.swift` 是网关自己发起对话的通道。与对话不同，统一的生图接口会做一次「OpenAI 形状 ⇄ 供应商原生格式」的转换，原生路径仍可透传

## 版本更新历史

见 [CHANGELOG.md](CHANGELOG.md) 与 [GitHub Releases](https://github.com/boommanpro/coding-balance/releases)。

## 相关链接

- 项目官网：https://boommanpro.github.io/coding-balance/
- 官方 Ark CLI：https://ark.volcengine.com/region:cn-beijing/docs/ark/ark-cli
- 签名方法：https://www.volcengine.com/docs/6369/67269
- Base URL 及鉴权：https://docs.volcengine.com/docs/82379/1298459
- AFP 抵扣规则：https://docs.volcengine.com/docs/82379/2516283
- Venice API 文档：https://docs.venice.ai/api-reference/api-spec

## License

[MIT](LICENSE)
