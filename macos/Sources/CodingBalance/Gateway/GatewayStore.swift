import AppKit
import Combine
import Foundation
import Security

/// 网关的界面可观察状态：设置、监听状态、客户端 Key、请求记录、按日用量。应用里只有 AppState 持有一份
@MainActor
final class GatewayStore: ObservableObject {
    @Published private(set) var settings: GatewaySettings
    @Published private(set) var isListening = false
    @Published private(set) var isStarting = false
    /// 实际监听的端口。设置里的端口被占用时会顺延
    @Published private(set) var listenPort: Int?
    /// 启动失败或异常停止时的说明
    @Published private(set) var statusMessage: String?
    @Published private(set) var startedAt: Date?
    @Published private(set) var today = DailyUsage()
    /// 最近的请求，新的在前
    @Published private(set) var requests: [RequestRecord] = []
    @Published private(set) var clientKeys: [ClientKey] = []
    /// 账户的冷却与会话数
    @Published private(set) var runtime: [UUID: GatewayRouter.RuntimeView] = [:]
    /// 客户端 Key 没能写入钥匙串时的说明
    @Published private(set) var keyStorageError: String?
    /// 刚自动生成的默认客户端 Key 的名称。界面据此在第一次开启网关时打开「接入」页
    @Published private(set) var pendingDefaultKeyName: String?

    static let requestLogLimit = 1000
    static let usageRetentionDays = 90
    private static let maxRestartAttempts = 3

    private let context: any GatewayContext
    private let secrets: SecretStore
    private let defaults: UserDefaults
    private let clientKeysURL: URL
    private let usageURL: URL
    private let log: @MainActor (String) -> Void
    /// 生图的目录、校验、落盘与历史
    private let imageService: ImageService

    private var server: HTTPServer?
    private var engine: GatewayEngine?
    private var timers: [Timer] = []
    /// 每次启动网关加一；只接受当前这一代的监听状态回调
    private var generation = 0
    private var usageByDay: [String: DailyUsage] = [:]
    private var usageDirty = false
    /// 客户端 Key 文件上次加载时的修改时间
    private var clientKeysStamp: Date?
    private var todayKey = GatewayStore.dayKey(Date())
    private var restartAttempts = 0

    init(context: any GatewayContext, secrets: SecretStore = KeychainStore(), defaults: UserDefaults = .standard,
         directory: URL? = nil, webRoot: URL? = nil, log: @escaping @MainActor (String) -> Void = { _ in }) {
        self.context = context
        self.secrets = secrets
        self.defaults = defaults
        self.log = log
        settings = GatewaySettings.load(from: defaults)

        let directory = directory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
                .appendingPathComponent("CodingBalance", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        clientKeysURL = directory.appendingPathComponent("client-keys.json")
        usageURL = directory.appendingPathComponent("gateway-usage.json")
        // 生图工作台的静态页随应用打包在 Resources/web；测试里可以另行指定
        imageService = ImageService(dataDirectory: directory,
                                    webRoot: webRoot ?? Bundle.main.resourceURL?.appendingPathComponent("web", isDirectory: true))

        clientKeys = (try? Data(contentsOf: clientKeysURL)).flatMap { try? JSONDecoder().decode([ClientKey].self, from: $0) } ?? []
        clientKeysStamp = Self.modificationDate(of: clientKeysURL)
        usageByDay = (try? Data(contentsOf: usageURL)).flatMap { try? JSONDecoder().decode([String: DailyUsage].self, from: $0) } ?? [:]
        today = usageByDay[todayKey] ?? DailyUsage()
    }

    deinit {
        timers.forEach { $0.invalidate() }
    }

    // MARK: 地址与概览

    var baseURL: String { "http://127.0.0.1:\(listenPort ?? settings.port)" }
    var openAIBaseURL: String { baseURL + "/v1" }

    /// 已配置推理凭据、参与调度且未禁用的账户数
    var routableAccountCount: Int {
        context.accounts.filter { $0.participatesInRouting && !$0.isDisabled }.count
    }

    func requestsToday(for clientKeyID: UUID) -> Int {
        today.byClient[clientKeyID.uuidString] ?? 0
    }

    // MARK: 启停

    /// 应用启动后调用：按设置决定是否开启网关
    func applicationDidLaunch() {
        startTimers()
        if settings.enabled {
            Task { await start() }
        }
    }

    func applicationWillTerminate() {
        saveUsageIfDirty()
    }

    func setEnabled(_ enabled: Bool) {
        guard settings.enabled != enabled else { return }
        settings.enabled = enabled
        settings.save(to: defaults)
        if enabled {
            // 第一次开启时还没有能调对话接口的 Key：自动生成一把，用户去「接入」页复制即可
            if !clientKeys.contains(where: { $0.scope == .full }), (try? createClientKey(named: "默认")) != nil {
                pendingDefaultKeyName = "默认"
            }
            Task { await start() }
        } else {
            stop(status: nil)
        }
    }

    /// 界面已经把「接入」页打开过，不再提示
    func acknowledgeDefaultKey() {
        pendingDefaultKeyName = nil
    }

    /// 修改设置并持久化；端口变了且正在监听时自动重启监听
    func update(_ mutate: (inout GatewaySettings) -> Void) {
        let previous = settings
        var draft = settings
        mutate(&draft)
        draft = draft.validated()
        guard draft != previous else { return }
        settings = draft
        draft.save(to: defaults)
        let portChanged = previous.port != draft.port
        Task {
            if let engine {
                await engine.router.apply(draft)
            }
            if portChanged, isListening || isStarting {
                await restart()
            }
        }
    }

    func start() async {
        guard !isListening, !isStarting else { return }
        reloadClientKeysIfChanged()
        ensureWorkbenchKey()
        isStarting = true
        statusMessage = nil
        generation += 1
        let current = generation

        let engine = GatewayEngine(
            settings: settings,
            context: context,
            proxyURL: context.upstreamProxyURL,
            images: imageService,
            webRoot: imageService.webRoot,
            eventSink: { [weak self] event in
                Task { @MainActor in self?.consume(event) }
            },
            log: { [weak self] message in
                Task { @MainActor in self?.log(message) }
            }
        )
        syncClientKeys(to: engine)
        let server = HTTPServer { request, writer in
            await engine.handle(request, writer: writer)
        }
        self.engine = engine
        self.server = server

        do {
            _ = try await server.start(port: settings.port) { [weak self] state in
                Task { @MainActor in
                    guard let self, current == self.generation else { return }
                    self.listenStateChanged(state)
                }
            }
        } catch {
            log("网关启动失败：\(error.localizedDescription)")
            self.engine = nil
            self.server = nil
        }
        if current == generation {
            isStarting = false
        }
    }

    /// 网络代理等上游连接参数变了：正在监听时重建，让新配置立即生效
    func reloadNetwork() {
        guard settings.enabled else { return }
        Task { await restart() }
    }

    func stop(status: String?) {
        generation += 1
        server?.stop()
        server = nil
        engine = nil
        isListening = false
        isStarting = false
        listenPort = nil
        startedAt = nil
        statusMessage = status
        runtime.removeAll()
    }

    private func restart() async {
        let wasEnabled = settings.enabled
        stop(status: nil)
        if wasEnabled {
            await start()
        }
    }

    private func listenStateChanged(_ state: HTTPServer.State) {
        switch state {
        case .listening(let port):
            isListening = true
            listenPort = port
            engine?.listenPort = port
            startedAt = Date()
            restartAttempts = 0
            statusMessage = port == settings.port ? nil : "端口 \(settings.port) 被占用，已改用 \(port)"
            log("网关开始监听 127.0.0.1:\(port)")
        case .failed(let message):
            isListening = false
            statusMessage = "网关异常停止：\(message)"
            log(statusMessage ?? "")
            // 意外停止时自动拉起几次
            if settings.enabled, restartAttempts < Self.maxRestartAttempts {
                restartAttempts += 1
                Task {
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    guard settings.enabled else { return }
                    stop(status: nil)
                    await start()
                }
            }
        case .stopped:
            isListening = false
        }
    }

    // MARK: 客户端 Key

    /// 网页工作台不要求用户填 Key：应用自己持有一把专用的、只能用于生图的 Key，
    /// 网关把它注入工作台的网页文档。没有就建一把；用户把它停用后不会重建，页面会提示怎么恢复
    private func ensureWorkbenchKey() {
        guard !clientKeys.contains(where: { $0.scope == .workbench }) else { return }
        _ = try? createClientKey(named: "本地工作台", scope: .workbench)
    }

    /// 新建一把客户端 Key，返回明文。Key 本体只存钥匙串
    @discardableResult
    func createClientKey(named name: String, scope: ClientKeyScope = .full) throws -> String {
        let token = "cbk_" + Self.randomToken()
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        let key = ClientKey(name: trimmed.isEmpty ? "未命名" : trimmed, scope: scope)
        do {
            try secrets.writeClientKey(token, id: key.id)
        } catch {
            keyStorageError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            throw error
        }
        keyStorageError = nil
        clientKeys.append(key)
        persistClientKeys()
        return token
    }

    func deleteClientKey(_ key: ClientKey) {
        clientKeys.removeAll { $0.id == key.id }
        secrets.deleteClientKey(id: key.id)
        persistClientKeys()
    }

    func setClientKeyEnabled(_ id: UUID, _ enabled: Bool) {
        guard let index = clientKeys.firstIndex(where: { $0.id == id }), clientKeys[index].enabled != enabled else { return }
        clientKeys[index].enabled = enabled
        persistClientKeys()
    }

    func clientKeyValue(_ id: UUID) -> String? {
        secrets.readClientKey(id: id)
    }

    private func persistClientKeys() {
        guard let data = try? JSONEncoder().encode(clientKeys) else { return }
        try? data.write(to: clientKeysURL, options: .atomic)
        clientKeysStamp = Self.modificationDate(of: clientKeysURL)
        if let engine {
            syncClientKeys(to: engine)
        }
    }

    /// 客户端 Key 文件也可能在应用之外被改（命令行 `--issue-client-key`）。修改时间变了就重新加载，
    /// 这样新签发的 Key 不用重启应用就能用
    func reloadClientKeysIfChanged() {
        guard let stamp = Self.modificationDate(of: clientKeysURL), stamp != clientKeysStamp else { return }
        clientKeysStamp = stamp
        let loaded = (try? Data(contentsOf: clientKeysURL)).flatMap { try? JSONDecoder().decode([ClientKey].self, from: $0) } ?? []
        guard loaded != clientKeys else { return }
        clientKeys = loaded
        if let engine {
            syncClientKeys(to: engine)
        }
    }

    private static func modificationDate(of url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private func syncClientKeys(to engine: GatewayEngine) {
        engine.setClientKeys(clientKeys.filter(\.enabled).map { ($0.id, $0.name, $0.scope, secrets.readClientKey(id: $0.id)) })
    }

    /// 32 字节随机数，base64url 编码
    nonisolated static func randomToken(bytes: Int = 32) -> String {
        var raw = [UInt8](repeating: 0, count: bytes)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes, &raw)
        return Data(raw).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: 请求记录与用量

    func clearRequests() {
        requests.removeAll()
    }

    private func consume(_ event: GatewayEvent) {
        switch event {
        case .finished(let record):
            rolloverIfNeeded()
            requests.insert(record, at: 0)
            if requests.count > Self.requestLogLimit {
                requests.removeLast(requests.count - Self.requestLogLimit)
            }
            today.add(record)
            usageByDay[todayKey] = today
            usageDirty = true
            if let index = clientKeys.firstIndex(where: { $0.id == record.clientKeyID }) {
                clientKeys[index].lastUsedAt = record.time
            }
            refreshRuntime()
        }
    }

    /// 账户在调度池里的展示状态
    func poolStatus(for account: Account) -> PoolStatus {
        if account.isDisabled { return .excluded(reason: "已禁用") }
        guard account.inferenceSecret != nil else {
            return .excluded(reason: account.provider == .ark ? "未配置推理 Key" : "未配置 API Key")
        }
        guard account.routingEnabled ?? true else { return .excluded(reason: "已关闭调度") }
        guard let view = runtime[account.id] else { return .ready }
        if let until = view.cooldownUntil {
            return .cooling(until: until, reason: view.reason ?? "冷却中")
        }
        return view.sessions > 0 ? .serving(sessions: view.sessions) : .ready
    }

    private func refreshRuntime() {
        let ids = context.accounts.map(\.id)
        let current = generation
        guard let engine else {
            if !runtime.isEmpty { runtime.removeAll() }
            return
        }
        Task {
            let view = await engine.router.runtime(accountIDs: ids)
            guard current == generation else { return }
            runtime = view
        }
    }

    // MARK: 定时任务

    private func startTimers() {
        timers.forEach { $0.invalidate() }
        timers = [
            Timer(timeInterval: 2, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshRuntime()
                    self?.reloadClientKeysIfChanged()
                }
            },
            Timer(timeInterval: 30, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.rolloverIfNeeded()
                    self.saveUsageIfDirty()
                }
            },
        ]
        timers.forEach { RunLoop.main.add($0, forMode: .common) }
    }

    /// 跨天后把「今日」切到新的一天
    private func rolloverIfNeeded() {
        let key = Self.dayKey(Date())
        guard key != todayKey else { return }
        usageByDay[todayKey] = today
        todayKey = key
        today = usageByDay[key] ?? DailyUsage()
    }

    private func saveUsageIfDirty() {
        guard usageDirty else { return }
        rolloverIfNeeded()
        // 只保留最近若干天
        let cutoff = Calendar.current.date(byAdding: .day, value: -Self.usageRetentionDays, to: Date()) ?? Date()
        usageByDay = usageByDay.filter { day, _ in (Self.dayFormatter.date(from: day) ?? cutoff) >= cutoff }
        usageByDay[todayKey] = today
        guard let data = try? JSONEncoder().encode(usageByDay) else { return }
        if (try? data.write(to: usageURL, options: .atomic)) != nil {
            usageDirty = false
        }
    }

    // MARK: 剪贴板

    func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: 内部

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static func dayKey(_ date: Date) -> String {
        dayFormatter.string(from: date)
    }
}
