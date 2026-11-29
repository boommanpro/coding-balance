import Foundation

// MARK: - 网关（设计稿原型：仅承载展示数据，不做真实转发）

/// 调度策略：决定一个新会话分给哪个账户
enum RoutingStrategy: String, CaseIterable, Identifiable {
    /// 按「账户」页的顺序填充，前一个用尽或出错才轮到下一个
    case priority = "优先级"
    /// 新会话分给剩余额度最多的账户
    case quota = "额度优先"
    var id: String { rawValue }
}

/// 账户在调度池中的运行状态
enum PoolStatus: Equatable {
    case serving(sessions: Int)
    case ready
    case cooling(until: Date, reason: String)
    /// 不参与调度：未配置推理凭据 / 已禁用 / 不可消费
    case excluded(reason: String)

    /// 是否属于调度池（冷却中仍在池内，只是暂时不可用）
    var inPool: Bool {
        if case .excluded = self { return false }
        return true
    }

    var title: String {
        switch self {
        case .serving(let sessions): return "调度中 · \(sessions) 个会话"
        case .ready: return "就绪"
        case .cooling(let until, let reason): return "冷却至 \(Self.shortTime(until)) · \(reason)"
        case .excluded(let reason): return reason
        }
    }

    static func shortTime(_ date: Date) -> String {
        let fmt = DateFormatter()
        let sameDay = Calendar.current.isDate(date, inSameDayAs: DesignMocks.now)
        fmt.dateFormat = sameDay ? "HH:mm" : "MM-dd HH:mm"
        return fmt.string(from: date)
    }
}

struct AccountRuntime: Equatable {
    var status: PoolStatus = .ready
    var todayRequests: Int = 0
}

/// 发给本地工具的凭据；真实上游密钥从不离开本应用
struct ClientKey: Identifiable {
    let id = UUID()
    var name: String
    var masked: String
    var todayRequests: Int
    var lastUsed: Date?
    var enabled: Bool
}

struct RequestAttempt: Identifiable {
    let id = UUID()
    var account: String
    var status: Int
    var elapsedMs: Int
    var note: String?
}

struct RequestRecord: Identifiable {
    let id = UUID()
    var time: Date
    var client: String
    var route: String
    var model: String
    var attempts: [RequestAttempt]
    var ttftMs: Int?
    var totalMs: Int
    var promptTokens: Int?
    var cachedTokens: Int?
    var completionTokens: Int?
    var stream: Bool

    var status: Int { attempts.last?.status ?? 0 }
    var finalAccount: String { attempts.last?.account ?? "-" }
    var isFailover: Bool { attempts.count > 1 }
    var failed: Bool { status >= 400 }
}

struct TodayStats {
    var requests = 0
    var failures = 0
    var failovers = 0
    var successRate: Double { requests > 0 ? Double(requests - failures) / Double(requests) * 100 : 100 }
    var successRateText: String { String(format: "%.1f%%", successRate) }
}

// MARK: - 设计稿示例数据

enum DesignMocks {
    /// 「现在」取真实当前时间，设计稿里的时间与倒计时以此为准
    static let now = Date()
    static let main = UUID()      // 方舟 · 主号
    static let spare = UUID()     // 方舟 · 备用号
    static let small = UUID()     // 方舟 · 小号
    static let work = UUID()      // 方舟 · 工作号（未配置推理 Key）
    static let venice = UUID()    // Venice · 主账户
    static let legacy = UUID()    // Venice · 旧账户（已禁用）

    /// 设计稿里固定的时刻（今天 hh:mm:ss）
    static func at(_ hour: Int, _ minute: Int, _ second: Int) -> Date {
        var comps = Calendar.current.dateComponents([.year, .month, .day], from: now)
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        comps.nanosecond = 0
        return Calendar.current.date(from: comps) ?? now
    }

    static let accounts: [Account] = {
        [
            Account(id: main, name: "主号", provider: .ark,
                    accessKey: "AKLTNDg0ZjItNWU0Mi00ZDg0", secretKey: "••••••••••••",
                    inferenceKey: "••••••••", routingEnabled: true),
            Account(id: spare, name: "备用号", provider: .ark,
                    accessKey: "AKLTI2U3YS05ZmU3LTk0MjE", secretKey: "••••••••••••",
                    inferenceKey: "••••••••", routingEnabled: true),
            Account(id: small, name: "小号", provider: .ark,
                    accessKey: "AKLTOWY4Mi1jOTk3LTYxNTA", secretKey: "••••••••••••",
                    inferenceKey: "••••••••", routingEnabled: true),
            Account(id: work, name: "工作号", provider: .ark,
                    accessKey: "AKLTZTVlOC1lMmM4LTc3NDI", secretKey: "••••••••••••"),
            Account(id: venice, name: "主账户", provider: .venice,
                    accessKey: "", secretKey: "", apiKey: "••••••••••••", billingDay: 1,
                    inferenceKey: "••••••••", routingEnabled: true),
            Account(id: legacy, name: "旧账户", provider: .venice,
                    accessKey: "", secretKey: "", apiKey: "••••••••••••", disabled: true),
        ]
    }()

    static let balances: [UUID: BalanceSnapshot] = {
        func reset(_ minutes: Int) -> Int64 {
            Int64(now.addingTimeInterval(Double(minutes) * 60).timeIntervalSince1970 * 1000)
        }
        func window(_ usedPercent: Double, resetMinutes: Int) -> PlanWindow {
            PlanWindow(quota: nil, used: nil, usedPercent: usedPercent, resetTime: reset(resetMinutes))
        }
        func ark(_ id: UUID, five: Double, week: Double, month: Double) -> BalanceSnapshot {
            BalanceSnapshot(accountID: id, provider: .ark, plan: .codingPlan, planType: "Pro",
                            status: "Running", endTime: "2026-12-25T00:00:00Z",
                            fiveHour: window(five, resetMinutes: 92),
                            daily: nil,
                            weekly: window(week, resetMinutes: 60 * 31),
                            monthly: window(month, resetMinutes: 60 * 24 * 26),
                            updatedAt: now)
        }
        return [
            main: ark(main, five: 28, week: 45, month: 36),
            spare: ark(spare, five: 0, week: 12, month: 8),
            small: ark(small, five: 100, week: 88, month: 71),
            work: ark(work, five: 3, week: 20, month: 10),
            venice: BalanceSnapshot(
                accountID: venice, provider: .venice, plan: .credit, planType: "paid", status: nil,
                endTime: nil, fiveHour: nil, daily: nil, weekly: nil, monthly: nil, updatedAt: now,
                credits: [CreditBalance(label: "USD", amount: 12.4),
                          CreditBalance(label: "DIEM", amount: 0),
                          CreditBalance(label: "附赠额度", amount: 77.51)],
                canConsume: true, tier: "paid", nextEpochBegins: "2026-12-01T00:00:00.000Z"),
        ]
    }()

    static let clientKeys: [ClientKey] = {
        [
            ClientKey(name: "Claude Code", masked: "cbk-••••••••••••7f3a", todayRequests: 142,
                      lastUsed: at(14, 31, 8), enabled: true),
            ClientKey(name: "ZCode", masked: "cbk-••••••••••••a91c", todayRequests: 38,
                      lastUsed: at(14, 32, 1), enabled: true),
            ClientKey(name: "脚本", masked: "cbk-••••••••••••04e2", todayRequests: 6,
                      lastUsed: at(14, 25, 2), enabled: true),
            ClientKey(name: "旧笔记本", masked: "cbk-••••••••••••b7d0", todayRequests: 0,
                      lastUsed: nil, enabled: false),
        ]
    }()

    static let requests: [RequestRecord] = {
        func ok(_ account: String, _ ms: Int) -> RequestAttempt {
            RequestAttempt(account: account, status: 200, elapsedMs: ms, note: nil)
        }
        func fail(_ account: String, _ status: Int, _ ms: Int, _ note: String) -> RequestAttempt {
            RequestAttempt(account: account, status: status, elapsedMs: ms, note: note)
        }
        func rec(_ time: Date, _ client: String, _ route: String, _ model: String,
                 attempts: [RequestAttempt], ttft: Int? = nil, total: Int,
                 prompt: Int? = nil, cached: Int? = nil, completion: Int? = nil, stream: Bool = true) -> RequestRecord {
            RequestRecord(time: time, client: client, route: route, model: model, attempts: attempts,
                          ttftMs: ttft, totalMs: total, promptTokens: prompt, cachedTokens: cached,
                          completionTokens: completion, stream: stream)
        }
        return [
            rec(at(14, 32, 1), "ZCode", "OpenAI", "doubao-seed-2.0-pro",
                attempts: [ok("主号", 6800)], ttft: 420, total: 6800, prompt: 9214, cached: 6900, completion: 1205),
            rec(at(14, 31, 8), "Claude Code", "Anthropic", "kimi-k2.6",
                attempts: [fail("主号", 429, 1200, "触发限流，冷却 5 分钟"), ok("备用号", 2100)],
                ttft: 610, total: 2140, prompt: 12340, cached: 9100, completion: 842),
            rec(at(14, 30, 52), "Claude Code", "Anthropic", "kimi-k2.6",
                attempts: [fail("小号", 429, 900, "5 小时额度已用尽，冷却至 16:10"),
                           fail("主号", 429, 1100, "触发限流"),
                           ok("备用号", 3400)],
                ttft: 880, total: 3500, prompt: 11870, cached: 8600, completion: 1204),
            rec(at(14, 29, 47), "ZCode", "OpenAI", "doubao-seed-2.0-code",
                attempts: [ok("主号", 8400)], ttft: 380, total: 8400, prompt: 15320, cached: 12100, completion: 2310),
            rec(at(14, 26, 33), "Claude Code", "Anthropic", "kimi-k2.6",
                attempts: [fail("主号", 429, 1000, "触发限流"),
                           fail("备用号", 429, 950, "触发限流"),
                           fail("小号", 429, 880, "5 小时额度已用尽")],
                total: 2830),
            rec(at(14, 25, 2), "脚本", "OpenAI", "deepseek-v4-pro",
                attempts: [ok("主账户", 1900)], ttft: 380, total: 1900, prompt: 1204, completion: 356, stream: false),
            rec(at(14, 22, 40), "ZCode", "OpenAI", "glm-5.1",
                attempts: [ok("主号", 12100)], ttft: 510, total: 12100, prompt: 22410, cached: 19800, completion: 1870),
            rec(at(14, 20, 15), "Claude Code", "Anthropic", "kimi-k2.6",
                attempts: [ok("备用号", 2000)], ttft: 590, total: 2000, prompt: 13110, cached: 11200, completion: 402),
            rec(at(14, 18, 3), "ZCode", "OpenAI", "doubao-seed-2.0-lite",
                attempts: [ok("主号", 1100)], ttft: 210, total: 1100, prompt: 2410, cached: 1800, completion: 326),
            rec(at(14, 15, 48), "Claude Code", "Anthropic", "kimi-k2.6",
                attempts: [ok("小号", 2300)], ttft: 640, total: 2300, prompt: 10250, cached: 7700, completion: 511),
        ]
    }()
}
