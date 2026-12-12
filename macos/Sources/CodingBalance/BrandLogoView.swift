import SwiftUI

/// 品牌 Logo：品牌蓝圆角方块 + 白色「括号等式」标志。
/// 极简配色（品牌蓝 #2F7CF6 + 白），与 AppIcon.svg / docs/favicon.svg 保持同一视觉。
/// 几何与 kit 的 symbol-master.svg 同比例：256 空间、描边 26、圆帽圆角；
/// 符号视觉边界约 158x174，以 0.95 缩放居中（与 tile-blue.svg 一致）。
struct BrandLogoView: View {
    var size: CGFloat = 22

    var body: some View {
        let s = size * 0.95 / 256.0
        return ZStack {
            RoundedRectangle(cornerRadius: size * 0.21875, style: .continuous)
                .fill(Color(red: 47 / 255, green: 124 / 255, blue: 246 / 255))
            BraceEqualsShape()
                .stroke(.white, style: StrokeStyle(lineWidth: 26 * s, lineCap: .round, lineJoin: .round))
            EqualsBarsShape()
                .fill(.white)
        }
        .frame(width: size, height: size)
        .accessibilityLabel("Coding Balance")
    }
}

/// 一对构造花括号的描边轮廓（与 symbol-master.svg 同一条路径）
private struct BraceEqualsShape: Shape {
    func path(in rect: CGRect) -> Path {
        let s = rect.width * 0.95 / 256.0
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.midX + (x - 128) * s, y: rect.midY + (y - 128) * s)
        }
        var p = Path()
        // 左括号
        p.move(to: pt(100, 54))
        p.addCurve(to: pt(76, 76), control1: pt(82, 54), control2: pt(76, 62))
        p.addLine(to: pt(76, 114))
        p.addCurve(to: pt(62, 128), control1: pt(76, 122), control2: pt(71, 127))
        p.addCurve(to: pt(76, 142), control1: pt(71, 129), control2: pt(76, 134))
        p.addLine(to: pt(76, 180))
        p.addCurve(to: pt(100, 202), control1: pt(76, 194), control2: pt(82, 202))
        // 右括号
        p.move(to: pt(156, 54))
        p.addCurve(to: pt(180, 76), control1: pt(174, 54), control2: pt(180, 62))
        p.addLine(to: pt(180, 114))
        p.addCurve(to: pt(194, 128), control1: pt(180, 122), control2: pt(185, 127))
        p.addCurve(to: pt(180, 142), control1: pt(185, 129), control2: pt(180, 134))
        p.addLine(to: pt(180, 180))
        p.addCurve(to: pt(156, 202), control1: pt(180, 194), control2: pt(174, 202))
        return p
    }
}

/// 等号两画（与 symbol-master.svg 同比例：56x24、rx12，中心间距 48）
private struct EqualsBarsShape: Shape {
    func path(in rect: CGRect) -> Path {
        let s = rect.width * 0.95 / 256.0
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.midX + (x - 128) * s, y: rect.midY + (y - 128) * s)
        }
        func bar(_ x: CGFloat, _ y: CGFloat) -> Path {
            Path(roundedRect: CGRect(x: pt(x, y).x, y: pt(x, y).y,
                                     width: 56 * s, height: 24 * s),
                 cornerRadius: 12 * s, style: .continuous)
        }
        var p = bar(100, 92)
        p.addPath(bar(100, 140))
        return p
    }
}
