import Foundation

// MARK: - 设置

/// 调度策略：决定一个新会话分给哪个账户
enum RoutingStrategy: String, CaseIterable, Identifiable, Codable {
    /// 按「账户」页的顺序填充，前一个用尽或出错才轮到下一个
    case priority = "优先级"
    /// 新会话分给剩余额度最多的账户
    case quota = "额度优先"

    var id: String { rawValue }
}

/// 网关设置，存 UserDefaults
struct GatewaySettings: Equatable {
    var enabled = false
    var port = 18790
    var strategy: RoutingStrategy = .priority
    /// 同一会话固定走同一账户
    var sessionAffinity = true
    /// 账户出错时换下一个账户重试
    var autoFallback = true
    var backoffCapMinutes = 5
    var credentialCooldownMinutes = 30
    var transientCooldownSeconds = 30

    private enum Key: String {
        case enabled, port, strategy, sessionAffinity, autoFallback
        case backoffCapMinutes, credentialCooldownMinutes, transientCooldownSeconds

        /// 统一加前缀，避免和以后的设置撞名
        var name: String { "gateway." + rawValue }
    }

    static func load(from defaults: UserDefaults = .standard) -> GatewaySettings {
        var settings = GatewaySettings()
        if defaults.object(forKey: Key.enabled.name) != nil { settings.enabled = defaults.bool(forKey: Key.enabled.name) }
        if defaults.object(forKey: Key.port.name) != nil { settings.port = defaults.integer(forKey: Key.port.name) }
        if let raw = defaults.string(forKey: Key.strategy.name), let strategy = RoutingStrategy(rawValue: raw) {
            settings.strategy = strategy
        }
        if defaults.object(forKey: Key.sessionAffinity.name) != nil { settings.sessionAffinity = defaults.bool(forKey: Key.sessionAffinity.name) }
        if defaults.object(forKey: Key.autoFallback.name) != nil { settings.autoFallback = defaults.bool(forKey: Key.autoFallback.name) }
        if defaults.object(forKey: Key.backoffCapMinutes.name) != nil { settings.backoffCapMinutes = defaults.integer(forKey: Key.backoffCapMinutes.name) }
        if defaults.object(forKey: Key.credentialCooldownMinutes.name) != nil { settings.credentialCooldownMinutes = defaults.integer(forKey: Key.credentialCooldownMinutes.name) }
        if defaults.object(forKey: Key.transientCooldownSeconds.name) != nil { settings.transientCooldownSeconds = defaults.integer(forKey: Key.transientCooldownSeconds.name) }
        return settings.validated()
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: Key.enabled.name)
        defaults.set(port, forKey: Key.port.name)
        defaults.set(strategy.rawValue, forKey: Key.strategy.name)
        defaults.set(sessionAffinity, forKey: Key.sessionAffinity.name)
        defaults.set(autoFallback, forKey: Key.autoFallback.name)
        defaults.set(backoffCapMinutes, forKey: Key.backoffCapMinutes.name)
        defaults.set(credentialCooldownMinutes, forKey: Key.credentialCooldownMinutes.name)
        defaults.set(transientCooldownSeconds, forKey: Key.transientCooldownSeconds.name)
    }

    /// 把越界的值拉回允许范围
    func validated() -> GatewaySettings {
        var settings = self
        settings.port = (1024...65535).contains(port) ? port : 18790
        settings.backoffCapMinutes = min(max(backoffCapMinutes, 1), 60)
        settings.credentialCooldownMinutes = min(max(credentialCooldownMinutes, 5), 1440)
        settings.transientCooldownSeconds = min(max(transientCooldownSeconds, 5), 300)
        return settings
    }
}

// MARK: - 客户端 Key

/// 客户端 Key 的适用范围
enum ClientKeyScope: String, Codable, Hashable {
    /// 全部接口
    case full
    /// 只能用于生图与工作台接口。网页工作台自动带的就是这种 Key：它出现在网页文档里，
    /// 所以不让它调对话接口，万一被读走影响也有限
    case workbench
}

/// 发给本地工具的凭据。Key 本体存钥匙串，这里只有元数据
struct ClientKey: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var createdAt = Date()
    var lastUsedAt: Date?
    var enabled = true
    var scope: ClientKeyScope = .full

    init(id: UUID = UUID(), name: String, scope: ClientKeyScope = .full) {
        self.id = id
        self.name = name
        self.scope = scope
    }

    private enum CodingKeys: String, CodingKey { case id, name, createdAt, lastUsedAt, enabled, scope }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        lastUsedAt = try container.decodeIfPresent(Date.self, forKey: .lastUsedAt)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        // 旧文件里没有 scope：按 full 处理
        scope = try container.decodeIfPresent(ClientKeyScope.self, forKey: .scope) ?? .full
    }
}

// MARK: - 请求记录

/// 请求的种类：对话或生图
enum RequestKind: String {
    case chat
    case image
}

struct TokenUsage: Equatable, Codable {
    /// 输入 tokens（含缓存命中的部分）
    var input: Int
    var cached: Int
    var output: Int
}

struct RequestAttempt: Identifiable, Equatable {
    var id = UUID()
    var accountID: UUID?
    var account: String
    /// HTTP 状态码；连不上上游时为 nil
    var status: Int?
    var elapsedMs: Int
    /// 触发冷却时的原因
    var note: String?
}

struct RequestRecord: Identifiable, Equatable {
    var id = UUID()
    var time = Date()
    var clientKeyID: UUID?
    var client: String
    var proto: WireProtocol
    var model: String
    var stream: Bool
    var kind: RequestKind = .chat
    /// 实际承接的供应商
    var provider: ProviderKind? = nil
    var attempts: [RequestAttempt] = []
    var ttftMs: Int?
    var totalMs = 0
    var usage: TokenUsage?
    /// 最终以错误结束时给客户端的说明（已脱敏并截断）
    var error: String?
    var cancelled = false

    var status: Int? { attempts.last?.status }
    var isFailover: Bool { attempts.count > 1 }
    var failed: Bool { (status ?? 500) >= 400 }
    var finalAccount: String { attempts.last?.account ?? "—" }
}

// MARK: - 按日用量

struct DailyUsage: Codable, Equatable {
    var requests = 0
    var failures = 0
    var failovers = 0
    var inputTokens = 0
    var cachedTokens = 0
    var outputTokens = 0
    /// 首字延迟样本（毫秒），只保留最近的，用来算中位数
    var ttftSamples: [Int] = []
    /// 客户端 Key → 请求数
    var byClient: [String: Int] = [:]
    /// 账户 → 请求数
    var byAccount: [String: Int] = [:]

    static let ttftSampleLimit = 500

    var successRate: Double {
        requests > 0 ? Double(requests - failures) / Double(requests) * 100 : 100
    }

    var medianTTFT: Int? {
        guard !ttftSamples.isEmpty else { return nil }
        let sorted = ttftSamples.sorted()
        let middle = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
    }

    mutating func add(_ record: RequestRecord) {
        requests += 1
        if record.failed { failures += 1 }
        if record.isFailover { failovers += 1 }
        if let usage = record.usage {
            inputTokens += usage.input
            cachedTokens += usage.cached
            outputTokens += usage.output
        }
        if let ttft = record.ttftMs, record.status.map({ $0 < 400 }) == true {
            ttftSamples.append(ttft)
            if ttftSamples.count > Self.ttftSampleLimit { ttftSamples.removeFirst(ttftSamples.count - Self.ttftSampleLimit) }
        }
        if let client = record.clientKeyID {
            byClient[client.uuidString, default: 0] += 1
        }
        if let account = record.attempts.last?.accountID {
            byAccount[account.uuidString, default: 0] += 1
        }
    }
}

// MARK: - 账户池状态（界面展示）

enum PoolStatus: Equatable {
    case serving(sessions: Int)
    case ready
    case cooling(until: Date, reason: String)
    /// 不参与调度：未配置推理凭据 / 已关闭调度 / 已禁用 / 不可消费
    case excluded(reason: String)

    /// 是否属于调度池（冷却中仍在池内，只是暂时不可用）
    var inPool: Bool {
        if case .excluded = self { return false }
        return true
    }
}
