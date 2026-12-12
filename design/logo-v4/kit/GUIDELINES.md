# Coding Balance 品牌标志使用指南（v4）

**标志**：括号等式（Braced Equals）——一对构造花括号环抱一枚等号：代码的容器，装着两次等量计量；Coding 与 Balance 同框。括号中缝（中部外凸的尖）与圆帽端点是本标志的专属细节。

## 主标志（symbol）

| 文件 | 用途 |
|---|---|
| `symbol-master.svg` / `symbol-master-black.svg` | 主标志（黑，描边 26 圆帽），≥48px 场景 |
| `symbol-small.svg` | 小尺寸简笔版（≤32px：favicon/菜单栏），描边加粗 28、等号加厚 26 |
| `symbol-white.svg` | 反白版（深色背景，描边减细 8% → 24 抵消光晕） |
| `symbol-mono-2f7cf6.svg` | 品牌蓝单色版（官网顶栏、浅色背景） |
| `tile-blue.svg` | 蓝底白标圆角方块（favicon / App 图标 / README 头图） |
| `wordmark.svg` / `lockup-horizontal.svg` / `lockup-stacked.svg` | 字标与组合（手工构建几何单线字形，随 v3 延续） |

## 菜单栏（macOS 模板规范）

- 用黑色 PNG + alpha，`NSImage.isTemplate = true`，系统自动适配深浅色菜单栏
- App 内由 `AppState.makeLogoImage` 按 symbol-small 比例矢量绘制（256 空间、描边 28、缩放 size/210），无需加载图片
- 5 小时额度**进度环保留功能色**（绿/橙/红），属于状态指示，不是品牌标志

## 色彩

- **品牌蓝** `#2F7CF6`（唯一品牌色；黑白单色版必须始终可用）
- 允许组合：蓝底白标、白底蓝标、纯黑白
- 禁止：渐变、阴影、描边修饰弱形态；括号与等号以外的元素

## 应用位置

| 位置 | 资产 |
|---|---|
| README 头图 | `docs/logo.png`（512 tile） |
| 官网顶栏 | `docs/logo.svg`（品牌蓝单色版，24px） |
| favicon / touch icon | `docs/favicon.svg`、`docs/apple-touch-icon.png` |
| App 图标 | `macos/AppIcon.svg`（源）→ `macos/AppIcon.icns`（iconset 全尺寸） |
| 工作台 favicon | `macos/web-src/public/favicon.svg` → 构建进 `Resources/web/`；网关同目录供给 `/favicon.svg` 与 `/favicon.ico` |
| 菜单栏 | `AppState.makeLogoImage`（模板绘制） |
| 弹窗头部 | `BrandLogoView`（SwiftUI 同比例绘制） |

## 几何规格（重绘/实现时对齐）

- 画布 256；括号梗 x=76/180，中缝尖 x=62/194，端点 x=100/156，上下端 y=54/202
- 括号描边 26（黑稿）/28（小尺寸版）/24（反白版），圆帽圆角连接
- 等号两画：56x24（rx12），上画 y=92、下画 y=140（主版）；小尺寸版 56x26（rx13），y=91/139
- 蓝底瓦片：rx=56（256 画布），符号以 0.95 缩放居中

## 禁用示例

1. 不要拉伸/旋转标志；最小尺寸：完整版 32px，简笔版 16px
2. 安全区：标志四周留 ≥1/4 标志高度的空白
3. 不要把主版描边 26 直接用到 16px 深色菜单栏，用简笔版（描边 28）
4. 不要用字体排版替代表达式 `{=}` 再当标志——括号是构造路径，不是文本

## 交接备注

- 主标志为 stroke 版 master（描边构建），favicon/icns/代码绘制均按描边渲染；如需印刷刻字可再转填充轮廓
- 字标 CODING/BALANCE 为手工构建单线几何字形（随 v3 延续），如需印刷刻字可再转填充轮廓
- 测试记录：`../renders/`（尺寸阶梯/像素测试/背景/货架测试全过）；审计 98/100
- 商标查重：本设计为原创概念，与 logo 库 1400+ 标无撞车；商用前建议做一次正式商标检索
