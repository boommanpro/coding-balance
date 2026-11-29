import SwiftUI

// MARK: - 设计稿通用组件（沿用现有视觉：14pt 圆角卡片、胶囊徽标、等宽数字）

/// 卡片：controlBackgroundColor 底 + 14pt 圆角
struct Card<Content: View>: View {
    var padding: CGFloat = 14
    private let content: Content

    init(padding: CGFloat = 14, @ViewBuilder content: () -> Content) {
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

/// 统计胶囊（与额度页「周剩/月剩」一致）
struct StatPill: View {
    let icon: String
    let label: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.caption2)
            Text(label).font(.caption2)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Capsule().fill(Color.accentColor.opacity(0.12)))
        .foregroundColor(.secondary)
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

/// 无边框图标按钮
struct IconButton: View {
    let systemImage: String
    let help: String
    var tint: Color? = nil
    var action: () -> Void = {}

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
        }
        .buttonStyle(.borderless)
        .foregroundColor(tint)
        .help(help)
    }
}

/// 设置行：标题 + 右侧控件，下方可选说明（说明占满列宽并按内容定高，避免撑宽窗口）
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
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                Spacer()
                control
            }
            if let caption {
                Text(caption)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// 只读事实行（安全说明用）
struct InfoRow: View {
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundColor(.green)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(detail).font(.caption).foregroundColor(.secondary)
            }
        }
    }
}

/// 统计小卡（标题 + 大号等宽数字）
struct StatTile: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundColor(.secondary)
            Text(value)
                .font(.system(.title3, design: .rounded).weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
    }
}

extension View {
    /// 等宽字体修饰（地址、Key、耗时等）
    func mono(_ style: Font.TextStyle = .callout) -> some View {
        font(.system(style, design: .monospaced))
    }
}

/// 设计稿用开关：系统 NSSwitch 在离屏渲染里不反映状态，这里按 macOS 样式自绘
/// （正式实现使用系统 Toggle + .switch）
struct SwitchPill: View {
    let on: Bool
    var small = false
    var disabled = false

    var body: some View {
        let width: CGFloat = small ? 32 : 38
        let height: CGFloat = small ? 18 : 22
        let knob = height - 4
        return Capsule()
            .fill(on ? Color(red: 52 / 255, green: 199 / 255, blue: 89 / 255) : Color(white: 0.82))
            .overlay(
                Circle()
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.18), radius: 1, y: 1)
                    .frame(width: knob, height: knob)
                    .offset(x: on ? (width - knob) / 2 - 1 : -(width - knob) / 2 + 1)
            )
            .overlay(Capsule().strokeBorder(Color.black.opacity(on ? 0.02 : 0.08), lineWidth: 1))
            .frame(width: width, height: height)
            .opacity(disabled ? 0.45 : 1)
    }
}
