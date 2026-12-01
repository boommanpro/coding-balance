import XCTest
@testable import CodingBalance

final class GatewayRouterTests: XCTestCase {
    private let a = makeArkAccount("主号", inferenceKey: "key-a")
    private let b = makeArkAccount("备用号", inferenceKey: "key-b")
    private let c = makeArkAccount("小号", inferenceKey: "key-c")
    private let base = URL(string: "https://upstream.example/api")!

    private let messages = RouteResolver.resolve(path: "/v1/messages")!

    private func snapshot(_ accounts: [Account], balances: [UUID: BalanceSnapshot] = [:],
                          models: [UUID: Set<String>] = [:]) -> GatewayRouter.Snapshot {
        GatewayRouter.Snapshot(accounts: accounts, balances: balances, models: models,
                               endpoints: [.ark: [.anthropic: base, .openai: base], .venice: [.openai: base]])
    }

    private func accounts(in plan: GatewayRouter.Plan) -> [Account] {
        if case .routed(_, _, let candidates) = plan { return candidates.map(\.account) }
        return []
    }

    private func unavailable(_ plan: GatewayRouter.Plan) -> (ProviderKind?, String, Date?)? {
        if case .unavailable(let provider, let message, let retryAfter) = plan { return (provider, message, retryAfter) }
        return nil
    }

    // MARK: 候选与顺序

    func testPriorityFollowsAccountOrderAndCarriesSecret() async {
        let router = GatewayRouter(settings: GatewaySettings())
        let plan = await router.plan(route: messages, model: "m", sessionKey: nil, snapshot: snapshot([a, b, c]))
        XCTAssertEqual(accounts(in: plan).map(\.id), [a.id, b.id, c.id])
        guard case .routed(let provider, let upstreamBase, let candidates) = plan else {
            return XCTFail("应当路由成功")
        }
        XCTAssertEqual(provider, .ark)
        XCTAssertEqual(upstreamBase, base)
        XCTAssertEqual(candidates.map(\.secret), ["key-a", "key-b", "key-c"])
    }

    func testExcludesAccountsThatCannotBeRouted() async {
        let router = GatewayRouter(settings: GatewaySettings())
        let off = makeArkAccount("关闭调度", inferenceKey: "key-off", routing: false)
        let noKey = makeArkAccount("没有推理 Key", inferenceKey: nil)
        let disabled = makeArkAccount("已禁用", inferenceKey: "key-disabled", disabled: true)
        let plan = await router.plan(route: messages, model: "m", sessionKey: nil,
                                     snapshot: snapshot([noKey, a, disabled, off, b]))
        XCTAssertEqual(accounts(in: plan).map(\.id), [a.id, b.id])
    }

    func testUnavailableWhenNothingIsRoutable() async {
        let router = GatewayRouter(settings: GatewaySettings())
        let noKey = makeArkAccount("没有推理 Key", inferenceKey: nil)
        let plan = await router.plan(route: messages, model: "m", sessionKey: nil, snapshot: snapshot([noKey]))
        let result = unavailable(plan)
        XCTAssertEqual(result?.0, .ark)
        XCTAssertTrue(result?.1.contains("没有参与调度的账户") == true)
    }

    func testQuotaStrategyPrefersMostRemainingAndKeepsOrderOnTies() async {
        var settings = GatewaySettings()
        let balances = [a.id: arkBalance(fiveHourRemaining: 30), b.id: arkBalance(fiveHourRemaining: 90),
                        c.id: arkBalance(fiveHourRemaining: 90)]
        settings.strategy = .priority
        let byPriority = await GatewayRouter(settings: settings).plan(route: messages, model: "m", sessionKey: nil, snapshot: snapshot([a, b, c], balances: balances))
        XCTAssertEqual(accounts(in: byPriority).map(\.id), [a.id, b.id, c.id])

        settings.strategy = .quota
        let byQuota = await GatewayRouter(settings: settings).plan(route: messages, model: "m", sessionKey: nil, snapshot: snapshot([a, b, c], balances: balances))
        XCTAssertEqual(accounts(in: byQuota).map(\.id), [b.id, c.id, a.id], "额度多的在前，额度相同的保持账户顺序")
    }

    func testSnapshotExhaustedWindowIsSkippedUntilReset() async {
        let router = GatewayRouter(settings: GatewaySettings())
        let exhausted = arkBalance(fiveHourRemaining: 0, resetIn: 7200)
        let plan = await router.plan(route: messages, model: "m", sessionKey: nil,
                                     snapshot: snapshot([a, b], balances: [a.id: exhausted]))
        XCTAssertEqual(accounts(in: plan).map(\.id), [b.id])

        let all = await router.plan(route: messages, model: "m", sessionKey: nil,
                                    snapshot: snapshot([a], balances: [a.id: exhausted]))
        let result = unavailable(all)
        XCTAssertTrue(result?.1.contains("1 个账户均不可用：1 个5 小时额度已用尽") == true, result?.1 ?? "")
        XCTAssertEqual(result?.2?.timeIntervalSinceNow ?? 0, 7200, accuracy: 5, "恢复时间应取窗口的重置时间")
    }

    func testVeniceExcludesNotConsumableAndEmptyBalance() async {
        let router = GatewayRouter(settings: GatewaySettings())
        let healthy = makeVeniceAccount("主账户", apiKey: "v-1")
        let blocked = makeVeniceAccount("受限", apiKey: "v-2")
        let empty = makeVeniceAccount("没钱", apiKey: "v-3")
        let chat = RouteResolver.resolve(path: "/v1/chat/completions")!
        let plan = await router.plan(route: chat, model: "deepseek-v4-pro", sessionKey: nil, snapshot: snapshot(
            [blocked, empty, healthy],
            balances: [blocked.id: veniceBalance(10, canConsume: false), empty.id: veniceBalance(0)]))
        XCTAssertEqual(accounts(in: plan).map(\.id), [healthy.id])
    }

    func testVeniceDoesNotServeAnthropicRoute() async {
        let router = GatewayRouter(settings: GatewaySettings())
        let venice = makeVeniceAccount("主账户", apiKey: "v-1")
        let plan = await router.plan(route: messages, model: "claude", sessionKey: nil, snapshot: snapshot([venice]))
        let result = unavailable(plan)
        XCTAssertEqual(result?.0, .venice)
        XCTAssertTrue(result?.1.contains("不提供 Anthropic 协议") == true, result?.1 ?? "")
    }

    // MARK: 供应商选择

    func testModelPrefixSelectsProvider() async {
        let router = GatewayRouter(settings: GatewaySettings())
        let venice = makeVeniceAccount("主账户", apiKey: "v-1")
        let plan = await router.plan(route: messages, model: "venice/deepseek-v4-pro", sessionKey: nil,
                                     snapshot: snapshot([a, venice]))
        // 统一入口的 Anthropic 路由被前缀改到 Venice，但 Venice 不提供这个协议
        XCTAssertNotNil(unavailable(plan))

        let chat = RouteResolver.resolve(path: "/v1/chat/completions")!
        let routed = await router.plan(route: chat, model: "venice/deepseek-v4-pro", sessionKey: nil,
                                       snapshot: snapshot([a, venice]))
        XCTAssertEqual(accounts(in: routed).map(\.id), [venice.id])
    }

    func testUnifiedRoutePicksProviderByModelList() async {
        let router = GatewayRouter(settings: GatewaySettings())
        let venice = makeVeniceAccount("主账户", apiKey: "v-1")
        let snap = snapshot([a, venice], models: [venice.id: ["kimi-k2.6"], a.id: ["glm-5.1"]])
        let chat = RouteResolver.resolve(path: "/v1/chat/completions")!

        let known = await router.plan(route: chat, model: "Kimi-K2.6", sessionKey: nil, snapshot: snap)
        XCTAssertEqual(accounts(in: known).map(\.id), [venice.id], "模型名大小写不敏感")

        let unknown = await router.plan(route: chat, model: "brand-new-model", sessionKey: nil, snapshot: snap)
        XCTAssertEqual(accounts(in: unknown).map(\.id), [a.id], "不认识的模型交给第一个供应商，由上游判断")
    }

    // MARK: 失败与冷却

    func testRateLimitUsesWindowResetWhenSnapshotIsExhausted() async {
        let router = GatewayRouter(settings: GatewaySettings())
        let decision = await router.noteFailure(accountID: a.id, model: "m", sessionKey: nil, status: 429, text: "",
                                                balance: arkBalance(fiveHourRemaining: 0, resetIn: 7200))
        XCTAssertTrue(decision.retry)
        XCTAssertEqual(decision.reason, "额度已用尽")
        XCTAssertEqual(decision.cooldownUntil?.timeIntervalSinceNow ?? 0, 7200, accuracy: 5)
    }

    func testRateLimitBacksOffAndIsCapped() async {
        var settings = GatewaySettings()
        settings.backoffCapMinutes = 1
        let router = GatewayRouter(settings: settings)
        let healthy = arkBalance(fiveHourRemaining: 50)
        var expected: [Double] = []
        for level in 1...12 {
            let decision = await router.noteFailure(accountID: a.id, model: "m", sessionKey: nil, status: 429, text: "",
                                                    balance: healthy)
            expected.append(decision.cooldownUntil?.timeIntervalSinceNow ?? 0)
        }
        XCTAssertEqual(expected[0], 2, accuracy: 0.5)
        XCTAssertEqual(expected[1], 4, accuracy: 0.5)
        XCTAssertEqual(expected[2], 8, accuracy: 0.5)
        XCTAssertEqual(expected[11], 60, accuracy: 0.5, "不超过退避上限")
    }

    func testFailureDecisionsByStatus() async {
        var settings = GatewaySettings()
        settings.credentialCooldownMinutes = 20
        settings.transientCooldownSeconds = 15
        let router = GatewayRouter(settings: settings)

        func failure(_ status: Int?, model: String = "m") async -> GatewayRouter.FailureDecision {
            await router.noteFailure(accountID: a.id, model: model, sessionKey: nil, status: status, text: "",
                                     balance: arkBalance(fiveHourRemaining: 50))
        }

        let unauthorized = await failure(401)
        XCTAssertEqual(unauthorized.reason, "凭据无效或受限")
        XCTAssertEqual(unauthorized.cooldownUntil?.timeIntervalSinceNow ?? 0, 20 * 60, accuracy: 2)
        XCTAssertTrue(unauthorized.retry)

        let forbidden = await failure(403)
        XCTAssertEqual(forbidden.reason, "凭据无效或受限")
        let payment = await failure(402)
        XCTAssertEqual(payment.reason, "余额不足")

        let serverError = await failure(503)
        XCTAssertEqual(serverError.reason, "上游故障")
        XCTAssertEqual(serverError.cooldownUntil?.timeIntervalSinceNow ?? 0, 15, accuracy: 2)
        let network = await failure(nil)
        XCTAssertEqual(network.reason, "上游故障")
        XCTAssertTrue(network.retry)

        // 其他 4xx 是请求本身的问题
        for status in [400, 409, 422] {
            let decision = await failure(status)
            XCTAssertFalse(decision.retry, "\(status)")
            XCTAssertNil(decision.cooldownUntil, "\(status)")
        }
    }

    func testNotFoundLocksOnlyThatModel() async {
        let router = GatewayRouter(settings: GatewaySettings())
        _ = await router.noteFailure(accountID: a.id, model: "missing-model", sessionKey: nil, status: 404, text: "", balance: nil)

        let chat = RouteResolver.resolve(path: "/v1/chat/completions")!
        let locked = await router.plan(route: chat, model: "missing-model", sessionKey: nil, snapshot: snapshot([a, b]))
        XCTAssertEqual(accounts(in: locked).map(\.id), [b.id])
        let other = await router.plan(route: chat, model: "kimi-k2.6", sessionKey: nil, snapshot: snapshot([a, b]))
        XCTAssertEqual(accounts(in: other).map(\.id), [a.id, b.id])
    }

    func testNotFoundOnOtherPathsDoesNotLockTheModel() async {
        let router = GatewayRouter(settings: GatewaySettings())
        // 客户端把接口路径拼错了：上游回 404，但请求体里的模型本身没问题，不能锁
        let decision = await router.noteFailure(accountID: a.id, model: "kimi-k2.6", sessionKey: nil, status: 404, text: "",
                                                balance: nil, modelEndpoint: false)
        XCTAssertFalse(decision.retry)
        XCTAssertNil(decision.cooldownUntil)
        XCTAssertEqual(decision.reason, "路径不存在")
        let chat = RouteResolver.resolve(path: "/v1/chat/completions")!
        let plan = await router.plan(route: chat, model: "kimi-k2.6", sessionKey: nil, snapshot: snapshot([a, b]))
        XCTAssertEqual(accounts(in: plan).map(\.id), [a.id, b.id], "模型没有被锁，照常可用")
        let view = await router.runtime(accountIDs: [a.id])
        XCTAssertNil(view[a.id]?.cooldownUntil)
    }

    func testSuccessClearsCooldown() async {
        let router = GatewayRouter(settings: GatewaySettings())
        _ = await router.noteFailure(accountID: a.id, model: "m", sessionKey: nil, status: 500, text: "", balance: nil)
        let chat = RouteResolver.resolve(path: "/v1/chat/completions")!
        let cooling = await router.plan(route: chat, model: "m", sessionKey: nil, snapshot: snapshot([a]))
        XCTAssertEqual(accounts(in: cooling), [])

        await router.noteSuccess(accountID: a.id, model: "m", sessionKey: nil)
        let recovered = await router.plan(route: chat, model: "m", sessionKey: nil, snapshot: snapshot([a]))
        XCTAssertEqual(accounts(in: recovered).map(\.id), [a.id])
    }

    // MARK: 会话粘性

    func testSessionSticksToItsAccountEvenWhenQuotaChanges() async {
        var settings = GatewaySettings()
        settings.strategy = .quota
        let router = GatewayRouter(settings: settings)

        let first = await router.plan(route: messages, model: "m", sessionKey: "s1",
                                      snapshot: snapshot([a, b], balances: [a.id: arkBalance(fiveHourRemaining: 30),
                                                                            b.id: arkBalance(fiveHourRemaining: 90)]))
        XCTAssertEqual(accounts(in: first).map(\.id), [b.id, a.id])

        // 额度反过来了，但这段会话仍然走备用号
        let later = await router.plan(route: messages, model: "m", sessionKey: "s1",
                                      snapshot: snapshot([a, b], balances: [a.id: arkBalance(fiveHourRemaining: 95),
                                                                            b.id: arkBalance(fiveHourRemaining: 5)]))
        XCTAssertEqual(accounts(in: later).map(\.id), [b.id, a.id])

        // 新会话按额度重新选
        let fresh = await router.plan(route: messages, model: "m", sessionKey: "s2",
                                      snapshot: snapshot([a, b], balances: [a.id: arkBalance(fiveHourRemaining: 95),
                                                                            b.id: arkBalance(fiveHourRemaining: 5)]))
        XCTAssertEqual(accounts(in: fresh).map(\.id), [a.id, b.id])
    }

    func testStickyAccountThatFailsReleasesTheSession() async {
        var settings = GatewaySettings()
        settings.strategy = .quota
        let router = GatewayRouter(settings: settings)
        let bound = await router.plan(route: messages, model: "m", sessionKey: "s1",
                                      snapshot: snapshot([a, b], balances: [a.id: arkBalance(fiveHourRemaining: 1),
                                                                            b.id: arkBalance(fiveHourRemaining: 99)]))
        XCTAssertEqual(accounts(in: bound).first?.id, b.id)

        _ = await router.noteFailure(accountID: b.id, model: "m", sessionKey: "s1", status: 429, text: "", balance: nil)
        let afterFailure = await router.plan(route: messages, model: "m", sessionKey: "s1", snapshot: snapshot([a, b]))
        XCTAssertEqual(accounts(in: afterFailure).map(\.id), [a.id], "备用号冷却中，会话改走主号")
    }

    func testAffinityCanBeTurnedOff() async {
        var settings = GatewaySettings()
        settings.strategy = .quota
        settings.sessionAffinity = false
        let router = GatewayRouter(settings: settings)

        let high = snapshot([a, b], balances: [a.id: arkBalance(fiveHourRemaining: 30), b.id: arkBalance(fiveHourRemaining: 90)])
        let low = snapshot([a, b], balances: [a.id: arkBalance(fiveHourRemaining: 95), b.id: arkBalance(fiveHourRemaining: 5)])
        _ = await router.plan(route: messages, model: "m", sessionKey: "s1", snapshot: high)
        let next = await router.plan(route: messages, model: "m", sessionKey: "s1", snapshot: low)
        XCTAssertEqual(accounts(in: next).first?.id, a.id, "关闭粘性后每次都按策略重新选")
    }

    // MARK: 运行状态

    func testRuntimeReportsCooldownAndSessions() async {
        let router = GatewayRouter(settings: GatewaySettings())
        _ = await router.plan(route: messages, model: "m", sessionKey: "s1", snapshot: snapshot([a, b]))
        _ = await router.plan(route: messages, model: "m", sessionKey: "s2", snapshot: snapshot([a, b]))
        _ = await router.noteFailure(accountID: a.id, model: "m", sessionKey: "s1", status: 429, text: "", balance: nil)

        let runtime = await router.runtime(accountIDs: [a.id, b.id])
        XCTAssertNotNil(runtime[a.id]?.cooldownUntil)
        XCTAssertEqual(runtime[a.id]?.reason, "触发限流")
        XCTAssertEqual(runtime[a.id]?.sessions, 1, "失败后 s1 解除了绑定，s2 仍绑在主号上")
        XCTAssertEqual(runtime[b.id]?.sessions, 0)
        XCTAssertNil(runtime[b.id]?.cooldownUntil)
    }
}
