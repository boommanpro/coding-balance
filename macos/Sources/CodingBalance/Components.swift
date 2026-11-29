import AppKit
import SwiftUI

// MARK: - 通用组件
//
// 弹窗和管理窗口用同一种层次：白底圆角卡片放在灰底上，靠白与灰的对比分区，不再套灰色分组框。
// 字号约定：卡片标题 13、设置项与正文 14、说明 12、等宽地址 15。

/// 卡片：controlBackgroundColor 底 + 圆角
struct Card<Content: View>: View {
    var padding: CGFloat = 16
    private let content: Content

    init(padding: CGFloat = 16, @ViewBuilder content: () -> Content) {
        self.padding = padding
        self.content = content()
    }

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .controlBackgroundColor)))
    }
}

/// 卡片标题行：半粗灰字，右侧可以放一个操作
struct CardHeader<Trailing: View>: View {
    let title: String
    private let trailing: Trailing

    init(_ title: String, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .center) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.secondary)
            Spacer()
            trailing
        }
    }
}

extension CardHeader where Trailing == EmptyView {
    init(_ title: String) {
        self.init(title) { EmptyView() }
    }
}

/// 小徽标（与「已禁用」一致：9pt 半粗、胶囊淡底）
struct Tag: View {
    let text: String
    let color: Color

    init(_ text: String, _ color: Color) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold))
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.14)))
            .foregroundColor(color)
    }
}

/// 区块小标题（caption 灰字 + 可选补充）
struct SectionLabel: View {
    let title: String
    var detail: String? = nil

    var body: some View {
        HStack(spacing: 6) {
            Text(title).font(.caption).foregroundColor(.secondary)
            if let detail {
                Text(detail).font(.caption2).foregroundColor(.secondary.opacity(0.75))
            }
            Spacer()
        }
    }
}

/// 说明文字：占满列宽并按内容定高，避免把窗口撑宽。
/// 不传 size 时是弹窗用的 caption（10pt）；管理窗口里传 12
struct Caption: View {
    let text: String
    var color: Color = .secondary
    var size: CGFloat? = nil

    init(_ text: String, color: Color = .secondary, size: CGFloat? = nil) {
        self.text = text
        self.color = color
        self.size = size
    }

    var body: some View {
        Text(text)
            .font(size.map { Font.system(size: $0) } ?? .caption)
            .foregroundColor(color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// 设置行：左边标题、右边控件，下面可选一行说明
struct SettingRow<Control: View>: View {
    let title: String
    var caption: String? = nil
    private let control: Control

    init(_ title: String, caption: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title
        self.caption = caption
        self.control = control()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.system(size: 14))
                Spacer()
                control
            }
            .frame(minHeight: 26)
            if let caption {
                Caption(caption, size: 12)
            }
        }
        .padding(.vertical, 2)
    }
}

/// 统计条里的一项：大号等宽数字 + 小标签
struct StatItem: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: value)
                .font(.system(size: 17, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(label).font(.system(size: 11)).foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 等宽文本块（配置片段）
struct CodeBlock: View {
    let lines: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(verbatim: line)
                    .font(.system(size: 13, design: .monospaced))
                    .lineLimit(1)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .textBackgroundColor)))
    }
}

/// 无边框图标按钮
struct IconButton: View {
    let systemImage: String
    let help: String
    var tint: Color? = nil
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
        }
        .buttonStyle(.borderless)
        .foregroundColor(tint)
        .help(help)
    }
}

extension View {
    /// 等宽字体（地址、Key、耗时等）
    func mono(_ style: Font.TextStyle = .callout) -> some View {
        font(.system(style, design: .monospaced))
    }
}

// MARK: - 格式化

private let shortTimeFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm"
    return formatter
}()

private let shortDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "MM-dd HH:mm"
    return formatter
}()

/// 当天显示 HH:mm，否则 MM-dd HH:mm
func shortTime(_ date: Date) -> String {
    Calendar.current.isDateInToday(date) ? shortTimeFormatter.string(from: date) : shortDateFormatter.string(from: date)
}

/// 毫秒耗时：不足 1 秒显示毫秒
func elapsedText(_ ms: Int) -> String {
    ms >= 1000 ? String(format: "%.1fs", Double(ms) / 1000) : "\(ms)ms"
}

/// 把文本放进剪贴板
func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}
