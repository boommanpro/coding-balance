# Coding Balance 品牌标志使用指南

**标志**：Spirit Level（水准仪气泡居中）——气泡停在正中即「平衡/余额健康」，隐喻直接来自品牌词 Balance。

## 主标志（symbol）

| 文件 | 用途 |
|---|---|
| `symbol-master.svg` | 主标志（黑，含刻度细节），≥48px 场景 |
| `symbol-small.svg` | 小尺寸简笔版（≤32px：favicon/菜单栏），无刻度 |
| `symbol-reversed.svg` | 反白版（深色背景，环带略细 10%） |
| `symbol-mono.svg` | 品牌蓝单色版 `#2F7CF6` |
| `tile-blue.svg` | 蓝底白标圆角方块（favicon / App 图标 / README 头图） |
| `wordmark.svg` / `lockup-stacked.svg` | 字标与组合（手工构建几何单线字形，非字体排版） |

## 菜单栏（macOS 模板规范）

- 用黑色 PNG + alpha，`NSImage.isTemplate = true`，系统自动适配深浅色菜单栏
- 资产：`menubar/menubar-{16,18,22}pt-black-template.png`（@1x）+ `@2x.png`
- App 内已由 `AppState.makeLogoImage` 按同比例矢量绘制，无需加载图片
- 5 小时额度**进度环保留功能色**（绿/橙/红），属于状态指示，不是品牌标志

## 色彩

- **品牌蓝** `#2F7CF6`（唯一品牌色；黑白单色版必须始终可用）
- 允许组合：蓝底白标、白底蓝标、纯黑白
- 禁止：渐变、阴影、描边修饰弱形态；环带与气泡以外的元素

## 应用位置

| 位置 | 资产 |
|---|---|
| README 头图 | `docs/logo.png`（512 tile） |
| 官网顶栏 | `docs/logo.svg`（品牌蓝简笔版，24px） |
| favicon / touch icon | `docs/favicon.svg`、`docs/apple-touch-icon.png` |
| App 图标 | `macos/AppIcon.svg`（源）→ `macos/AppIcon.icns` |
| 菜单栏 | `AppState.makeLogoImage`（模板绘制） |
| 弹窗头部 | `BrandLogoView`（SwiftUI 同比例绘制） |

## 禁用示例

1. 不要拉伸/旋转标志（它本身是水平的，竖排场景用 lockup-stacked）
2. 最小尺寸：完整版 48px，简笔版 16px
3. 安全区：标志四周留 ≥1/4 标志高度的空白
4. 不要把刻度线版本用到 16px（细节会糊），用简笔版

## 交接备注

- 字标 CODING/BALANCE 为手工构建单线几何字形（stroke 版 master），如需印刷刻字可再转填充轮廓
- 测试记录：`../renders/preview*.png`（尺寸阶梯/像素测试/背景/货架测试全过）；审计 97-100 分
- 商标查重：本设计为原创概念；商用前建议做一次正式商标检索
