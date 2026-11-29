# 设计稿原型说明

本目录是「本地网关」设计稿的 SwiftUI 原型源码，对应上一级目录的 7 张 PNG。它不在构建目标内，正式实现时以这里为基础移植。

## 如何生成的

把 `macos/Sources/CodingBalance` 复制到临时目录，对副本打三处小补丁，加上本目录的文件，用 `swift build` 编译后以 `CB_DESIGN_OUT=<输出目录>` 运行，原型会把每个界面离屏渲染成 2x PNG 后退出。

设计稿模式不读取真实账户、不联网、不写日志。示例数据全部是虚构的。

## 对正式代码打过的补丁（仅临时副本）

- `AppState.swift`：`init()` 开头增加设计稿模式分支；`log()` 在设计稿模式下直接返回。
- `Models.swift`：`Account` 增加 `inferenceKey`、`routingEnabled` 两个字段。
- `MenuBarView.swift`：`MenuTab` 增加 `.gateway`，`switch` 增加对应分支。
- `CodingBalanceApp.swift`：替换为不展示窗口的入口。

## 哪些会移植，哪些不会

| 文件 | 去向 |
|---|---|
| `GatewayPanelView.swift`、`ManagementView.swift`、`GatewaySettingsPane.swift`、`AccessPane.swift`、`RequestsPane.swift` | 移植为正式界面 |
| `DesignComponents.swift` | 移植通用组件（`Card`、`Tag`、`SectionLabel`、`SettingRow`、`InfoRow`、`StatTile`、`SwitchPill` 除外） |
| `GatewayModels.swift`、`GatewayStore.swift` | 类型定义保留；示例数据 `DesignMocks` 不移植 |
| `SheetMocks.swift` | 并入正式的 `AccountEditorView` 和新建 Key 表单 |
| `DesignHarness.swift`、`SwitchPill` | 仅设计稿使用，不移植 |

`SwitchPill` 是自绘开关：系统的 `Toggle` 在离屏渲染里不反映状态，所以设计稿用它代替。正式实现用系统 `Toggle`。
