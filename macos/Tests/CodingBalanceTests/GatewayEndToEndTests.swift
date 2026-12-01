import XCTest
@testable import CodingBalance

/// 端到端：客户端 → 网关（真实 HTTP 监听）→ 模拟上游（复用同一个 HTTPServer 实现）
@MainActor
final class GatewayEndToEndTests: XCTestCase {
    private var upstream: MockUpstream!
    private var context: TestContext!
    private var defaults: UserDefaults!
    private var suite: String!
    private var store: GatewayStore!
    private var client: URLSession!
    private var token = ""
    private var directory: URL!
    private var secrets: InMemorySecretStore!

    private static let anthropicStream: [String] = [
        "event: message_start\n",
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"usage\":{\"input_tokens\":4,\"cache_read_input_tokens\":1100,\"cache_creation_input_tokens\":36,\"output_tokens\":1}}}\n\n",
        "event: content_block_delta\n",
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"你好\"}}\n\n",
        "event: message_delta\n",
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":42}}\n\n",
        "event: message_stop\n",
        "data: {\"type\":\"message_stop\"}\n\n",
    ]

    private static let chatStream: [String] = [
        "data: {\"id\":\"c1\",\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\n",
        "data: {\"id\":\"c1\",\"choices\":[],\"usage\":{\"prompt_tokens\":1204,\"completion_tokens\":356,\"prompt_tokens_details\":{\"cached_tokens\":300}}}\n\n",
        "data: [DONE]\n\n",
    ]

    private static let rateLimited = #"{"error":{"type":"rate_limit_error","message":"rate limited, try later"}}"#

    override func setUp() async throws {
        upstream = MockUpstream()
        try await upstream.start()
        context = TestContext()
        context.inferenceEndpoints = upstream.endpoints
        suite = "coding-balance.tests.e2e.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        var settings = GatewaySettings()
        settings.port = 20_000 + Int.random(in: 0...9_000)
        settings.save(to: defaults)
        directory = temporaryDirectory()
        secrets = InMemorySecretStore()
        let verbose = ProcessInfo.processInfo.environment["CB_TEST_LOG"] == "1"
        store = GatewayStore(context: context, secrets: secrets, defaults: defaults,
                            directory: directory, log: { if verbose { print("[gateway] \($0)") } })
        client = URLSession(configuration: .ephemeral)
    }

    override func tearDown() {
        store.stop(status: nil)
        upstream.stop()
        client.invalidateAndCancel()
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    // MARK: 辅助

    private func launch(accounts: [Account], balances: [UUID: BalanceSnapshot] = [:],
                        models: [UUID: Set<String>] = [:]) async throws {
        try prepare(accounts: accounts, balances: balances, models: models)
        store.setEnabled(true)
        // 首次开启会自动生成一把「默认」Key；这里的用例用自己的 Key，先把默认的删掉
        for key in store.clientKeys where key.name == "默认" {
            store.deleteClientKey(key)
        }
        let listening = await waitUntil { self.store.isListening }
        XCTAssertTrue(listening, "网关没有开始监听：\(store.statusMessage ?? "")")
        token = try store.createClientKey(named: "测试")
    }

    /// 设置账户与额度，并确认网关只会连到本机的模拟上游
    private func prepare(accounts: [Account], balances: [UUID: BalanceSnapshot],
                         models: [UUID: Set<String>] = [:]) throws {
        context.accounts = accounts
        context.balances = balances
        context.models = models
        // 保险：网关看到的推理端点必须全部指向本机，测试绝不能碰真实接口。
        // 不满足就直接终止，一个请求都不发
        let endpoints = context.routingSnapshot().endpoints
        var remote = endpoints.values.flatMap { $0.values }.filter { $0.host != "127.0.0.1" }
        remote += context.imageEndpoints.values.filter { $0.host != "127.0.0.1" }
        guard remote.isEmpty else {
            XCTFail("推理端点不是本机地址，测试终止：\(remote)")
            throw TestsReachedRealUpstream()
        }
    }

    func testFirstEnableCreatesUsableDefaultClientKey() async throws {
        try prepare(accounts: [makeArkAccount("主号", inferenceKey: "key-a")], balances: [:])
        store.setEnabled(true)
        await expect { self.store.isListening }
        XCTAssertEqual(store.clientKeys.map(\.name), ["默认", "本地工作台"], "第一次开启时自动生成一把给工具用的 Key，以及一把网页工作台专用的 Key")
        XCTAssertEqual(store.pendingDefaultKeyName, "默认")
        XCTAssertEqual(store.clientKeys.last?.scope, .workbench)

        upstream.reply(.json(status: 200, body: #"{"data":[]}"#), forSecret: "key-a")
        token = try XCTUnwrap(store.clientKeys.first { $0.scope == .full }.flatMap { store.clientKeyValue($0.id) })
        let (status, _, _) = try await send("/v1/models", method: "GET")
        XCTAssertEqual(status, 200, "默认 Key 可以直接使用")

        // 再关再开不会重复生成
        store.setEnabled(false)
        store.setEnabled(true)
        await expect { self.store.isListening }
        XCTAssertEqual(store.clientKeys.map(\.name), ["默认", "本地工作台"], "再关再开不会重复生成")
        store.acknowledgeDefaultKey()
        XCTAssertNil(store.pendingDefaultKeyName)
    }

    private func send(_ path: String, method: String = "POST", body: String? = nil,
                      headers: [String: String] = [:], authorized: Bool = true) async throws -> (Int, Data, [String: String]) {
        var request = URLRequest(url: URL(string: store.baseURL + path)!)
        request.httpMethod = method
        if let body {
            request.httpBody = Data(body.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        // 调用方显式给了鉴权头时以它为准
        if authorized, headers["Authorization"] == nil, headers["x-api-key"] == nil {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await client.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        return (http.statusCode, data, http.allHeaderFields.reduce(into: [:]) { $0["\($1.key)".lowercased()] = "\($1.value)" })
    }

    /// 等到请求记录达到指定条数，超时则断言失败
    private func expectRecords(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async {
        let ok = await waitUntil { self.store.requests.count >= count }
        XCTAssertTrue(ok, "请求记录没有达到 \(count) 条（当前 \(store.requests.count) 条）", file: file, line: line)
    }

    /// 等到条件成立，超时则断言失败
    private func expect(_ message: @autoclosure () -> String = "条件未在时限内成立",
                        file: StaticString = #filePath, line: UInt = #line,
                        _ condition: @MainActor () -> Bool) async {
        let ok = await waitUntil { condition() }
        XCTAssertTrue(ok, message(), file: file, line: line)
    }

    private func chatBody(_ first: String, model: String = "kimi-k2.6", extra: String = "") -> String {
        #"{"model":"\#(model)","stream":false,"messages":[{"role":"system","content":"You are a helpful assistant"},{"role":"user","content":"\#(first)"}\#(extra)]}"#
    }

    private func string(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    private struct TestsReachedRealUpstream: Error {}

    // MARK: 守卫

    /// 命令行 `--issue-client-key` 直接改磁盘上的文件。正在运行的网关要认这把新 Key，不能等重启
    func testClientKeyWrittenOutsideTheAppIsPickedUpWithoutRestart() async throws {
        try await launch(accounts: [makeArkAccount("主号", inferenceKey: "key-a")])
        let external = ClientKey(name: "命令行签发")
        let externalToken = "cbk_external_\(UUID().uuidString)"
        try secrets.writeClientKey(externalToken, id: external.id)
        let file = directory.appendingPathComponent("client-keys.json")
        let (rejected, _, _) = try await send("/v1/models", headers: ["Authorization": "Bearer \(externalToken)"])
        XCTAssertEqual(rejected, 401, "文件还没改，这把 Key 不被认可")
        let data = try JSONEncoder().encode(store.clientKeys + [external])
        try data.write(to: file, options: .atomic)
        store.reloadClientKeysIfChanged()
        XCTAssertEqual(store.clientKeys.last?.id, external.id, "界面上的列表也跟着更新")
        upstream.reply(.json(status: 200, body: #"{"data":[]}"#), forSecret: "key-a")
        let (status, _, _) = try await send("/v1/models", headers: ["Authorization": "Bearer \(externalToken)"])
        XCTAssertEqual(status, 200, "新 Key 不用重启就能用")
        XCTAssertEqual(store.clientKeys.filter { $0.id == external.id }.count, 1)
    }

    func testHealthCheckNeedsNoKey() async throws {
        try await launch(accounts: [makeArkAccount("主号", inferenceKey: "key-a")])
        let (status, data, _) = try await send("/health", method: "GET", authorized: false)
        XCTAssertEqual(status, 200)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(json?["status"] as? String, "ok")
        XCTAssertEqual(json?["accounts"] as? Int, 1)
    }

    func testRejectsMissingOrInvalidClientKey() async throws {
        try await launch(accounts: [makeArkAccount("主号", inferenceKey: "key-a")])
        upstream.reply(.json(status: 200, body: #"{"data":[]}"#), forSecret: "key-a")

        let (missing, missingBody, _) = try await send("/v1/models", method: "GET", authorized: false)
        XCTAssertEqual(missing, 401)
        let missingJSON = try JSONSerialization.jsonObject(with: missingBody) as? [String: Any]
        let missingMessage = (missingJSON?["error"] as? [String: Any])?["message"] as? String
        XCTAssertEqual(missingMessage?.contains("客户端 Key 无效"), true, string(missingBody))

        let (wrong, _, _) = try await send("/v1/models", method: "GET",
                                           headers: ["Authorization": "Bearer cbk_not_a_real_key"])
        XCTAssertEqual(wrong, 401)

        let (health, _, _) = try await send("/health", method: "GET", authorized: false)
        XCTAssertEqual(health, 200)
        XCTAssertTrue(upstream.requests.isEmpty, "没有有效 Key 的请求不应到达上游")
    }

    func testAcceptsClientKeyInXApiKeyHeader() async throws {
        try await launch(accounts: [makeArkAccount("主号", inferenceKey: "key-a")])
        upstream.reply(.json(status: 200, body: #"{"data":[]}"#), forSecret: "key-a")
        // Anthropic SDK 用 x-api-key 传 Key
        let (status, _, _) = try await send("/v1/models", method: "GET",
                                            headers: ["x-api-key": token], authorized: false)
        XCTAssertEqual(status, 200)
    }

    func testDisabledClientKeyIsRejected() async throws {
        try await launch(accounts: [makeArkAccount("主号", inferenceKey: "key-a")])
        let key = try XCTUnwrap(store.clientKeys.first { $0.name == "测试" })
        store.setClientKeyEnabled(key.id, false)
        try await Task.sleep(nanoseconds: 200_000_000)
        let (status, _, _) = try await send("/v1/models", method: "GET")
        XCTAssertEqual(status, 401)
    }

    func testRejectsBrowserOriginAndForeignHost() async throws {
        try await launch(accounts: [makeArkAccount("主号", inferenceKey: "key-a")])
        let port = try XCTUnwrap(store.listenPort)

        // 网页发出的请求带 Origin
        let (status, _, _) = try await send("/health", method: "GET",
                                            headers: ["Origin": "https://evil.example"], authorized: false)
        XCTAssertEqual(status, 403)

        // URLSession 不方便伪造 Host，用原始连接
        for host in ["evil.example", "127.0.0.1.evil.example:\(port)", "localhost.evil.example", ""] {
            let raw = RawClient(port: port)
            try await raw.connect()
            try await raw.send("GET /health HTTP/1.1\r\nHost: \(host)\r\n\r\n")
            let response = await raw.receiveResponse()
            XCTAssertTrue(string(response).contains(" 403 "), "Host=\(host): \(string(response).prefix(40))")
            raw.cancel()
        }

        // 正常的回环 Host 可以通过
        for host in ["127.0.0.1:\(port)", "localhost:\(port)"] {
            let raw = RawClient(port: port)
            try await raw.connect()
            try await raw.send("GET /health HTTP/1.1\r\nHost: \(host)\r\n\r\n")
            let response = await raw.receiveResponse()
            XCTAssertTrue(string(response).contains(" 200 "), "Host=\(host)")
            raw.cancel()
        }
    }

    /// 客户端把接口路径拼进了基础地址，打到上游一个不存在的路径：404 原样返回，
    /// 但不能把请求体里的模型当成不存在锁起来（曾经因此让一个正常模型被锁了 10 分钟）
    func testNotFoundOnWrongPathDoesNotLockTheModel() async throws {
        try await launch(accounts: [makeArkAccount("主号", inferenceKey: "key-a")])
        upstream.reply(.json(status: 404, body: #"{"error":"Not found"}"#),
                       forSecret: "key-a", method: "POST", path: "/chat/completions/chat/completions")
        upstream.reply(.json(status: 200, body: #"{"choices":[]}"#), forSecret: "key-a", method: "POST", path: "/chat/completions")
        let (status, data, _) = try await send("/v1/chat/completions/chat/completions", body: chatBody("hi"))
        XCTAssertEqual(status, 404)
        XCTAssertTrue(string(data).contains("Not found"))
        await expectRecords(1)
        XCTAssertEqual(store.requests.first?.attempts.first?.note, "路径不存在")
        let (ok, _, _) = try await send("/v1/chat/completions", body: chatBody("hi"))
        XCTAssertEqual(ok, 200, "同一个模型随后照常可用")
    }

    func testUnknownRouteIs404() async throws {
        try await launch(accounts: [makeArkAccount("主号", inferenceKey: "key-a")])
        let (status, data, _) = try await send("/v1beta/models", method: "GET")
        XCTAssertEqual(status, 404)
        XCTAssertTrue(string(data).contains("接口不存在"))
    }

    // MARK: 透传

    func testForwardsAnthropicStreamAndReplacesCredentials() async throws {
        let account = makeArkAccount("主号", inferenceKey: "key-a")
        try await launch(accounts: [account])
        upstream.reply(.sse(events: Self.anthropicStream, intervalMs: 30), forSecret: "key-a")

        let body = #"{"model":"kimi-k2.6","max_tokens":64,"stream":true,"system":"Be brief","messages":[{"role":"user","content":"hi"}]}"#
        let (status, data, headers) = try await send("/v1/messages", body: body, headers: ["x-api-key": token, "anthropic-version": "2023-06-01", "x-trace": "t-1"])
        XCTAssertEqual(status, 200)
        XCTAssertEqual(string(data), Self.anthropicStream.joined())
        XCTAssertEqual(headers["content-type"], "text/event-stream")
        await expectRecords(1)

        let seen = try XCTUnwrap(upstream.requests.first)
        XCTAssertEqual(seen.method, "POST")
        XCTAssertEqual(seen.target, "/v1/messages")
        // 客户端的 Key 被换成上游的真实凭据，客户端自带的鉴权头不外泄
        XCTAssertEqual(seen.headers["authorization"], "Bearer key-a")
        XCTAssertNil(seen.headers["x-api-key"])
        XCTAssertEqual(seen.headers["accept-encoding"], "identity")
        XCTAssertEqual(seen.headers["anthropic-version"], "2023-06-01")
        XCTAssertEqual(seen.headers["x-trace"], "t-1")
        XCTAssertEqual(seen.headers["content-type"], "application/json")
        XCTAssertEqual(string(seen.body), body, "请求体原样透传")

        let record = try XCTUnwrap(store.requests.first)
        XCTAssertEqual(record.status, 200)
        XCTAssertEqual(record.client, "测试")
        XCTAssertEqual(record.model, "kimi-k2.6")
        XCTAssertTrue(record.stream)
        XCTAssertTrue(record.isFailover == false)
        XCTAssertEqual(record.usage, TokenUsage(input: 1140, cached: 1100, output: 42))
        XCTAssertNotNil(record.ttftMs)
        XCTAssertNotNil(record.ttftMs.map { $0 <= record.totalMs } ?? false)
        XCTAssertEqual(store.today.requests, 1)
        XCTAssertEqual(store.today.failures, 0)
        let testKey = try XCTUnwrap(store.clientKeys.first { $0.name == "测试" })
        XCTAssertEqual(store.requestsToday(for: testKey.id), 1)
        XCTAssertEqual(testKey.lastUsedAt, record.time)
    }

    func testForwardsOpenAIChatAndStripsClientKey() async throws {
        let account = makeArkAccount("主号", inferenceKey: "key-a")
        try await launch(accounts: [account])
        upstream.reply(.sse(events: Self.chatStream, intervalMs: 0), forSecret: "key-a")

        let (status, data, _) = try await send("/v1/chat/completions", body: chatBody("hello"),
                                               headers: ["Authorization": "Bearer \(token)"])
        XCTAssertEqual(status, 200)
        XCTAssertEqual(string(data), Self.chatStream.joined())
        await expectRecords(1)
        let seen = try XCTUnwrap(upstream.requests.first)
        XCTAssertEqual(seen.target, "/chat/completions", "入口的 /v1 被去掉，由上游基础地址补回")
        XCTAssertEqual(seen.headers["authorization"], "Bearer key-a")
        XCTAssertEqual(store.requests.first?.usage, TokenUsage(input: 1204, cached: 300, output: 356))
    }

    func testForwardsLargeBodiesIntact() async throws {
        try await launch(accounts: [makeArkAccount("主号", inferenceKey: "key-a")])
        upstream.reply(.json(status: 200, body: #"{"ok":true}"#), forSecret: "key-a")
        let filler = String(repeating: "a", count: 600_000)
        let body = #"{"model":"kimi-k2.6","messages":[{"role":"user","content":"\#(filler)"}]}"#
        let (status, data, _) = try await send("/v1/chat/completions", body: body)
        XCTAssertEqual(status, 200)
        XCTAssertEqual(string(data), #"{"ok":true}"#)
        XCTAssertEqual(upstream.requests.first?.body, Data(body.utf8))
    }

    func testKeepsConnectionAliveForSequentialRequests() async throws {
        try await launch(accounts: [makeArkAccount("主号", inferenceKey: "key-a")])
        upstream.reply(.json(status: 200, body: #"{"data":[{"id":"m"}]}"#), forSecret: "key-a")
        let port = try XCTUnwrap(store.listenPort)
        let raw = RawClient(port: port)
        try await raw.connect()
        for _ in 0..<3 {
            try await raw.send("GET /v1/models HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\n\r\n")
            let response = await raw.receiveResponse()
            XCTAssertTrue(string(response).contains(" 200 "), string(response).prefix(60).description)
            XCTAssertTrue(string(response).contains("Connection: keep-alive") || string(response).contains("connection: keep-alive"))
        }
        raw.cancel()
        XCTAssertEqual(upstream.requests.count, 3)
    }

    /// 客户端把请求头和大请求体一次性发出：第一个读就超过请求头上限，但请求头本身很小，不能当成 431。
    /// 用裸连接一次写完，保证头和体落在同一批数据里
    func testLargeBodyArrivingWithHeadIsNotRejected() async throws {
        try await launch(accounts: [makeArkAccount("主号", inferenceKey: "key-a")])
        upstream.reply(.json(status: 200, body: #"{"ok":true}"#), forSecret: "key-a")
        let port = try XCTUnwrap(store.listenPort)
        let filler = String(repeating: "a", count: 400_000)
        let body = #"{"model":"m","messages":[{"role":"user","content":"\#(filler)"}]}"#
        let raw = RawClient(port: port)
        defer { raw.cancel() }
        try await raw.connect()
        try await raw.send("POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\n"
                           + "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n" + body)
        let response = await raw.receiveResponse()
        XCTAssertTrue(string(response).contains(" 200 "), string(response).prefix(80).description)
        XCTAssertEqual(upstream.requests.first?.body, Data(body.utf8))
    }

    func testHandlesExpectContinue() async throws {
        try await launch(accounts: [makeArkAccount("主号", inferenceKey: "key-a")])
        upstream.reply(.json(status: 200, body: #"{"ok":true}"#), forSecret: "key-a")
        let port = try XCTUnwrap(store.listenPort)
        let body = chatBody("hi")
        let raw = RawClient(port: port)
        try await raw.connect()
        try await raw.send("POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\n"
                           + "Content-Type: application/json\r\nExpect: 100-continue\r\nContent-Length: \(body.utf8.count)\r\n\r\n")
        let interim = await raw.readChunk()
        XCTAssertEqual(string(interim ?? Data()), "HTTP/1.1 100 Continue\r\n\r\n")
        try await raw.send(body)
        let response = await raw.receiveResponse()
        XCTAssertTrue(string(response).contains(" 200 "), string(response).prefix(80).description)
        raw.cancel()
    }

    func testRejectsChunkedRequestBody() async throws {
        try await launch(accounts: [makeArkAccount("主号", inferenceKey: "key-a")])
        let port = try XCTUnwrap(store.listenPort)
        let raw = RawClient(port: port)
        try await raw.connect()
        try await raw.send("POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\n"
                           + "Transfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n")
        let response = await raw.receiveResponse()
        XCTAssertTrue(string(response).contains(" 501 "), string(response).prefix(80).description)
        XCTAssertTrue(upstream.requests.isEmpty)
        raw.cancel()
    }

    func testRejectsOversizedHeader() async throws {
        try await launch(accounts: [makeArkAccount("主号", inferenceKey: "key-a")])
        let port = try XCTUnwrap(store.listenPort)
        let raw = RawClient(port: port)
        try await raw.connect()
        try await raw.send("GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Big: \(String(repeating: "x", count: 40_000))\r\n\r\n")
        let response = await raw.receiveResponse()
        XCTAssertTrue(string(response).contains(" 431 "), string(response).prefix(80).description)
        raw.cancel()
    }

    /// 客户端连接池回收空闲的 keep-alive 连接时会半关闭写端。网关读到对端关闭后要随之断开；
    /// 否则每条被回收的连接都留下一个不关闭的套接字，累积到文件描述符耗尽后网关就无法再接受连接
    func testClosesIdleConnectionWhenClientCloses() async throws {
        try await launch(accounts: [makeArkAccount("主号", inferenceKey: "key-a")])
        let port = try XCTUnwrap(store.listenPort)
        let raw = RawClient(port: port)
        defer { raw.cancel() }
        try await raw.connect()
        try await raw.send("GET /health HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n")
        let response = await raw.receiveResponse()
        XCTAssertTrue(string(response).contains(" 200 "), string(response).prefix(60).description)

        raw.closeWrite()
        let closed = await raw.waitForClose()
        XCTAssertTrue(closed, "客户端已关闭，网关没有关闭自己这一端")
    }

    /// 回过错误响应的连接不会复用，网关回完必须断开
    func testClosesConnectionAfterErrorResponse() async throws {
        try await launch(accounts: [makeArkAccount("主号", inferenceKey: "key-a")])
        let port = try XCTUnwrap(store.listenPort)
        let raw = RawClient(port: port)
        defer { raw.cancel() }
        try await raw.connect()
        try await raw.send("POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\n"
                           + "Transfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n")
        let response = await raw.receiveResponse()
        XCTAssertTrue(string(response).contains(" 501 "), string(response).prefix(80).description)
        let closed = await raw.waitForClose()
        XCTAssertTrue(closed, "回完错误响应后网关没有断开连接")
    }

    // MARK: 路由

    func testModelPrefixRoutesToThatProviderAndIsStrippedFromBody() async throws {
        let ark = makeArkAccount("主号", inferenceKey: "key-a")
        let venice = makeVeniceAccount("主账户", apiKey: "venice-key")
        try await launch(accounts: [ark, venice])
        upstream.reply(.json(status: 200, body: #"{"provider":"ark"}"#), forSecret: "key-a")
        upstream.reply(.json(status: 200, body: #"{"provider":"venice"}"#), forSecret: "venice-key")

        let (status, data, _) = try await send("/v1/chat/completions", body: chatBody("hi", model: "venice/deepseek-v4-pro"))
        XCTAssertEqual(status, 200)
        XCTAssertEqual(string(data), #"{"provider":"venice"}"#)
        await expectRecords(1)
        let seen = try XCTUnwrap(upstream.requests.first)
        XCTAssertEqual(seen.headers["authorization"], "Bearer venice-key")
        let forwarded = try JSONSerialization.jsonObject(with: seen.body) as? [String: Any]
        XCTAssertEqual(forwarded?["model"] as? String, "deepseek-v4-pro", "上游收到的模型名不应带供应商前缀")
        XCTAssertEqual(store.requests.first?.model, "venice/deepseek-v4-pro", "记录里保留客户端写的原名")
    }

    func testUnifiedRoutePicksProviderByModelAndFallsBackToFirst() async throws {
        let ark = makeArkAccount("主号", inferenceKey: "key-a")
        let venice = makeVeniceAccount("主账户", apiKey: "venice-key")
        try await launch(accounts: [ark, venice], models: [venice.id: ["deepseek-v4-pro"]])
        upstream.reply(.json(status: 200, body: #"{"provider":"ark"}"#), forSecret: "key-a")
        upstream.reply(.json(status: 200, body: #"{"provider":"venice"}"#), forSecret: "venice-key")

        let (_, veniceBody, _) = try await send("/v1/chat/completions", body: chatBody("hi", model: "deepseek-v4-pro"))
        XCTAssertEqual(string(veniceBody), #"{"provider":"venice"}"#, "模型属于 Venice 的模型列表")

        let (_, arkBody, _) = try await send("/v1/chat/completions", body: chatBody("hi", model: "never-seen-model"))
        XCTAssertEqual(string(arkBody), #"{"provider":"ark"}"#, "不认识的模型交给排在前面的供应商")
    }

    func testExplicitProviderPath() async throws {
        let venice = makeVeniceAccount("主账户", apiKey: "venice-key")
        try await launch(accounts: [venice])
        upstream.reply(.json(status: 200, body: #"{"provider":"venice"}"#), forSecret: "venice-key")
        let (status, data, _) = try await send("/venice/v1/chat/completions", body: chatBody("hi", model: "whatever"))
        XCTAssertEqual(status, 200)
        XCTAssertEqual(string(data), #"{"provider":"venice"}"#)
        XCTAssertEqual(upstream.requests.first?.target, "/chat/completions")
    }

    func testNoAccountForAnthropicProtocol() async throws {
        try await launch(accounts: [makeVeniceAccount("主账户", apiKey: "venice-key")])
        let (status, data, _) = try await send("/v1/messages", body: #"{"model":"x","max_tokens":1,"messages":[]}"#)
        XCTAssertEqual(status, 503)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let error = try XCTUnwrap(json?["error"] as? [String: Any])
        XCTAssertEqual(error["type"] as? String, "overloaded_error")
        XCTAssertTrue((error["message"] as? String ?? "").contains("不提供 Anthropic 协议"))
        XCTAssertTrue(upstream.requests.isEmpty)
    }

    // MARK: 失败转移

    func testFailsOverToNextAccountOnRateLimitThenStaysThere() async throws {
        let a = makeArkAccount("主号", inferenceKey: "key-a")
        let b = makeArkAccount("备用号", inferenceKey: "key-b")
        try await launch(accounts: [a, b], balances: [a.id: arkBalance(fiveHourRemaining: 20), b.id: arkBalance(fiveHourRemaining: 80)])
        upstream.reply(.json(status: 429, body: Self.rateLimited), forSecret: "key-a")
        upstream.reply(.sse(events: Self.chatStream, intervalMs: 0), forSecret: "key-b")

        let (status, data, _) = try await send("/v1/chat/completions", body: chatBody("first question"))
        XCTAssertEqual(status, 200, "客户端看不到 429")
        XCTAssertEqual(string(data), Self.chatStream.joined())
        await expectRecords(1)

        let record = try XCTUnwrap(store.requests.first)
        XCTAssertTrue(record.isFailover)
        XCTAssertEqual(record.attempts.map(\.account), ["主号", "备用号"])
        XCTAssertEqual(record.attempts.map(\.status), [429, 200])
        XCTAssertEqual(record.attempts.first?.note, "触发限流")
        XCTAssertEqual(context.refreshedAccountIDs, [a.id], "收到 429 后立即刷新该账户的额度")
        XCTAssertEqual(store.today.failovers, 1)
        XCTAssertEqual(store.today.failures, 0)
        if case .cooling(_, let reason) = store.poolStatus(for: a) {
            XCTAssertEqual(reason, "触发限流")
        } else {
            XCTFail("主号应处于冷却：\(store.poolStatus(for: a))")
        }
        await expect("主号应进入冷却") { self.store.runtime[a.id]?.cooldownUntil != nil }

        // 同一段会话继续走备用号；主号冷却中，不再被尝试
        _ = try await send("/v1/chat/completions", body: chatBody("first question", extra: ",{\"role\":\"assistant\",\"content\":\"a\"},{\"role\":\"user\",\"content\":\"more\"}"))
        await expectRecords(2)
        XCTAssertEqual(upstream.requests.map { $0.headers["authorization"] }, ["Bearer key-a", "Bearer key-b", "Bearer key-b"])
        XCTAssertEqual(store.requests.first?.attempts.map(\.account), ["备用号"])
    }

    func testPassesLastUpstreamErrorWhenEveryAccountFailsThenReturns503() async throws {
        let a = makeArkAccount("主号", inferenceKey: "key-a")
        let b = makeArkAccount("备用号", inferenceKey: "key-b")
        try await launch(accounts: [a, b])
        upstream.reply(.json(status: 429, body: Self.rateLimited), forSecret: "key-a")
        upstream.reply(.json(status: 429, body: #"{"error":{"message":"backup is limited too"}}"#), forSecret: "key-b")

        // 第一轮：两个账户都试过，把最后一个上游错误原样交给客户端
        let (status, data, headers) = try await send("/v1/chat/completions", body: chatBody("hi"))
        XCTAssertEqual(status, 429)
        XCTAssertEqual(string(data), #"{"error":{"message":"backup is limited too"}}"#)
        XCTAssertEqual(headers["content-type"], "application/json")
        await expectRecords(1)
        XCTAssertEqual(store.requests.first?.attempts.count, 2)
        XCTAssertEqual(store.today.failures, 1)

        // 第二轮：两个账户都在冷却，直接 503，并说明原因
        let (later, laterBody, _) = try await send("/v1/chat/completions", body: chatBody("another conversation"))
        XCTAssertEqual(later, 503)
        let message = string(laterBody)
        XCTAssertTrue(message.contains("2 个账户均不可用"), message)
        XCTAssertTrue(message.contains("最早"), message)
        await expectRecords(2)
        XCTAssertEqual(upstream.requests.count, 2, "全部冷却时不应再打上游")
        XCTAssertEqual(store.requests.first?.attempts.count, 0)
    }

    func testAutoFallbackOffReturnsFirstErrorWithoutTryingOthers() async throws {
        let a = makeArkAccount("主号", inferenceKey: "key-a")
        let b = makeArkAccount("备用号", inferenceKey: "key-b")
        try await launch(accounts: [a, b])
        store.update { $0.autoFallback = false }
        try await Task.sleep(nanoseconds: 150_000_000)
        upstream.reply(.json(status: 429, body: Self.rateLimited), forSecret: "key-a")
        upstream.reply(.json(status: 200, body: #"{"ok":true}"#), forSecret: "key-b")

        let (status, data, _) = try await send("/v1/chat/completions", body: chatBody("hi"))
        XCTAssertEqual(status, 429)
        XCTAssertEqual(string(data), Self.rateLimited)
        await expectRecords(1)
        XCTAssertEqual(upstream.requests.count, 1)
    }

    func testRequestErrorsArePassedThroughWithoutCooldown() async throws {
        let account = makeArkAccount("主号", inferenceKey: "key-a")
        try await launch(accounts: [account, makeArkAccount("备用号", inferenceKey: "key-b")])
        let badRequest = #"{"error":{"type":"invalid_request_error","message":"max_tokens is required"}}"#
        upstream.reply(.json(status: 400, body: badRequest), forSecret: "key-a")
        upstream.reply(.json(status: 200, body: #"{"ok":true}"#), forSecret: "key-b")

        let (status, data, _) = try await send("/v1/messages", body: #"{"model":"kimi-k2.6","messages":[]}"#)
        XCTAssertEqual(status, 400, "请求本身的问题不转移")
        XCTAssertEqual(string(data), badRequest)
        await expectRecords(1)
        XCTAssertEqual(upstream.requests.count, 1)
        XCTAssertEqual(store.poolStatus(for: account), .ready, "400 不应让账户进入冷却")
    }

    func testUpstreamErrorBodyEchoingTheSecretIsRedactedInLogs() async throws {
        let account = makeArkAccount("主号", inferenceKey: "key-a")
        try await launch(accounts: [account])
        upstream.reply(.json(status: 401, body: #"{"error":"the key key-a is not valid"}"#), forSecret: "key-a")
        _ = try await send("/v1/chat/completions", body: chatBody("hi"))
        await expectRecords(1)
        let error = try XCTUnwrap(store.requests.first?.error)
        XCTAssertFalse(error.contains("key-a"), "请求记录里不应出现凭据：\(error)")
        XCTAssertTrue(error.contains("••••"))
        // 上游的响应体原样交给客户端（它是发给这个客户端的），但账户被标为凭据异常并冷却
        await expect("凭据错误的账户应进入冷却") {
            self.store.runtime[account.id]?.reason == "凭据无效或受限"
                && self.store.runtime[account.id]?.cooldownUntil != nil
        }
    }

    func testNetworkFailureReturns502AndCoolsAccount() async throws {
        let dead = URL(string: "http://127.0.0.1:9/v1")!
        context.inferenceEndpoints = [.venice: [.openai: dead]]
        let venice = makeVeniceAccount("主账户", apiKey: "venice-key")
        try await launch(accounts: [venice])
        let (status, data, _) = try await send("/venice/v1/chat/completions", body: chatBody("hi"))
        XCTAssertEqual(status, 502)
        XCTAssertTrue(string(data).contains("上游连接失败"), string(data))
        await expectRecords(1)
        let record = try XCTUnwrap(store.requests.first)
        XCTAssertNil(record.attempts.first?.status)
        XCTAssertEqual(record.attempts.first?.note, "上游故障")
        await expect("连不上上游的账户应进入冷却") { self.store.runtime[venice.id]?.reason == "上游故障" }
    }

    // MARK: 会话粘性与策略

    func testSessionSticksToOneAccountWhileQuotaChanges() async throws {
        let a = makeArkAccount("主号", inferenceKey: "key-a")
        let b = makeArkAccount("备用号", inferenceKey: "key-b")
        try await launch(accounts: [a, b], balances: [a.id: arkBalance(fiveHourRemaining: 30), b.id: arkBalance(fiveHourRemaining: 90)])
        store.update { $0.strategy = .quota }
        try await Task.sleep(nanoseconds: 150_000_000)
        upstream.reply(.json(status: 200, body: #"{"ok":1}"#), forSecret: "key-a")
        upstream.reply(.json(status: 200, body: #"{"ok":1}"#), forSecret: "key-b")

        _ = try await send("/v1/chat/completions", body: chatBody("first question"))
        await expectRecords(1)
        XCTAssertEqual(store.requests.first?.finalAccount, "备用号", "额度优先：新会话分给剩余额度最多的账户")

        // 额度反过来，但同一段会话仍走备用号
        context.balances = [a.id: arkBalance(fiveHourRemaining: 95), b.id: arkBalance(fiveHourRemaining: 5)]
        _ = try await send("/v1/chat/completions", body: chatBody("first question", extra: ",{\"role\":\"assistant\",\"content\":\"a\"},{\"role\":\"user\",\"content\":\"next\"}"))
        await expectRecords(2)
        XCTAssertEqual(store.requests.first?.finalAccount, "备用号")

        _ = try await send("/v1/chat/completions", body: chatBody("a brand new conversation"))
        await expectRecords(3)
        XCTAssertEqual(store.requests.first?.finalAccount, "主号", "新会话按当前额度重新选")
        XCTAssertEqual(store.runtime[b.id]?.sessions, 1)
        XCTAssertEqual(store.poolStatus(for: b), .serving(sessions: 1))
    }

    func testExhaustedAccountIsSkippedWithoutBeingTried() async throws {
        let a = makeArkAccount("主号", inferenceKey: "key-a")
        let b = makeArkAccount("备用号", inferenceKey: "key-b")
        try await launch(accounts: [a, b], balances: [a.id: arkBalance(fiveHourRemaining: 0, resetIn: 7200)])
        upstream.reply(.json(status: 200, body: #"{"ok":true}"#), forSecret: "key-b")
        let (status, _, _) = try await send("/v1/chat/completions", body: chatBody("hi"))
        XCTAssertEqual(status, 200)
        await expectRecords(1)
        XCTAssertEqual(upstream.requests.map { $0.headers["authorization"] }, ["Bearer key-b"], "快照显示额度用尽的账户不再被尝试")
        XCTAssertEqual(store.requests.first?.isFailover, false)
    }

    func testAccountsNotParticipatingAreNeverTried() async throws {
        let noKey = makeArkAccount("仅监控", inferenceKey: nil)
        let off = makeArkAccount("关闭调度", inferenceKey: "key-off", routing: false)
        let disabled = makeArkAccount("已禁用", inferenceKey: "key-disabled", disabled: true)
        let ok = makeArkAccount("可用", inferenceKey: "key-ok")
        try await launch(accounts: [noKey, off, disabled, ok])
        upstream.reply(.json(status: 200, body: #"{"ok":true}"#), forSecret: "key-ok")
        _ = try await send("/v1/chat/completions", body: chatBody("hi"))
        await expectRecords(1)
        XCTAssertEqual(upstream.requests.map { $0.headers["authorization"] }, ["Bearer key-ok"])
        XCTAssertEqual(store.poolStatus(for: noKey), .excluded(reason: "未配置推理 Key"))
        XCTAssertEqual(store.poolStatus(for: off), .excluded(reason: "已关闭调度"))
        XCTAssertEqual(store.poolStatus(for: disabled), .excluded(reason: "已禁用"))
        XCTAssertEqual(store.routableAccountCount, 1)
    }

    // MARK: 取消与生命周期

    func testClientDisconnectCancelsUpstreamRequest() async throws {
        try await launch(accounts: [makeArkAccount("主号", inferenceKey: "key-a")])
        upstream.reply(.hang(seconds: 30), forSecret: "key-a")
        let port = try XCTUnwrap(store.listenPort)
        let body = chatBody("hi")

        let raw = RawClient(port: port)
        try await raw.connect()
        try await raw.send("POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\n"
                           + "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
        let first = await raw.readChunk()
        XCTAssertTrue(string(first ?? Data()).contains(" 200 "), "应先收到响应头")

        let started = await waitUntil { self.upstream.activeHandlers == 1 }
        XCTAssertTrue(started, "上游应已开始处理")
        raw.cancel()
        let cancelled = await waitUntil { self.upstream.activeHandlers == 0 }
        XCTAssertTrue(cancelled, "客户端断开后，网关应取消上游请求")
        let recorded = await waitUntil { self.store.requests.first?.cancelled == true }
        XCTAssertTrue(recorded, "请求应记为已取消")
    }

    func testStopClosesListenerAndStartReopens() async throws {
        try await launch(accounts: [makeArkAccount("主号", inferenceKey: "key-a")])
        XCTAssertTrue(store.isListening)
        XCTAssertTrue(store.settings.enabled)
        let port = try XCTUnwrap(store.listenPort)

        store.setEnabled(false)
        XCTAssertFalse(store.isListening)
        XCTAssertFalse(store.settings.enabled)
        XCTAssertEqual(store.runtime, [:])
        var open = true
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, open {
            open = await probe(port: port)
        }
        XCTAssertFalse(open, "关闭后不应再接受连接")

        store.setEnabled(true)
        let reopened = await waitUntil { self.store.isListening }
        XCTAssertTrue(reopened, store.statusMessage ?? "")
        let (status, _, _) = try await send("/health", method: "GET", authorized: false)
        XCTAssertEqual(status, 200)
    }

    func testFallsBackToNextPortWhenConfiguredPortIsTaken() async throws {
        let blocker = HTTPServer { _, writer in
            try? await writer.respond(status: 200, headers: [], framing: .contentLength(0))
            try? await writer.finish()
            return true
        }
        let taken = try await blocker.start(port: 20_000 + Int.random(in: 0...9_000), attempts: 1) { _ in }
        defer { blocker.stop() }

        var settings = GatewaySettings.load(from: defaults)
        settings.port = taken
        settings.save(to: defaults)
        store = GatewayStore(context: context, secrets: secrets, defaults: defaults,
                             directory: directory, log: { _ in })
        try await launch(accounts: [makeArkAccount("主号", inferenceKey: "key-a")])

        XCTAssertEqual(store.listenPort, taken + 1)
        XCTAssertEqual(store.statusMessage, "端口 \(taken) 被占用，已改用 \(taken + 1)")
        XCTAssertTrue(store.baseURL.hasSuffix(":\(taken + 1)"))
        let (status, _, _) = try await send("/health", method: "GET", authorized: false)
        XCTAssertEqual(status, 200)
    }

    func testUsageAndClientKeysArePersistedAndReloaded() async throws {
        let account = makeArkAccount("主号", inferenceKey: "key-a")
        try await launch(accounts: [account])
        upstream.reply(.json(status: 200, body: #"{"usage":{"prompt_tokens":10,"completion_tokens":2}}"#), forSecret: "key-a")
        _ = try await send("/v1/chat/completions", body: chatBody("hi"))
        await expectRecords(1)
        store.applicationWillTerminate()

        let reloaded = GatewayStore(context: context, secrets: secrets, defaults: defaults,
                                    directory: directory, log: { _ in })
        XCTAssertEqual(reloaded.clientKeys.map(\.name), ["本地工作台", "测试"])
        let reloadedTestKey = try XCTUnwrap(reloaded.clientKeys.first { $0.name == "测试" })
        XCTAssertEqual(reloaded.today.requests, 1)
        XCTAssertEqual(reloaded.today.inputTokens, 10)
        XCTAssertEqual(reloaded.today.outputTokens, 2)
        XCTAssertEqual(reloaded.requestsToday(for: reloadedTestKey.id), 1)
        XCTAssertEqual(reloaded.clientKeyValue(reloadedTestKey.id), token, "Key 本体从钥匙串读回")
        let reloadedWorkbenchKey = try XCTUnwrap(reloaded.clientKeys.first { $0.scope == .workbench })
        XCTAssertEqual(reloaded.clientKeyValue(reloadedWorkbenchKey.id)?.hasPrefix("cbk_"), true, "工作台专用 Key 的明文也在钥匙串里")
        reloaded.stop(status: nil)
    }

    /// 探测端口是否还在监听
    private func probe(port: Int? = nil) async -> Bool {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port ?? store.listenPort ?? store.settings.port)/health")!)
        request.timeoutInterval = 1
        do {
            _ = try await client.data(for: request)
            return true
        } catch {
            return false
        }
    }
}
