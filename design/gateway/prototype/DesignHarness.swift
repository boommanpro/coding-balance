import AppKit
import SwiftUI

/// 设计稿离屏渲染：把原型视图画成 PNG 后退出（仅设计稿模式使用，不读真实账户、不联网）
@MainActor
enum DesignHarness {
    private enum Style { case popover, window, sheet }

    private static let scale: CGFloat = 2
    /// 与真实窗口底色一致（现有截图采样约 #F0F0F0）；离屏窗口取不到系统窗口底色
    private static let windowFill = NSColor(white: 0.941, alpha: 1)
    private static var appState: AppState!
    private static var gateway: GatewayStore!
    private static var outputDir: URL!

    static func start(_ state: AppState, outputDir: String) {
        appState = state
        self.outputDir = URL(fileURLWithPath: outputDir)
        try? FileManager.default.createDirectory(at: self.outputDir, withIntermediateDirectories: true)

        state.accounts = DesignMocks.accounts
        state.balances = DesignMocks.balances
        state.activeAccountID = DesignMocks.main
        state.lastRefresh = DesignMocks.now
        gateway = GatewayStore()

        // 安全兜底：90 秒内未完成则退出
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) {
            fputs("design harness timeout\n", stderr)
            exit(2)
        }

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 800_000_000)
            await renderAll()
            exit(0)
        }
    }

    private static func renderAll() async {
        guard let state = appState, let gw = gateway else { return }

        // 1. 弹窗「网关」页
        await render("01-popover-gateway", size: NSSize(width: 400, height: 560), style: .popover) {
            MenuBarView(initialTab: .gateway)
                .environmentObject(state)
                .environmentObject(gw)
        }

        // 2. 管理窗口四个页签
        await render("02-manage-accounts", size: nil, style: .window, title: "Coding Balance") {
            ManagementView(tab: .accounts)
                .environmentObject(state)
                .environmentObject(gw)
        }
        await render("03-manage-gateway", size: nil, style: .window, title: "Coding Balance") {
            ManagementView(tab: .gateway)
                .environmentObject(state)
                .environmentObject(gw)
        }
        await render("04-manage-access", size: nil, style: .window, title: "Coding Balance") {
            ManagementView(tab: .access)
                .environmentObject(state)
                .environmentObject(gw)
        }
        await render("05-manage-requests", size: nil, style: .window, title: "Coding Balance") {
            ManagementView(tab: .requests)
                .environmentObject(state)
                .environmentObject(gw)
        }

        // 3. 表单
        await render("06-account-editor", size: nil, style: .sheet, title: "添加账户") {
            AccountEditorMockView()
        }
        await render("07-new-client-key", size: nil, style: .sheet, title: "新建客户端 Key") {
            NewKeySheetMockView()
        }
    }

    // MARK: 渲染

    private static func render<V: View>(_ name: String, size: NSSize?, style: Style, title: String = "",
                                        @ViewBuilder content: () -> V) async {
        let hosting = NSHostingController(rootView: content())
        let window = NSWindow(contentViewController: hosting)
        window.title = title
        window.hasShadow = false
        if style == .popover {
            window.styleMask = [.borderless]
            window.isOpaque = false
            window.backgroundColor = .clear
        } else if style == .sheet {
            // 表单按 sheet 呈现：无标题栏
            window.styleMask = [.borderless]
            window.titleVisibility = .hidden
            window.backgroundColor = windowFill
        } else {
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.backgroundColor = windowFill
        }

        if let size {
            window.setContentSize(size)
        } else {
            window.setContentSize(hosting.view.fittingSize)
        }
        // 放到屏幕外：走真实的布局与绘制，但不会出现在用户眼前
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.orderFrontRegardless()
        hosting.view.layoutSubtreeIfNeeded()
        try? await Task.sleep(nanoseconds: 900_000_000)

        if size == nil {
            // Form / List 等控件首帧后才给出真实高度，按最终内容高度再定一次
            let fit = hosting.view.fittingSize
            if abs(fit.height - window.contentLayoutRect.height) > 1 {
                window.setContentSize(fit)
                hosting.view.layoutSubtreeIfNeeded()
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }

        let target = style == .popover ? hosting.view : (hosting.view.superview ?? hosting.view)
        target.layoutSubtreeIfNeeded()
        target.displayIfNeeded()
        let bounds = target.bounds
        guard let captured = makeRep(bounds.size) else { return }
        target.cacheDisplay(in: bounds, to: captured)
        window.orderOut(nil)

        switch style {
        case .popover:
            // 弹窗内容背景透明，合成到圆角浅灰底上（模拟 Popover 材质）
            let margin: CGFloat = 28
            let canvasSize = NSSize(width: bounds.width + margin * 2, height: bounds.height + margin * 2)
            guard let canvas = makeRep(canvasSize), let ctx = NSGraphicsContext(bitmapImageRep: canvas) else { return }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            let rect = NSRect(x: margin, y: margin, width: bounds.width, height: bounds.height)
            let path = NSBezierPath(roundedRect: rect, xRadius: 14, yRadius: 14)
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.20)
            shadow.shadowBlurRadius = 22
            shadow.shadowOffset = NSSize(width: 0, height: -8)
            ctx.saveGraphicsState()
            shadow.set()
            NSColor(white: 0.905, alpha: 1).setFill()
            path.fill()
            ctx.restoreGraphicsState()
            path.addClip()
            let image = NSImage()
            image.addRepresentation(captured)
            image.draw(in: rect)
            NSGraphicsContext.restoreGraphicsState()
            save(canvas, name)
        default:
            // 窗口底色由窗口服务器绘制、不在视图捕获范围内，这里补画；
            // 管理窗口擦掉灰色的红绿灯后叠上彩色圆点，表单裁成圆角面板
            let canvasSize = bounds.size
            guard let canvas = makeRep(canvasSize), let ctx = NSGraphicsContext(bitmapImageRep: canvas) else { return }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx

            let panel = style == .sheet
                ? NSBezierPath(roundedRect: NSRect(origin: .zero, size: canvasSize), xRadius: 10, yRadius: 10)
                : NSBezierPath(rect: NSRect(origin: .zero, size: canvasSize))
            panel.addClip()

            windowFill.setFill()
            NSRect(origin: .zero, size: canvasSize).fill()

            let image = NSImage()
            image.addRepresentation(captured)
            image.draw(in: NSRect(origin: .zero, size: canvasSize))

            if style == .window {
                // 离屏窗口不是主窗口，红绿灯被画成灰色：先擦掉，再按标准位置叠上彩色圆点
                windowFill.setFill()
                NSRect(x: 6, y: canvasSize.height - 27, width: 64, height: 26).fill()
                drawTrafficLights(height: canvasSize.height)
                let line = NSBezierPath()
                line.move(to: NSPoint(x: 0, y: canvasSize.height - 28))
                line.line(to: NSPoint(x: canvasSize.width, y: canvasSize.height - 28))
                line.lineWidth = 1
                NSColor.black.withAlphaComponent(0.08).setStroke()
                line.stroke()
            }
            if style == .sheet {
                NSColor.black.withAlphaComponent(0.14).setStroke()
                panel.lineWidth = 1
                panel.stroke()
            }
            NSGraphicsContext.restoreGraphicsState()
            save(canvas, name)
        }
    }

    private static func drawTrafficLights(height: CGFloat) {
        let colors: [NSColor] = [
            NSColor(red: 1, green: 0.42, blue: 0.38, alpha: 1),
            NSColor(red: 1, green: 0.74, blue: 0.18, alpha: 1),
            NSColor(red: 0.20, green: 0.78, blue: 0.35, alpha: 1),
        ]
        for (index, color) in colors.enumerated() {
            let rect = NSRect(x: 19 + CGFloat(index) * 20 - 6, y: height - 15.5 - 6, width: 12, height: 12)
            let path = NSBezierPath(ovalIn: rect)
            color.setFill()
            path.fill()
            path.lineWidth = 0.5
            NSColor.black.withAlphaComponent(0.14).setStroke()
            path.stroke()
        }
    }

    private static func makeRep(_ size: NSSize) -> NSBitmapImageRep? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                         pixelsWide: Int(size.width * scale),
                                         pixelsHigh: Int(size.height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        return rep
    }

    private static func save(_ rep: NSBitmapImageRep, _ name: String) {
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        let url = outputDir.appendingPathComponent("\(name).png")
        do {
            try png.write(to: url)
            print("rendered \(name) \(rep.pixelsWide)x\(rep.pixelsHigh)")
        } catch {
            fputs("write failed \(name): \(error)\n", stderr)
        }
    }
}
