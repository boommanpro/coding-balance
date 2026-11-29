import XCTest
@testable import CodingBalance

final class GatewaySettingsTests: XCTestCase {
    private var suite: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suite = "coding-balance.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testLoadsWithDefaultsWhenNothingIsStored() {
        XCTAssertEqual(GatewaySettings.load(from: defaults), GatewaySettings())
    }

    func testRoundTrip() {
        var settings = GatewaySettings()
        settings.enabled = true
        settings.port = 19000
        settings.strategy = .quota
        settings.sessionAffinity = false
        settings.autoFallback = false
        settings.backoffCapMinutes = 3
        settings.credentialCooldownMinutes = 45
        settings.transientCooldownSeconds = 10
        settings.save(to: defaults)
        XCTAssertEqual(GatewaySettings.load(from: defaults), settings)
    }

    func testValidationClampsOutOfRangeValues() {
        var settings = GatewaySettings()
        settings.port = 80
        settings.backoffCapMinutes = 0
        settings.credentialCooldownMinutes = 2000
        settings.transientCooldownSeconds = 1
        let validated = settings.validated()
        XCTAssertEqual(validated.port, 18790)
        XCTAssertEqual(validated.backoffCapMinutes, 1)
        XCTAssertEqual(validated.credentialCooldownMinutes, 1440)
        XCTAssertEqual(validated.transientCooldownSeconds, 5)

        settings.backoffCapMinutes = 999
        settings.transientCooldownSeconds = 999
        let upper = settings.validated()
        XCTAssertEqual(upper.backoffCapMinutes, 60)
        XCTAssertEqual(upper.transientCooldownSeconds, 300)
    }

    func testHeadlessCommandParsing() {
        let executable = "/Applications/CodingBalance.app/Contents/MacOS/CodingBalance"
        XCTAssertNil(HeadlessCommand.parse([executable]))
        XCTAssertNil(HeadlessCommand.parse([executable, "--unknown"]))
        XCTAssertEqual(HeadlessCommand.parse([executable, "--issue-client-key", "Claude Code"]),
                       .issueClientKey(name: "Claude Code"))
        XCTAssertEqual(HeadlessCommand.parse([executable, "--issue-client-key", "  "]),
                       .issueClientKey(name: "命令行创建"))
        XCTAssertEqual(HeadlessCommand.parse([executable, "--issue-client-key"]),
                       .issueClientKey(name: "命令行创建"))
        XCTAssertEqual(HeadlessCommand.parse([executable, "--register-login-item"]), .registerLoginItem)
        // 只认第一个认识的参数
        XCTAssertEqual(HeadlessCommand.parse([executable, "--register-login-item", "--issue-client-key", "x"]),
                       .registerLoginItem)
    }

    func testClientKeyTokenFormat() {
        let token = GatewayStore.randomToken()
        XCTAssertEqual(token.count, 43, "32 字节 base64url，无填充")
        XCTAssertFalse(token.contains("="))
        XCTAssertFalse(token.contains("+"))
        XCTAssertFalse(token.contains("/"))
        XCTAssertNotEqual(token, GatewayStore.randomToken())
    }

    func testRegistryMatchesOnlyExactTokens() {
        let registry = ClientKeyRegistry()
        XCTAssertNil(registry.match("cbkanything"))
        registry.set([(UUID(), "Claude Code", .full, "cbk_one"), (UUID(), "ZCode", .full, "cbk_two"), (UUID(), "停用", .full, nil)])
        XCTAssertNil(registry.match("cbk_"))
        XCTAssertNil(registry.match("cbk_on"))
        XCTAssertNil(registry.match("cbk_one "))
        XCTAssertNil(registry.match("cbk_TWO"))
        XCTAssertEqual(registry.match("cbk_two")?.name, "ZCode")
        XCTAssertEqual(registry.match("cbk_one")?.name, "Claude Code")
        XCTAssertNil(registry.workbenchTokenValue, "没有登记工作台专用 Key 时为空")
        // 登记工作台专用 Key：匹配结果带上范围；明文单独提供给网页文档注入
        registry.set([(UUID(), "Claude Code", .full, "cbk_one"), (UUID(), "本地工作台", .workbench, "cbk_local")])
        XCTAssertEqual(registry.match("cbk_local")?.scope, .workbench)
        XCTAssertEqual(registry.match("cbk_one")?.scope, .full)
        XCTAssertEqual(registry.workbenchTokenValue, "cbk_local")
    }

    func testDailyUsageAggregates() {
        let accountID = UUID()
        let clientID = UUID()
        var usage = DailyUsage()
        usage.add(RequestRecord(clientKeyID: clientID, client: "c", proto: .openai, model: "m", stream: true,
                                attempts: [RequestAttempt(accountID: accountID, account: "a", status: 200, elapsedMs: 10, note: nil)],
                                ttftMs: 100, totalMs: 900, usage: TokenUsage(input: 10, cached: 4, output: 5)))
        usage.add(RequestRecord(clientKeyID: clientID, client: "c", proto: .openai, model: "m", stream: true,
                                attempts: [RequestAttempt(accountID: accountID, account: "a", status: 429, elapsedMs: 10, note: nil),
                                           RequestAttempt(accountID: accountID, account: "b", status: 200, elapsedMs: 20, note: nil)],
                                ttftMs: 300, totalMs: 1000, usage: nil))
        usage.add(RequestRecord(clientKeyID: clientID, client: "c", proto: .openai, model: "m", stream: true,
                                attempts: [RequestAttempt(accountID: accountID, account: "a", status: 500, elapsedMs: 10, note: nil)],
                                ttftMs: nil, totalMs: 1000, usage: nil, error: "x"))

        XCTAssertEqual(usage.requests, 3)
        XCTAssertEqual(usage.failures, 1)
        XCTAssertEqual(usage.failovers, 1)
        XCTAssertEqual(usage.inputTokens, 10)
        XCTAssertEqual(usage.cachedTokens, 4)
        XCTAssertEqual(usage.medianTTFT, 200)
        XCTAssertEqual(usage.successRate, 200.0 / 3, accuracy: 0.001)
        XCTAssertEqual(usage.byClient[clientID.uuidString], 3)
        XCTAssertEqual(usage.byAccount[accountID.uuidString], 3)
    }

    func testSnippetToolsAreAllCovered() {
        for tool in GatewaySnippetTool.allCases {
            let snippet = GatewaySnippets.snippet(for: tool, baseURL: "http://127.0.0.1:18790", token: "cbk_TESTTOKEN")
            XCTAssertFalse(snippet.isEmpty, tool.rawValue)
            XCTAssertTrue(snippet.contains("127.0.0.1:18790"), tool.rawValue)
            // 工作台打开即用，页面自动带专用 Key，片段里不需要 Key
            XCTAssertEqual(snippet.contains("cbk_TESTTOKEN"), tool != .webStudio, tool.rawValue)
        }
        XCTAssertTrue(GatewaySnippets.snippet(for: .imageMCP, baseURL: "http://127.0.0.1:18790", token: "cbk_T").contains("\"url\": \"http://127.0.0.1:18790/mcp\""))
        XCTAssertTrue(GatewaySnippets.snippet(for: .webStudio, baseURL: "http://127.0.0.1:18790", token: "cbk_T").contains("不需要填写"))
        XCTAssertTrue(GatewaySnippets.snippet(for: .claudeCode, baseURL: "http://127.0.0.1:18790", token: "t").contains("ANTHROPIC_BASE_URL"))
        XCTAssertTrue(GatewaySnippets.snippet(for: .codex, baseURL: "http://127.0.0.1:18790", token: "t").contains("base_url = \"http://127.0.0.1:18790/v1\""))
    }
}

/// 客户端 Key 的读写
final class ClientKeyCodingTests: XCTestCase {
    func testOlderFilesWithoutScopeDecodeAsFullAccess() throws {
        let legacy = #"{"id":"\#(UUID().uuidString)","name":"旧 Key","createdAt":0,"lastUsedAt":null,"enabled":true}"#
        let key = try JSONDecoder().decode(ClientKey.self, from: Data(legacy.utf8))
        XCTAssertEqual(key.name, "旧 Key")
        XCTAssertEqual(key.scope, .full, "scope 字段出现之前保存的 Key 按全部接口可用处理")
        var workbench = ClientKey(name: "本地工作台", scope: .workbench)
        workbench.enabled = false
        let roundTrip = try JSONDecoder().decode(ClientKey.self, from: JSONEncoder().encode(workbench))
        XCTAssertEqual(roundTrip.scope, .workbench)
        XCTAssertEqual(roundTrip.enabled, false)
        XCTAssertEqual(ClientKeyScope(rawValue: "workbench"), .workbench)
    }
}
