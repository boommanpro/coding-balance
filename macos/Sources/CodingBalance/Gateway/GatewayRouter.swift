import Foundation

/// 路由器：决定请求走哪个账户，并记住冷却和会话绑定
actor GatewayRouter {
    /// 可参与转发的账户及其推理凭据
    struct Candidate {
        let account: Account
        let secret: String
    }

    /// 每个请求开始时由主线程提供的账户与额度快照
    struct Snapshot {
        var accounts: [Account] = []
        var balances: [UUID: BalanceSnapshot] = [:]
        var models: [UUID: Set<String>] = [:]
        var endpoints: [ProviderKind: [WireProtocol: URL]] = [:]
    }

    enum Plan {
        /// 按优先级排好的候选账户，第一个即本次要用的
        case routed(provider: ProviderKind, upstreamBase: URL, candidates: [Candidate])
        /// 所有账户都不可用
        case unavailable(provider: ProviderKind?, message: String, retryAfter: Date?)
    }

    struct FailureDecision {
        /// 是否换下一个账户重试
        var retry: Bool
        var cooldownUntil: Date?
        /// 冷却原因，界面展示用
        var reason: String?
    }

    struct RuntimeView: Equatable {
        var cooldownUntil: Date?
        var reason: String?
        /// 绑定在这个账户上的活跃会话数
        var sessions: Int
    }

    private var settings: GatewaySettings

    /// 会话键 → 绑定的账户
    private var sessions: [String: (accountID: UUID, lastUsed: Date)] = [:]
    /// 账户冷却截止时间与原因（过期的在读取时忽略）
    private var cooldowns: [UUID: (until: Date, reason: String)] = [:]
    /// 账户 → 模型 → 加锁截止（上游对某个模型返回 404 时）
    private var modelLocks: [UUID: [String: Date]] = [:]
    /// 账户连续遇到 429 的次数，用于指数退避
    private var backoffLevel: [UUID: Int] = [:]

    static let sessionIdleLimit: TimeInterval = 2 * 60 * 60
    static let sessionLimit = 500
    static let modelLockDuration: TimeInterval = 10 * 60

    init(settings: GatewaySettings) {
        self.settings = settings
    }

    func apply(_ settings: GatewaySettings) {
        self.settings = settings
    }

    /// 当前生效的设置。网关核心每个请求开始时取一次
    func currentSettings() -> GatewaySettings {
        settings
    }

    func reset() {
        sessions.removeAll()
        cooldowns.removeAll()
        modelLocks.removeAll()
        backoffLevel.removeAll()
    }

    // MARK: 选账户

    func plan(route: ResolvedRoute, model: String?, sessionKey: String?, snapshot: Snapshot) -> Plan {
        let now = Date()
        let key = settings.sessionAffinity ? sessionKey : nil
        var modelName = model ?? ""
        var provider = route.provider
        if provider == nil, let forced = ModelRouting.providerPrefix(of: modelName) {
            provider = forced.provider
            modelName = forced.model
        }
        if provider == nil {
            provider = Self.provider(for: modelName, snapshot: snapshot, proto: route.proto)
        }
        guard let provider else {
            return .unavailable(provider: nil, message: "没有可用于转发的账户", retryAfter: nil)
        }
        guard let upstreamBase = snapshot.endpoints[provider]?[route.proto] else {
            return .unavailable(provider: provider,
                                message: "不提供 \(route.proto.displayName) 协议", retryAfter: nil)
        }

        var rejected: [(until: Date?, reason: String)] = []
        var available: [Candidate] = []
        for account in snapshot.accounts where account.provider == provider {
            guard account.participatesInRouting, !account.isDisabled, let secret = account.inferenceSecret else { continue }
            if let blocked = unavailability(accountID: account.id, model: modelName,
                                            balance: snapshot.balances[account.id], at: now) {
                rejected.append(blocked)
                continue
            }
            available.append(Candidate(account: account, secret: secret))
        }

        if available.isEmpty {
            let counts = rejected.reduce(into: [String: Int]()) { $0[$1.reason, default: 0] += 1 }
            let detail = counts.sorted { $0.key < $1.key }.map { "\($0.value) 个\($0.key)" }.joined(separator: "，")
            let message = rejected.isEmpty
                ? "没有参与调度的账户。请在「账户」页为它填写推理凭据并打开「调度」"
                : "\(rejected.count) 个账户均不可用：\(detail)"
            return .unavailable(provider: provider, message: message, retryAfter: rejected.compactMap { $0.until }.min())
        }

        if let key, let bound = sessions[key],
           let index = available.firstIndex(where: { $0.account.id == bound.accountID }) {
            // 会话粘性：之前绑定的账户仍可用就继续用它，优先于任何策略
            let sticky = available.remove(at: index)
            available.insert(sticky, at: 0)
            sessions[key]?.lastUsed = now
        } else {
            if settings.strategy == .quota {
                available = Self.sortedByQuota(available, balances: snapshot.balances)
            }
            if let key {
                bind(key, to: available[0].account.id, now: now)
            }
        }
        return .routed(provider: provider, upstreamBase: upstreamBase, candidates: available)
    }

    // MARK: 结果回报

    func noteSuccess(accountID: UUID, model: String?, sessionKey: String?) {
        backoffLevel[accountID] = nil
        cooldowns[accountID] = nil
        modelLocks[accountID]?[model ?? ""] = nil
        if let sessionKey {
            bind(sessionKey, to: accountID, now: Date())
        }
    }

    /// - Parameter modelEndpoint: 这次请求打的是不是按模型寻址的推理端点。不是的话，404 只代表路径不存在，不锁模型
    func noteFailure(accountID: UUID, model: String?, sessionKey: String?, status: Int?,
                     text: String?, balance: BalanceSnapshot?, balanceCooldown: Bool = true,
                     modelEndpoint: Bool = true) -> FailureDecision {
        let now = Date()
        // 这个会话接下来会改走别的账户，解除对失败账户的绑定
        if let sessionKey, sessions[sessionKey]?.accountID == accountID {
            sessions[sessionKey] = nil
        }
        let cool = { (seconds: TimeInterval, reason: String) -> FailureDecision in
            let until = now.addingTimeInterval(seconds)
            self.cooldowns[accountID] = (until, reason)
            return FailureDecision(retry: true, cooldownUntil: until, reason: reason)
        }

        guard let status else {
            // 连不上上游、首字节超时等
            return cool(TimeInterval(settings.transientCooldownSeconds), "上游故障")
        }
        switch status {
        case 429:
            backoffLevel[accountID, default: 0] += 1
            let level = backoffLevel[accountID] ?? 1
            var until = now.addingTimeInterval(min(2 * pow(2, Double(level - 1)), Double(settings.backoffCapMinutes * 60)))
            var reason = "触发限流"
            // 快照显示某个窗口已经用尽：冷却到窗口重置，而不是几分钟后再去撞一次
            if let exhausted = Self.firstExhaustedWindow(balance) {
                if let reset = Self.resetDate(exhausted.window) { until = reset }
                reason = "额度已用尽"
            }
            cooldowns[accountID] = (until, reason)
            return FailureDecision(retry: true, cooldownUntil: until, reason: reason)
        case 401, 403:
            return cool(TimeInterval(settings.credentialCooldownMinutes * 60), "凭据无效或受限")
        case 402:
            // 图片通常单独计费：生图返回余额不足不代表这个账户接不了别的请求，不冷却、不转移
            if !balanceCooldown { return FailureDecision(retry: false, cooldownUntil: nil, reason: "余额不足") }
            return cool(TimeInterval(settings.credentialCooldownMinutes * 60), "余额不足")
        case 404 where !modelEndpoint:
            // 路径打错了（例如客户端把接口路径拼进了基础地址），与模型无关：原样交给客户端，不锁模型
            return FailureDecision(retry: false, cooldownUntil: nil, reason: "路径不存在")
        case 404:
            // 这个账户没有该模型：只锁这个模型，不影响它接别的请求
            let until = now.addingTimeInterval(Self.modelLockDuration)
            modelLocks[accountID, default: [:]][model ?? ""] = until
            return FailureDecision(retry: true, cooldownUntil: until, reason: "模型不存在")
        case 500...599:
            return cool(TimeInterval(settings.transientCooldownSeconds), "上游故障")
        default:
            // 其他 4xx 是请求本身的问题：不冷却、不转移，原样交给客户端
            return FailureDecision(retry: false, cooldownUntil: nil, reason: nil)
        }
    }

    /// 界面展示用的运行状态
    func runtime(accountIDs: [UUID]) -> [UUID: RuntimeView] {
        let now = Date()
        var sessionsByAccount: [UUID: Int] = [:]
        for (_, binding) in sessions where now.timeIntervalSince(binding.lastUsed) < Self.sessionIdleLimit {
            sessionsByAccount[binding.accountID, default: 0] += 1
        }
        var result: [UUID: RuntimeView] = [:]
        for id in accountIDs {
            let active = cooldowns[id].flatMap { $0.until > now ? $0 : nil }
            result[id] = RuntimeView(cooldownUntil: active?.until, reason: active?.reason,
                                     sessions: sessionsByAccount[id] ?? 0)
        }
        return result
    }

    // MARK: 内部

    private func bind(_ key: String, to accountID: UUID, now: Date) {
        sessions[key] = (accountID, now)
        guard sessions.count > Self.sessionLimit else { return }
        let idleCutoff = now.addingTimeInterval(-Self.sessionIdleLimit)
        sessions = sessions.filter { $0.value.lastUsed > idleCutoff }
        while sessions.count > Self.sessionLimit, let oldest = sessions.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
            sessions[oldest] = nil
        }
    }

    /// 账户当前不可用的原因；可用时返回 nil
    private func unavailability(accountID: UUID, model: String?, balance: BalanceSnapshot?,
                                at now: Date) -> (until: Date?, reason: String)? {
        if let cooldown = cooldowns[accountID], cooldown.until > now {
            return (cooldown.until, cooldown.reason)
        }
        if let model, let until = modelLocks[accountID]?[model], until > now {
            return (until, "模型不存在")
        }
        if let balance {
            if balance.plan == .credit {
                if balance.canConsume == false { return (nil, "不可消费") }
                if let primary = balance.primaryCredit, primary.amount <= 0 { return (nil, "余额不足") }
            } else if let exhausted = Self.firstExhaustedWindow(balance) {
                return (Self.resetDate(exhausted.window), "\(exhausted.name)额度已用尽")
            }
        }
        return nil
    }

    /// 供应商顺序 = 第一个可调度账户在「账户」页里的位置。
    /// 模型名在某个供应商的模型列表里就归它；都不在则归第一个供应商，由上游判断。
    /// 一个可调度的账户都没有时，退回到「有账户但都不可调度」的供应商，让后续提示能指名道姓
    private static func provider(for model: String, snapshot: Snapshot, proto: WireProtocol) -> ProviderKind? {
        let routable = snapshot.accounts.filter {
            $0.participatesInRouting && !$0.isDisabled && snapshot.endpoints[$0.provider]?[proto] != nil
        }
        let providers = routable.reduce(into: [ProviderKind]()) {
            if !$0.contains($1.provider) { $0.append($1.provider) }
        }
        let needle = model.lowercased()
        if !needle.isEmpty {
            for provider in providers {
                let known = routable.filter { $0.provider == provider }
                    .contains { snapshot.models[$0.id]?.contains(needle) == true }
                if known { return provider }
            }
        }
        if let first = providers.first { return first }
        return snapshot.accounts.map(\.provider).first
    }

    /// 额度优先：按剩余额度从多到少；额度相同的保持账户顺序
    private static func sortedByQuota(_ candidates: [Candidate], balances: [UUID: BalanceSnapshot]) -> [Candidate] {
        Array(candidates.enumerated())
            .sorted { lhs, rhs in
                let l = quotaScore(balances[lhs.element.account.id]) ?? -.infinity
                let r = quotaScore(balances[rhs.element.account.id]) ?? -.infinity
                return l != r ? l > r : lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    /// 剩余额度得分：方舟取各窗口剩余百分比里最小的，Venice 取主余额金额
    static func quotaScore(_ balance: BalanceSnapshot?) -> Double? {
        guard let balance else { return nil }
        if let fiveHour = balance.fiveHour {
            return [fiveHour, balance.weekly, balance.monthly].compactMap { $0?.remainingPercent }.min()
        }
        if balance.plan == .credit, let primary = balance.primaryCredit {
            return primary.amount
        }
        return nil
    }

    private static func firstExhaustedWindow(_ balance: BalanceSnapshot?) -> (window: PlanWindow, name: String)? {
        guard let balance else { return nil }
        if let five = balance.fiveHour, five.remainingPercent <= 0 { return (five, "5 小时") }
        if let weekly = balance.weekly, weekly.remainingPercent <= 0 { return (weekly, "周") }
        if let monthly = balance.monthly, monthly.remainingPercent <= 0 { return (monthly, "月") }
        return nil
    }

    private static func resetDate(_ window: PlanWindow) -> Date? {
        window.resetTime.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
    }
}
