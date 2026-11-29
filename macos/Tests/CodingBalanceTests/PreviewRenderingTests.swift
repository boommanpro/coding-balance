import AppKit
import SwiftUI
import XCTest
@testable import CodingBalance

/// 把真实界面用假数据离屏渲染成 PNG，供人工检查。
///
/// 默认跳过；设置环境变量 `CB_RENDER_PREVIEWS=<输出目录>` 后才执行。
/// 全程不读磁盘上的真实账户、不联网：网关指向本机的模拟上游，凭据放在内存里。
@MainActor
final class PreviewRenderingTests: XCTestCase {
    private enum Style { case popover, window, sheet }

    /// 与真实窗口底色一致（现有截图采样约 #F0F0F0）
    private let windowFill = NSColor(white: 0.941, alpha: 1)
    private let scale: CGFloat = 2

    func testRenderPreviews() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let output = environment["CB_RENDER_PREVIEWS"], !output.isEmpty else {
            throw XCTSkip("设置 CB_RENDER_PREVIEWS=<输出目录> 后才渲染界面预览")
        }
        let outputDir = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        // 测试进程里没有现成的 NSApplication，先建一个；不显示 Dock 图标
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        application.appearance = NSAppearance(named: .aqua)

        // 场景：四个方舟账户 + 一个 Venice 账户。小号额度最多所以会被优先选中，但它的上游报 500
        let upstream = MockUpstream()
        try await upstream.start()
        defer { upstream.stop() }

        let main = makeArkAccount("主号", inferenceKey: "key-a")
        let spare = makeArkAccount("备用号", inferenceKey: "key-b")
        let small = makeArkAccount("小号", inferenceKey: "key-c")
        let monitorOnly = makeArkAccount("工作号", inferenceKey: nil)
        var venice = makeVeniceAccount("主账户", apiKey: "venice-key", routing: true)
        venice.billingDay = 1
        let accounts = [main, spare, small, monitorOnly, venice]
        let balances: [UUID: BalanceSnapshot] = [
            main.id: arkBalance(fiveHourRemaining: 72, resetIn: 92 * 60, weekly: 55, monthly: 64),
            spare.id: arkBalance(fiveHourRemaining: 90, resetIn: 3 * 3600, weekly: 90, monthly: 88),
            small.id: arkBalance(fiveHourRemaining: 100, resetIn: 40 * 60, weekly: 100, monthly: 100),
            monitorOnly.id: arkBalance(fiveHourRemaining: 97, resetIn: 50 * 60, weekly: 88, monthly: 91),
            venice.id: veniceBalance(77.51),
        ]

        let context = TestContext()
        context.accounts = accounts
        context.balances = balances
        context.inferenceEndpoints = upstream.endpoints

        let suite = "coding-balance.tests.preview.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        var settings = GatewaySettings()
        settings.port = 24_000 + Int.random(in: 0...4_000)
        settings.strategy = .quota
        settings.save(to: defaults)
        defer { defaults.removePersistentDomain(forName: suite) }

        // 工作台静态页用仓库里打包的那一份
        let webRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        let store = GatewayStore(context: context, secrets: InMemorySecretStore(), defaults: defaults,
                                 directory: temporaryDirectory(), webRoot: webRoot, log: { _ in })
        defer { store.stop(status: nil) }
        let claudeCode = try store.createClientKey(named: "Claude Code")
        let zcode = try store.createClientKey(named: "ZCode")
        let script = try store.createClientKey(named: "脚本")
        _ = try store.createClientKey(named: "旧笔记本")
        // 最后一把停用，用来展示停用态
        if let old = store.clientKeys.first(where: { $0.name == "旧笔记本" }) {
            store.setClientKeyEnabled(old.id, false)
        }

        let appState = AppState(previewAccounts: accounts, balances: balances, gateway: store)
        store.setEnabled(true)
        let listening = await waitUntil { store.isListening }
        XCTAssertTrue(listening, store.statusMessage ?? "")

        // 制造几条真实的请求记录
        upstream.reply(.sse(events: PreviewStreams.anthropic, intervalMs: 10), forSecret: "key-a")
        upstream.reply(.sse(events: PreviewStreams.anthropic, intervalMs: 10), forSecret: "key-b")
        upstream.reply(.json(status: 503, body: #"{"error":{"type":"server_error","message":"upstream busy"}}"#), forSecret: "key-c")
        upstream.reply(.json(status: 200, body: #"{"choices":[{"message":{"role":"assistant","content":"ok"}}],"usage":{"prompt_tokens":1204,"completion_tokens":356}}"#), forSecret: "venice-key")

        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        func post(_ path: String, body: String, token: String) async {
            var request = URLRequest(url: URL(string: store.baseURL + path)!)
            request.httpMethod = "POST"
            request.httpBody = Data(body.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            _ = try? await client.data(for: request)
        }
        let claudeA = #"{"model":"kimi-k2.6","max_tokens":64,"stream":true,"system":"You are Claude Code","metadata":{"user_id":"user_1_account_1_session_AAAA"},"messages":[{"role":"user","content":"帮我把这个函数改成异步的"}]}"#
        let claudeB = claudeA.replacingOccurrences(of: "session_AAAA", with: "session_BBBB")
            .replacingOccurrences(of: "帮我把这个函数改成异步的", with: "跑一下测试")
        let zcodeChat = #"{"model":"doubao-seed-2.0-pro","stream":true,"messages":[{"role":"system","content":"You are a coding assistant"},{"role":"user","content":"解释这段代码"}]}"#
        await post("/v1/messages", body: claudeA, token: claudeCode)
        await post("/v1/messages", body: claudeA, token: claudeCode)
        await post("/v1/messages", body: claudeB, token: claudeCode)
        await post("/v1/chat/completions", body: zcodeChat, token: zcode)
        await post("/v1/chat/completions", body: #"{"model":"venice/deepseek-v4-pro","messages":[{"role":"user","content":"summarize"}]}"#, token: script)
        await post("/v1/messages", body: claudeA, token: claudeCode)

        // 生图：目录与生图接口都指向模拟上游，走统一的生图入口
        context.imageEndpoints = [.venice: upstream.baseURL]
        upstream.reply(.json(status: 200, body: ImageFixtures.veniceCatalog), forSecret: "venice-key", method: "GET", path: "/models")
        upstream.reply(.json(status: 200, body: ImageFixtures.veniceGenerate()), forSecret: "venice-key", method: "POST", path: "/image/generate")
        await post("/v1/images/generations", body: #"{"prompt":"赛博朋克风格的夜景街道","aspect_ratio":"16:9","resolution":"2K"}"#, token: claudeCode)
        await post("/v1/images/generations", body: #"{"prompt":"极简风格的产品海报","model":"venice/flux-2-pro"}"#, token: zcode)
        let recorded = await waitUntil { store.requests.count >= 8 }
        XCTAssertTrue(recorded, "请求记录数量：\(store.requests.count)")

        // 网关页与请求页需要几处界面状态
        store.update { $0.autoFallback = true }

        // 1. 弹窗
        try await render("01-popover-gateway", size: NSSize(width: 400, height: 560), style: .popover, to: outputDir) {
            MenuBarView(initialTab: .gateway).environmentObject(appState).environmentObject(store)
        }
        try await render("02-popover-balance", size: NSSize(width: 400, height: 560), style: .popover, to: outputDir) {
            MenuBarView(initialTab: .balance).environmentObject(appState).environmentObject(store)
        }

        // 2. 管理窗口四个页签
        for (name, tab) in [("03-manage-accounts", ManagementView.Tab.accounts), ("04-manage-gateway", .gateway),
                            ("05-manage-access", .access), ("06-manage-requests", .requests)] {
            appState.managementTab = tab
            try await render(name, size: NSSize(width: 760, height: 720), style: .window, title: "Coding Balance", to: outputDir) {
                ManagementView().environmentObject(appState).environmentObject(store)
            }
        }

        // 2b. 「接入」页的生图配置片段
        for (name, tool) in [("05b-manage-access-mcp", GatewaySnippetTool.imageMCP), ("05c-manage-access-studio", .webStudio)] {
            try await render(name, size: NSSize(width: 760, height: 720), style: .window, title: "Coding Balance", to: outputDir) {
                AccessPane(initialTool: tool).environmentObject(store).padding(20)
            }
        }

        // 3. 表单
        try await render("07-account-editor", size: nil, style: .sheet, to: outputDir) {
            AccountEditorView(account: nil) { _, _ in }.environmentObject(appState)
        }
        // Venice 的编辑表单多一个账单日选择器；传入已有账户，顺带展示已选账单日的周期预览
        try await render("07b-account-editor-venice", size: nil, style: .sheet, to: outputDir) {
            AccountEditorView(account: venice) { _, _ in }.environmentObject(appState)
        }
        try await render("08-new-client-key", size: nil, style: .sheet, to: outputDir) {
            NewClientKeySheet().environmentObject(store)
        }
    }

    // MARK: 离屏渲染

    private func render<V: View>(_ name: String, size: NSSize?, style: Style, title: String = "",
                                 to outputDir: URL, @ViewBuilder content: () -> V) async throws {
        let hosting = NSHostingController(rootView: content())
        // 尺寸由本函数显式设定；只有表单按内容理想尺寸
        if size != nil { hosting.sizingOptions = [] }
        let window = NSWindow(contentViewController: hosting)
        window.title = title
        window.hasShadow = false
        switch style {
        case .popover:
            window.styleMask = [.borderless]
            window.isOpaque = false
            window.backgroundColor = .clear
        case .sheet:
            window.styleMask = [.borderless]
            window.titleVisibility = .hidden
            window.backgroundColor = windowFill
        case .window:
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
        try await Task.sleep(nanoseconds: 900_000_000)
        if size == nil {
            let fit = hosting.view.fittingSize
            if abs(fit.height - window.contentLayoutRect.height) > 1 {
                window.setContentSize(fit)
                hosting.view.layoutSubtreeIfNeeded()
                try await Task.sleep(nanoseconds: 400_000_000)
            }
        }

        let target = style == .popover ? hosting.view : (hosting.view.superview ?? hosting.view)
        target.layoutSubtreeIfNeeded()
        target.displayIfNeeded()
        let bounds = target.bounds
        guard let captured = makeBitmap(bounds.size) else {
            window.orderOut(nil)
            return XCTFail("无法创建位图：\(name)")
        }
        target.cacheDisplay(in: bounds, to: captured)
        window.orderOut(nil)

        let image: NSBitmapImageRep
        switch style {
        case .popover:
            // 弹窗内容背景透明，合成到圆角浅灰底上
            let margin: CGFloat = 28
            let canvasSize = NSSize(width: bounds.width + margin * 2, height: bounds.height + margin * 2)
            guard let canvas = makeBitmap(canvasSize), let ctx = NSGraphicsContext(bitmapImageRep: canvas) else {
                return XCTFail("无法创建画布：\(name)")
            }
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
            let content = NSImage()
            content.addRepresentation(captured)
            content.draw(in: rect)
            NSGraphicsContext.restoreGraphicsState()
            image = canvas
        case .sheet, .window:
            // 窗口底色由窗口服务器绘制、不在视图捕获范围内，这里补画
            guard let canvas = makeBitmap(bounds.size), let ctx = NSGraphicsContext(bitmapImageRep: canvas) else {
                return XCTFail("无法创建画布：\(name)")
            }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            let panel = style == .sheet
                ? NSBezierPath(roundedRect: NSRect(origin: .zero, size: bounds.size), xRadius: 10, yRadius: 10)
                : NSBezierPath(rect: NSRect(origin: .zero, size: bounds.size))
            panel.addClip()
            windowFill.setFill()
            NSRect(origin: .zero, size: bounds.size).fill()
            let content = NSImage()
            content.addRepresentation(captured)
            content.draw(in: NSRect(origin: .zero, size: bounds.size))
            if style == .window {
                // 离屏窗口不是主窗口，红绿灯是灰色的：擦掉后叠上彩色圆点
                windowFill.setFill()
                NSRect(x: 6, y: bounds.height - 27, width: 64, height: 26).fill()
                let colors: [NSColor] = [
                    NSColor(red: 1, green: 0.42, blue: 0.38, alpha: 1),
                    NSColor(red: 1, green: 0.74, blue: 0.18, alpha: 1),
                    NSColor(red: 0.20, green: 0.78, blue: 0.35, alpha: 1),
                ]
                for (index, color) in colors.enumerated() {
                    let dot = NSBezierPath(ovalIn: NSRect(x: 19 + CGFloat(index) * 20 - 6, y: bounds.height - 15.5 - 6,
                                                          width: 12, height: 12))
                    color.setFill()
                    dot.fill()
                    dot.lineWidth = 0.5
                    NSColor.black.withAlphaComponent(0.14).setStroke()
                    dot.stroke()
                }
            }
            NSGraphicsContext.restoreGraphicsState()
            image = canvas
        }

        guard let png = image.representation(using: .png, properties: [:]) else { return XCTFail("PNG 编码失败：\(name)") }
        try png.write(to: outputDir.appendingPathComponent("\(name).png"))
    }

    private func makeBitmap(_ size: NSSize) -> NSBitmapImageRep? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                         pixelsWide: Int(size.width * scale),
                                         pixelsHigh: Int(size.height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        return rep
    }
}

private enum PreviewStreams {
    static let anthropic = [
        "event: message_start\n",
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"usage\":{\"input_tokens\":340,\"cache_read_input_tokens\":11000,\"cache_creation_input_tokens\":0,\"output_tokens\":1}}}\n\n",
        "event: content_block_delta\n",
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"好的\"}}\n\n",
        "event: message_delta\n",
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":842}}\n\n",
        "event: message_stop\n",
        "data: {\"type\":\"message_stop\"}\n\n",
    ]
}
