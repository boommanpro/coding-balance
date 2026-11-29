import Foundation
import Combine

/// 网关状态（设计稿原型：仅承载展示数据）
@MainActor
final class GatewayStore: ObservableObject {
    /// 网关总开关
    @Published var enabled = true
    @Published var port = 18790
    @Published var strategy: RoutingStrategy = .priority
    /// 同一会话固定走同一账户
    @Published var sessionAffinity = true
    /// 账户出错时换下一个账户重试
    @Published var autoFallback = true
    @Published var backoffCapMinutes = 5
    @Published var credentialCooldownMinutes = 30
    @Published var transientCooldownSeconds = 30
    @Published var launchGatewayAtLogin = false
    @Published var startedAt = DesignMocks.now.addingTimeInterval(-5 * 3600 - 20 * 60)

    @Published var runtime: [UUID: AccountRuntime] = [
        DesignMocks.main: AccountRuntime(status: .serving(sessions: 2), todayRequests: 142),
        DesignMocks.spare: AccountRuntime(status: .ready, todayRequests: 38),
        DesignMocks.small: AccountRuntime(status: .cooling(until: DesignMocks.now.addingTimeInterval(5 * 60),
                                                           reason: "触发限流"), todayRequests: 6),
        DesignMocks.work: AccountRuntime(status: .excluded(reason: "未配置推理 Key · 仅监控")),
        DesignMocks.venice: AccountRuntime(status: .ready, todayRequests: 12),
    ]
    @Published var today = TodayStats(requests: 186, failures: 1, failovers: 5)
    @Published var clientKeys = DesignMocks.clientKeys
    @Published var requests = DesignMocks.requests

    var address: String { "127.0.0.1:\(port)" }
    var baseURL: String { "http://\(address)" }
}
