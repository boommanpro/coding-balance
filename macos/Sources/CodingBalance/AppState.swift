import AppKit
import Combine
import Foundation
import ServiceManagement
import SwiftUI

/// 全局应用状态：多账户 + 当前使用账户 + 余额缓存 + 定时刷新
/// 使用 AppKit NSStatusItem 渲染菜单栏（比 SwiftUI MenuBarExtra 稳定，任何 macOS 版本都可靠刷新）
@MainActor
final class AppState: NSObject, ObservableObject {

    @Published var accounts: [Account] = []
    @Published var balances: [UUID: BalanceSnapshot] = [:]
    @Published var errors: [UUID: String] = [:]
    /// 模型限流信息（QPS≈RPM/60）与价格缓存
    @Published var modelInfos: [UUID: [ModelInfo]] = [:]
    @Published var modelErrors: [UUID: String] = [:]
    @Published var isRefreshing = false
    @Published var lastRefresh: Date?
    /// 当前使用账户（决定菜单栏展示哪个账户的额度）
    @Published var activeAccountID: UUID?
    /// 是否已启用开机自启动（SMAppService.mainApp，macOS 13+）
    @Published private(set) var launchAtLoginEnabled = false
    /// 管理窗口当前显示的页签
    @Published var managementTab: ManagementView.Tab = .accounts
    /// 有凭据没能存入钥匙串时的说明（账户页提示用）
    @Published private(set) var secretStorageError: String?
    /// 网关：本地 AI 网关的状态与控制。需要 self 提供账户与额度，所以在 init 里创建
    private(set) var gateway: GatewayStore!
    /// 用命令行参数运行时的运维命令（见 HeadlessCommand）
    private static let headlessCommand = HeadlessCommand.parse(CommandLine.arguments)
    /// 是否写日志文件。界面预览与测试用不到真实数据，也不该往用户的日志里写
    private let writesLog: Bool

    private var refreshTimer: Timer?
    /// 每账户上次发起刷新的时间（按平台间隔节流的依据；手动刷新同样会更新）
    private var lastRefreshedAt: [UUID: Date] = [:]
    private let activeKey = "codingbalance.activeAccountID"

    /// 各平台定时刷新间隔：默认见 ProviderKind.defaultRefreshInterval（方舟 60s、Venice 20min），
    /// 可用 UserDefaults 键 `codingbalance.refreshInterval.<rawValue>` 覆盖；非法值（<30s）回落默认
    static func refreshInterval(for kind: ProviderKind) -> TimeInterval {
        let configured = UserDefaults.standard.double(forKey: "codingbalance.refreshInterval.\(kind.rawValue)")
        return configured >= 30 ? configured : kind.defaultRefreshInterval
    }

    // MARK: 菜单栏状态项（NSStatusItem）

    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var cancellables = Set<AnyCancellable>()

    override init() {
        writesLog = true
        super.init()
        accounts = AccountStore.shared.load()
        gateway = GatewayStore(context: self, log: { [weak self] message in self?.log(message) })
        // 命令行模式：只做一件运维操作，然后直接退出
        if let command = Self.headlessCommand {
            runHeadless(command)
        }
        log("App 启动，加载账户数=\(accounts.count)，带凭据=\(accounts.filter { $0.inferenceSecret != nil }.count)，"
            + "钥匙串=\(AccountStore.shared.keychainLoadStatus ?? "读取正常")")
        restoreActiveAccount()
        refreshLaunchAtLoginStatus()
        setupStatusItem()
        startAutoRefresh()
        gateway.applicationDidLaunch()
        refreshAll()
        // 调试/截图：环境变量 CB_SHOW_POPOVER=1 / CB_SHOW_SETTINGS=1 时自动打开对应窗口
        let env = ProcessInfo.processInfo.environment
        if env["CB_SHOW_POPOVER"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.togglePopover() }
        }
        if env["CB_SHOW_SETTINGS"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.openSettings() }
        }
        // 调试/截图：CB_RENDER_PREVIEW=<png路径> 把弹窗内容离屏渲染为 PNG（配合 CB_SHOW_TAB 选页）
        if let path = env["CB_RENDER_PREVIEW"], !path.isEmpty {
            let tab: MenuBarView.MenuTab = env["CB_SHOW_TAB"] == "gateway" ? .gateway : (env["CB_SHOW_TAB"] == "models" ? .models : .balance)
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                self?.renderPopoverPreview(path: path, tab: tab)
            }
        }
        // 调试：CB_FRAME_WATCH=1 后台持续监视弹窗位置变化（用于复现/定位弹窗漂移）
        if env["CB_FRAME_WATCH"] == "1" {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                var last = ""
                let deadline = Date().addingTimeInterval(120)
                while Date() < deadline {
                    if let s = self?.popoverFrameString(), s != last {
                        last = s
                        self?.log("[探针]位置变化 \(s)")
                    }
                    Thread.sleep(forTimeInterval: 0.2)
                }
            }
        }
    }

    /// 界面预览与测试用：不读磁盘、不建菜单栏项、不刷新，直接使用给定的数据
    init(previewAccounts: [Account], balances: [UUID: BalanceSnapshot],
         models: [UUID: [ModelInfo]] = [:], gateway: GatewayStore) {
        writesLog = false
        super.init()
        accounts = previewAccounts
        self.balances = balances
        modelInfos = models
        activeAccountID = previewAccounts.first { !$0.isDisabled }?.id
        lastRefresh = Date()
        self.gateway = gateway
    }

    /// 调试：当前弹窗的屏幕坐标描述
    private func popoverFrameString() -> String? {
        guard let window = popover?.contentViewController?.view.window else { return nil }
        let f = window.frame
        return "弹窗[x=\(Int(f.minX)) y=\(Int(f.minY)) w=\(Int(f.width)) h=\(Int(f.height))]"
    }

    deinit {
        refreshTimer?.invalidate()
    }

    private func setupStatusItem() {
        // 定宽：方舟「圆环+百分比」与 Venice「$余额」内容宽度不同，
        // 变宽会让弹窗锚点左右移动（面板漂移），固定宽度保证锚点恒定。
        // 注意：直接以定宽创建(withLength:)会让弹窗锚点解析异常（漂到屏幕左侧），
        // 先按变宽创建再设 length 可规避
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.length = 80
        statusItem = item
        if let button = item.button {
            button.target = self
            button.action = #selector(buttonClicked(_:))
            // 左键弹详情，右键弹菜单
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        updateStatusItem()

        // 状态变化时同步刷新菜单栏标题
        $balances
            .combineLatest($activeAccountID, $isRefreshing, $accounts)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.updateStatusItem() }
            }
            .store(in: &cancellables)
        // 网关状态变化时同步悬停提示
        gateway.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateStatusItem() }
            .store(in: &cancellables)
        // 第一次开启网关时自动生成了默认 Key：直接打开「接入」页让用户复制
        gateway.$pendingDefaultKeyName
            .receive(on: RunLoop.main)
            .sink { [weak self] name in
                guard let self, name != nil else { return }
                self.gateway.acknowledgeDefaultKey()
                self.openManagement(.access)
            }
            .store(in: &cancellables)
    }

    /// 命令行模式。执行完直接退出进程
    private func runHeadless(_ command: HeadlessCommand) -> Never {
        switch command {
        case .issueClientKey(let name):
            do {
                print(try gateway.createClientKey(named: name))
                exit(0)
            } catch {
                let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                fputs("无法创建客户端 Key：\(reason)\n", stderr)
                exit(1)
            }
        case .registerLoginItem:
            if let error = setLaunchAtLogin(true) {
                fputs("无法设置开机自启动：\(error)\n", stderr)
                exit(1)
            }
            let status = SMAppService.mainApp.status
            print("开机自启动：\(HeadlessCommand.describe(status))")
            log("命令行注册开机自启动 状态=\(status.rawValue)")
            exit(0)
        }
    }

    /// 菜单栏按钮：窗口型账户显示圆形「近5小时剩余」指示环 + 百分比；
    /// 余额型账户（Venice）显示 Logo + 余额金额
    private func updateStatusItem() {
        guard let button = statusItem?.button else { return }
        button.imagePosition = .imageLeading
        if let active = activeAccount, let snap = balances[active.id] {
            if let fiveHour = snap.fiveHour {
                let remaining = fiveHour.remainingPercent
                button.image = makeRingImage(remainingPercent: remaining)
                button.title = "\(Int(remaining.rounded()))%"
                button.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
                button.toolTip = "\(active.shortLabel) · 近5小时剩余 \(Int(remaining.rounded()))% · 左键详情 右键菜单" + (gatewayToolTip ?? "")
            } else if let primary = snap.primaryCredit, let summary = snap.creditSummary {
                button.image = makeLogoImage(size: 18)
                button.title = summary
                button.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
                let what = primary.label.hasPrefix("附赠") ? "附赠额度" : "余额"
                var tip = "\(active.shortLabel) · \(what) \(formatUSD(primary.amount))\(snap.canConsume == false ? " · 不可消费" : "")"
                // 设置了账单日的账户附上距刷新天数
                if let cycle = active.billingCycle { tip += " · \(cycle.daysRemaining) 天后刷新" }
                button.toolTip = tip + " · 左键详情 右键菜单" + (gatewayToolTip ?? "")
            } else {
                button.image = makeLogoImage(size: 18)
                button.title = "—"
                button.toolTip = "\(active.shortLabel) · 暂无额度数据"
            }
        } else if hasConfiguredAccounts {
            button.image = makeLogoImage(size: 18)
            button.title = "…"
            button.toolTip = "Coding Balance · 数据加载中"
        } else {
            button.image = makeLogoImage(size: 18)
            button.title = ""
            button.toolTip = (accounts.isEmpty ? "Coding Balance · 点击配置账户" : "Coding Balance · 账户均已禁用") + (gatewayToolTip ?? "")
        }
    }

    /// 网关运行时追加到悬停提示末尾
    private var gatewayToolTip: String? {
        gateway.isListening ? " · 网关运行中 · 今日 \(gateway.today.requests) 次" : nil
    }

    /// 品牌 Logo 小图（黑白单色模板：括号等式，与新品牌标志一致）。
    /// isTemplate = true，系统按菜单栏深浅色自动反色。
    private func makeLogoImage(size: CGFloat = 18) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size))
        image.isTemplate = true
        image.lockFocus()
        defer { image.unlockFocus() }

        // 与 symbol-small.svg 同比例：256 画布、括号描边 28、等号两画 56x26(圆角13)。
        // 符号视觉边界 156x172，按 size/210 缩放居中（≈0.74x0.82 视宽高，菜单栏大小合适）
        let s = size / 210.0
        func pt(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
            NSPoint(x: size / 2 + (x - 128) * s, y: size / 2 + (y - 128) * s)
        }

        func brace(_ mirrored: Bool) -> NSBezierPath {
            func x(_ v: CGFloat) -> CGFloat { mirrored ? 256 - v : v }
            let p = NSBezierPath()
            p.move(to: pt(x(100), 56))
            p.curve(to: pt(x(77), 76), controlPoint1: pt(x(83), 56), controlPoint2: pt(x(77), 63))
            p.line(to: pt(x(77), 114))
            p.curve(to: pt(x(64), 128), controlPoint1: pt(x(77), 122), controlPoint2: pt(x(72), 127))
            p.curve(to: pt(x(77), 142), controlPoint1: pt(x(72), 129), controlPoint2: pt(x(77), 134))
            p.line(to: pt(x(77), 180))
            p.curve(to: pt(x(100), 200), controlPoint1: pt(x(77), 193), controlPoint2: pt(x(83), 200))
            p.lineCapStyle = .round
            p.lineJoinStyle = .round
            return p
        }

        NSColor.black.setStroke()
        for mirrored in [false, true] {
            let path = brace(mirrored)
            path.lineWidth = 28 * s
            path.stroke()
        }

        NSColor.black.setFill()
        for yTop in [91.0, 139.0] {
            let origin = pt(100, yTop)
            let bar = NSBezierPath(roundedRect: NSRect(x: origin.x, y: origin.y,
                                                       width: 56 * s, height: 26 * s),
                                   xRadius: 13 * s, yRadius: 13 * s)
            bar.fill()
        }
        return image
    }

    /// 生成圆形剩余指示图（5h 剩余百分比），12 点方向顺时针
    private func makeRingImage(remainingPercent: Double, size: CGFloat = 20, lineWidth: CGFloat = 2.8) -> NSImage {
        let fraction = max(0, min(1, remainingPercent / 100))
        let image = NSImage(size: NSSize(width: size, height: size))
        image.isTemplate = false
        image.lockFocus()
        defer { image.unlockFocus() }
        let center = NSPoint(x: size / 2, y: size / 2)
        let radius = (size - lineWidth) / 2
        let rect = NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        NSColor.systemGray.withAlphaComponent(0.35).setStroke()
        let track = NSBezierPath(ovalIn: rect)
        track.lineWidth = lineWidth
        track.stroke()
        if fraction > 0 {
            let arc = NSBezierPath()
            arc.appendArc(withCenter: center, radius: radius,
                          startAngle: -90, endAngle: -90 + 360 * fraction, clockwise: false)
            ringColor(remainingPercent).setStroke()
            arc.lineWidth = lineWidth
            arc.lineCapStyle = .round
            arc.stroke()
        }
        return image
    }

    private func ringColor(_ remaining: Double) -> NSColor {
        switch remaining {
        case ..<20: return .systemRed
        case ..<50: return .systemOrange
        default: return .systemGreen
        }
    }

    @objc private func buttonClicked(_ sender: Any?) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showContextMenu()
        } else {
            togglePopover()
        }
    }

    /// 右键菜单：刷新 / 管理账户 / 退出
    private func showContextMenu() {
        guard let button = statusItem?.button else { return }
        let menu = NSMenu()
        let refresh = NSMenuItem(title: "刷新", action: #selector(menuRefresh), keyEquivalent: "r")
        refresh.target = self
        menu.addItem(refresh)
        menu.addItem(.separator())
        if gateway.isListening {
            let copyAddress = NSMenuItem(title: "复制接入地址", action: #selector(menuCopyGatewayAddress), keyEquivalent: "")
            copyAddress.target = self
            menu.addItem(copyAddress)
            let studio = NSMenuItem(title: "生图工作台…", action: #selector(menuImageStudio), keyEquivalent: "")
            studio.target = self
            menu.addItem(studio)
        }
        let toggleGateway = NSMenuItem(title: gateway.settings.enabled ? "关闭网关" : "开启网关",
                                       action: #selector(menuToggleGateway), keyEquivalent: "g")
        toggleGateway.target = self
        menu.addItem(toggleGateway)
        for (title, action) in [("网关设置…", #selector(menuGatewaySettings)), ("请求日志…", #selector(menuRequests))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let manage = NSMenuItem(title: "管理账户…", action: #selector(menuManage), keyEquivalent: ",")
        manage.target = self
        menu.addItem(manage)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 Coding Balance", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
        statusItem?.menu = menu
        button.performClick(nil)
        statusItem?.menu = nil
    }

    @objc private func menuRefresh() { refreshAll() }
    @objc private func menuManage() { openSettings() }
    @objc private func menuToggleGateway() { gateway.setEnabled(!gateway.settings.enabled) }
    @objc private func menuGatewaySettings() { openManagement(.gateway) }
    @objc private func menuRequests() { openManagement(.requests) }
    @objc private func menuImageStudio() {
        guard gateway.isListening, let url = URL(string: gateway.baseURL + "/") else { return }
        NSWorkspace.shared.open(url)
    }
    @objc private func menuCopyGatewayAddress() { copyToPasteboard(gateway.openAIBaseURL) }

    /// 调试用：把弹窗内容离屏渲染为 PNG（无需屏幕录制权限，供自动化视觉验证）
    private func renderPopoverPreview(path: String, tab: MenuBarView.MenuTab) {
        let hosting = NSHostingController(
            rootView: MenuBarView(initialTab: tab).environmentObject(self).environmentObject(gateway))
        let view = hosting.view
        view.setFrameSize(NSSize(width: 420, height: 560))
        // 大列表（模型页）需要额外的布局周期才能完成排版
        view.layoutSubtreeIfNeeded()
        view.needsLayout = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            view.layoutSubtreeIfNeeded()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            let captured = NSImage()
            captured.addRepresentation(rep)
            // 离屏视图背景透明，PNG 中透明区呈黑色：合成到白底便于查看
            let canvas = NSImage(size: view.bounds.size)
            canvas.lockFocus()
            NSColor.white.setFill()
            view.bounds.fill()
            captured.draw(in: view.bounds)
            canvas.unlockFocus()
            guard let tiff = canvas.tiffRepresentation,
                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
                self.log("预览渲染失败 \(path)")
                return
            }
            try? png.write(to: URL(fileURLWithPath: path))
            self.log("预览已渲染 \(path)")
        }
    }

    @objc private func togglePopover() {
        guard let button = statusItem?.button else { return }
        if popover?.isShown == true {
            popover?.performClose(nil)
            return
        }
        if popover == nil {
            let pop = NSPopover()
            // 调试/截图：CB_KEEP_POPOVER=1 时保持弹窗常驻
            pop.behavior = ProcessInfo.processInfo.environment["CB_KEEP_POPOVER"] == "1" ? .applicationDefined : .transient
            // 调试/截图：CB_SHOW_TAB=models 时直接打开「模型」页
            let showTab = ProcessInfo.processInfo.environment["CB_SHOW_TAB"]
            let initialTab: MenuBarView.MenuTab =
                showTab == "models" ? .models : (showTab == "gateway" ? .gateway : .balance)
            // 固定内容尺寸：SwiftUI 内容尺寸随账户/加载态变化会让弹窗反复重锚定，出现位置漂移
            let hosting = NSHostingController(
                rootView: MenuBarView(initialTab: initialTab)
                    .environmentObject(self)
                    .environmentObject(gateway))
            hosting.sizingOptions = .preferredContentSize
            hosting.preferredContentSize = NSSize(width: 400, height: 560)
            pop.contentViewController = hosting
            pop.contentSize = NSSize(width: 400, height: 560)
            popover = pop
        }
        popover?.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover?.contentViewController?.view.window?.makeKey()
        log("弹窗打开 账户=\(accounts.count) 快照=\(balances.count) 菜单栏=「\(menuBarText)」")
    }

    // MARK: 管理窗口

    private var managementWindow: NSWindow?

    /// 打开管理窗口并切到指定页签（账户 / 网关 / 接入 / 请求）
    func openManagement(_ tab: ManagementView.Tab = .accounts) {
        managementTab = tab
        if managementWindow == nil {
            let hosting = NSHostingController(
                rootView: ManagementView().environmentObject(self).environmentObject(gateway))
            // 窗口尺寸由下面显式设定；不让 SwiftUI 按内容理想尺寸反向拉动窗口
            hosting.sizingOptions = []
            let win = NSWindow(contentViewController: hosting)
            win.title = "Coding Balance"
            win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            win.setContentSize(NSSize(width: 760, height: 720))
            win.minSize = NSSize(width: 680, height: 520)
            // 关闭后保留窗口对象，下次打开直接复用
            win.isReleasedWhenClosed = false
            managementWindow = win
            win.center()
        }
        managementWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 打开管理窗口的「账户」页
    func openSettings() {
        openManagement(.accounts)
    }

    func quit() {
        NSApp.terminate(nil)
    }

    // MARK: 当前使用账户

    /// 未禁用的账户：参与定时刷新与「当前使用账户」切换；已禁用的仅保留配置
    var enabledAccounts: [Account] { accounts.filter { !$0.isDisabled } }

    var activeAccount: Account? {
        guard let id = activeAccountID else { return nil }
        return enabledAccounts.first { $0.id == id }
    }

    private func restoreActiveAccount() {
        if let raw = UserDefaults.standard.string(forKey: activeKey),
           let id = UUID(uuidString: raw) {
            activeAccountID = id
        }
        ensureActiveAccount()
    }

    /// 「当前使用账户」不可用时（为空 / 已删除 / 已禁用）回落到第一个未禁用账户并持久化
    private func ensureActiveAccount() {
        if let id = activeAccountID, enabledAccounts.contains(where: { $0.id == id }) { return }
        activeAccountID = enabledAccounts.first?.id
        UserDefaults.standard.set(activeAccountID?.uuidString ?? "", forKey: activeKey)
    }

    func setActiveAccount(_ account: Account) {
        guard !account.isDisabled else { return }
        activeAccountID = account.id
        UserDefaults.standard.set(account.id.uuidString, forKey: activeKey)
        Task { await refresh(account: account) }   // 切过去立刻刷新一次
    }

    // MARK: 菜单栏展示

    /// 未配置时返回空串（仅显示图标）；
    /// 窗口型账户显示「当前使用账户」的 5h / 周 / 月 剩余百分比（纯数字，简短防被菜单栏挤出）；
    /// 余额型账户（Venice）显示余额金额
    var menuBarText: String {
        guard let active = activeAccount else { return "" }
        guard let snap = balances[active.id] else { return "…" }
        var parts: [String] = []
        if snap.plan == .credit {
            if let summary = snap.creditSummary { parts.append(summary) }
        } else {
            if let f = snap.fiveHour { parts.append("5h \(Int(f.remainingPercent.rounded()))%") }
            if let w = snap.weekly { parts.append("周 \(Int(w.remainingPercent.rounded()))%") }
            if let m = snap.monthly { parts.append("月 \(Int(m.remainingPercent.rounded()))%") }
        }
        guard !parts.isEmpty else { return "—" }
        return parts.joined(separator: " ")
    }

    /// 是否有参与刷新的账户（全部禁用时视为未配置，菜单栏仅显示图标）
    var hasConfiguredAccounts: Bool { !enabledAccounts.isEmpty }

    // MARK: 刷新

    /// 定时调度：30s tick，逐账户检查是否到达其平台的刷新间隔（方舟默认 60s、Venice 默认 20min）；
    /// 已禁用的账户不参与
    func startAutoRefresh() {
        refreshTimer?.invalidate()
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshDueAccounts()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    /// 刷新已到期的账户（手动刷新不受此节流限制）
    private func refreshDueAccounts() {
        let enabled = enabledAccounts
        guard !enabled.isEmpty, !isRefreshing else { return }
        let now = Date()
        let due = enabled.filter { account in
            guard let last = lastRefreshedAt[account.id] else { return true }
            return now.timeIntervalSince(last) >= Self.refreshInterval(for: account.provider)
        }
        guard !due.isEmpty else { return }
        log("定时调度：\(due.count)/\(enabled.count) 个账户到期刷新")
        Task { await refreshAccounts(due) }
    }

    func refreshAll() {
        guard !enabledAccounts.isEmpty, !isRefreshing else { return }
        Task { await refreshAllAwait() }
    }

    /// 等待全部账户刷新完成（供下拉刷新等需要等待完成的场景）
    func refreshAllAwait() async {
        await refreshAccounts(enabledAccounts)
    }

    private func refreshAccounts(_ targets: [Account]) async {
        guard !targets.isEmpty, !isRefreshing else { return }
        isRefreshing = true
        await withTaskGroup(of: Void.self) { group in
            for account in targets {
                group.addTask {
                    await self.refresh(account: account)
                }
            }
        }
        isRefreshing = false
        lastRefresh = Date()
        log("刷新完成 账户=\(targets.count) 快照=\(balances.count) 菜单栏=「\(menuBarText)」")
    }

    /// 账户是否仍可刷新（未被删除且未禁用）
    private func isRefreshable(_ id: UUID) -> Bool {
        accounts.contains { $0.id == id && !$0.isDisabled }
    }

    func refresh(account: Account) async {
        guard isRefreshable(account.id) else { return }
        lastRefreshedAt[account.id] = Date()
        let provider = makeProvider(account.provider)
        do {
            let snapshot = try await provider.fetchBalance(account: account)
            // 请求期间账户可能被禁用/删除：丢弃结果，不再回填缓存
            guard isRefreshable(account.id) else { return }
            balances[account.id] = snapshot
            errors[account.id] = nil
            if snapshot.plan == .credit {
                log("刷新成功 \(account.shortLabel): plan=\(snapshot.plan.rawValue) "
                    + "余额=\(snapshot.creditSummary ?? "-") 可消费=\(snapshot.canConsume.map(String.init) ?? "-")")
            } else {
                log("刷新成功 \(account.shortLabel): plan=\(snapshot.plan.rawValue) "
                    + "5h=\(snapshot.fiveHour?.usedPercent ?? -1) 周=\(snapshot.weekly?.usedPercent ?? -1) "
                    + "月=\(snapshot.monthly?.usedPercent ?? -1)")
            }
        } catch {
            guard isRefreshable(account.id) else { return }
            balances[account.id] = nil
            errors[account.id] = (error as? ProviderError)?.errorDescription ?? error.localizedDescription
            log("刷新失败 \(account.shortLabel): \(errors[account.id] ?? error.localizedDescription)")
        }
        await refreshModels(account: account, provider: provider)
    }

    /// 拉取可用模型 + 限流（QPS）+ 价格（与余额刷新一起，60s 一次）
    func refreshModels(account: Account, provider: Provider? = nil) async {
        guard isRefreshable(account.id) else { return }
        let provider = provider ?? makeProvider(account.provider)
        do {
            let models = try await provider.fetchModels(account: account)
            modelInfos[account.id] = models
            modelErrors[account.id] = nil
            let sample = models.prefix(3).map {
                "\($0.name)(QPS≈\(formatCompact($0.qps ?? 0)), RPM=\(formatCompact($0.rpm ?? 0)), "
                    + "入=\($0.priceIn.map(formatPriceShort) ?? "-"), 出=\($0.priceOut.map(formatPriceShort) ?? "-"), 套餐=\($0.isCodingPlan))"
            }.joined(separator: ", ")
            log("模型刷新成功 \(account.shortLabel): \(models.count) 个 · \(sample)")
        } catch {
            modelInfos[account.id] = []
            modelErrors[account.id] = (error as? ProviderError)?.errorDescription ?? error.localizedDescription
            log("模型刷新失败 \(account.shortLabel): \(modelErrors[account.id] ?? error.localizedDescription)")
        }
    }

    // MARK: 开机自启动（SMAppService.mainApp）

    /// 同步当前开机自启动注册状态
    func refreshLaunchAtLoginStatus() {
        launchAtLoginEnabled = SMAppService.mainApp.status == .enabled
    }

    /// 设置开机自启动，失败时返回错误描述（如应用不在「应用程序」文件夹时注册会失败）
    @discardableResult
    func setLaunchAtLogin(_ enabled: Bool) -> String? {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshLaunchAtLoginStatus()
            log("开机自启动\(enabled ? "开启" : "关闭") 状态=\(SMAppService.mainApp.status.rawValue)")
            return nil
        } catch {
            refreshLaunchAtLoginStatus()
            log("开机自启动设置失败: \(error.localizedDescription)")
            return error.localizedDescription
        }
    }

    // MARK: 账户增删改

    func upsertAccount(_ account: Account, validateFirst: Bool = false) async throws {
        if validateFirst {
            _ = try await makeProvider(account.provider).validate(account: account)
        }
        if let idx = accounts.firstIndex(where: { $0.id == account.id }) {
            accounts[idx] = account
        } else {
            accounts.append(account)
        }
        persistAccounts()
        if account.isDisabled {
            // 保存为禁用态：清掉缓存，「当前使用账户」必要时回落
            purgeCache(for: account.id)
            ensureActiveAccount()
            return
        }
        if activeAccountID == nil {
            activeAccountID = account.id
        }
        await refresh(account: account)
    }

    /// 禁用/启用账户。禁用后保留凭据配置，但停止刷新并从「当前使用账户」切换中移除，
    /// 可随时恢复；作为删除的替代，适合临时下线某个账户
    func setDisabled(_ disabled: Bool, for account: Account) {
        guard let idx = accounts.firstIndex(where: { $0.id == account.id }),
              accounts[idx].isDisabled != disabled else { return }
        accounts[idx].disabled = disabled
        persistAccounts()
        // 当前使用账户不可用时（刚被禁用，或此前全部禁用）回落/恢复为第一个未禁用账户
        ensureActiveAccount()
        if disabled {
            purgeCache(for: account.id)
        } else {
            let enabled = accounts[idx]   // 先取值：Task 执行时下标可能已变化
            Task { await refresh(account: enabled) }
        }
        log("\(disabled ? "禁用" : "启用")账户 \(account.shortLabel)")
    }

    private func purgeCache(for id: UUID) {
        balances[id] = nil
        errors[id] = nil
        modelInfos[id] = nil
        modelErrors[id] = nil
        lastRefreshedAt[id] = nil
    }

    /// 保存账户，并同步「凭据未能存入钥匙串」的提示
    private func persistAccounts() {
        AccountStore.shared.save(accounts)
        secretStorageError = AccountStore.shared.secretStorageError
    }

    /// 打开或关闭某个账户的网关调度
    func setRouting(_ enabled: Bool, for account: Account) {
        guard let idx = accounts.firstIndex(where: { $0.id == account.id }),
              accounts[idx].inferenceSecret != nil else { return }
        accounts[idx].routingEnabled = enabled
        persistAccounts()
        log("\(enabled ? "开启" : "关闭")账户调度 \(account.shortLabel)")
    }

    /// 调整账户顺序（即网关调度优先级）
    func moveAccounts(from source: IndexSet, to destination: Int) {
        accounts.move(fromOffsets: source, toOffset: destination)
        persistAccounts()
    }

    func deleteAccount(_ account: Account) {
        accounts.removeAll { $0.id == account.id }
        purgeCache(for: account.id)
        ensureActiveAccount()
        AccountStore.shared.deleteSecrets(for: account.id)
        persistAccounts()
    }

    func logoutAll() {
        for account in accounts {
            AccountStore.shared.deleteSecrets(for: account.id)
        }
        accounts.removeAll()
        balances.removeAll()
        errors.removeAll()
        modelInfos.removeAll()
        modelErrors.removeAll()
        lastRefreshedAt.removeAll()
        activeAccountID = nil
        UserDefaults.standard.removeObject(forKey: activeKey)
        persistAccounts()
    }

    // MARK: 日志

    private static let logURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("CodingBalance", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("log.txt")
    }()

    func log(_ msg: String) {
        guard writesLog else { return }
        let line = "[\(Date())] \(msg)\n"
        if let handle = try? FileHandle(forWritingTo: Self.logURL) {
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            handle.write(line.data(using: .utf8) ?? Data())
        } else {
            try? line.data(using: .utf8)?.write(to: Self.logURL)
        }
    }
}

// MARK: - 网关上下文（提供账户、额度、模型列表与 Venice 代理）

extension AppState: GatewayContext {
    func balance(for accountID: UUID) -> BalanceSnapshot? {
        balances[accountID]
    }

    func modelNames(for accountID: UUID) -> Set<String> {
        Set((modelInfos[accountID] ?? []).map { $0.name.lowercased() })
    }

    func imageModelInfos(for accountID: UUID) -> [ModelInfo] {
        modelInfos[accountID] ?? []
    }

    func modelInfos(for accountID: UUID) -> [ModelInfo] {
        modelInfos[accountID] ?? []
    }

    func refreshBalance(for accountID: UUID) {
        guard let account = accounts.first(where: { $0.id == accountID }), !account.isDisabled else { return }
        log("网关触发额度刷新 \(account.shortLabel)")
        Task { await refresh(account: account) }
    }

    var upstreamProxyURL: String? {
        UserDefaults.standard.string(forKey: VeniceProvider.proxyDefaultsKey)
    }
}
