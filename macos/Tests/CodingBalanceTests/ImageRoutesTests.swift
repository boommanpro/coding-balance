import XCTest
@testable import CodingBalance

/// 端到端：生图的各个入口经真实网关到模拟上游。
/// Venice 走它自己的适配器；另有一家只会说 OpenAI 形状的供应商（挂在方舟名下），
/// 用来证明换供应商时入口、工具、记录都不用改
@MainActor
final class ImageRoutesTests: XCTestCase {
    private var upstream: MockUpstream!
    private var context: TestContext!
    private var defaults: UserDefaults!
    private var suite: String!
    private var store: GatewayStore!
    private var client: URLSession!
    private var token = ""
    private var directory: URL!
    private var web: URL!

    override func setUp() async throws {
        upstream = MockUpstream()
        try await upstream.start()
        context = TestContext()
        context.inferenceEndpoints = upstream.endpoints
        context.imageEndpoints = [.venice: upstream.baseURL, .ark: upstream.baseURL]
        suite = "coding-balance.tests.images.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        var settings = GatewaySettings()
        settings.port = 20_000 + Int.random(in: 0...9_000)
        settings.save(to: defaults)
        directory = temporaryDirectory()
        web = temporaryDirectory()
        // 带占位符的工作台文档：网关返回时把占位符换成工作台专用 Key
        try "<!doctype html><html><head><meta name=\"coding-balance-key\" content=\"__CB_CLIENT_KEY__\"></head><body>studio</body></html>"
            .write(to: web.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        let verbose = ProcessInfo.processInfo.environment["CB_TEST_LOG"] == "1"
        store = GatewayStore(context: context, secrets: InMemorySecretStore(), defaults: defaults,
                            directory: directory, webRoot: web, log: { if verbose { print("[gateway] \($0)") } })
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

    /// 开启网关并配好一家可用的 Venice 账户：目录走 GET /models，生图走 POST /image/generate
    private func launchVenice(venice: Account? = nil, extra: [Account] = []) async throws {
        let account = venice ?? makeVeniceAccount("Venice 主账户", apiKey: "key-v")
        context.accounts = [account] + extra
        context.balances[account.id] = veniceBalance(50)
        guard context.inferenceEndpoints.values.flatMap({ $0.values }).allSatisfy({ $0.host == "127.0.0.1" }),
              context.imageEndpoints.values.allSatisfy({ $0.host == "127.0.0.1" }) else {
            XCTFail("端点不是本机地址，测试终止")
            throw CancellationError()
        }
        store.setEnabled(true)
        for key in store.clientKeys where key.name == "默认" { store.deleteClientKey(key) }
        let listening = await waitUntil { self.store.isListening }
        XCTAssertTrue(listening, store.statusMessage ?? "")
        token = try store.createClientKey(named: "测试")
        upstream.reply(.json(status: 200, body: ImageFixtures.veniceCatalog), forSecret: "key-v", method: "GET", path: "/models")
        upstream.reply(.json(status: 200, body: ImageFixtures.veniceGenerate()), forSecret: "key-v", method: "POST", path: "/image/generate")
    }

    private func send(_ path: String, method: String = "GET", json: Any? = nil, headers: [String: String] = [:],
                      authorized: Bool = true) async throws -> (Int, Any?, [String: String]) {
        var request = URLRequest(url: URL(string: store.baseURL + path)!)
        request.httpMethod = method
        if let json {
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if authorized, headers["Authorization"] == nil {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await client.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        let parsed = data.isEmpty ? nil : try? JSONSerialization.jsonObject(with: data)
        return (http.statusCode, parsed, http.allHeaderFields.reduce(into: [:]) { $0["\($1.key)".lowercased()] = "\($1.value)" })
    }

    private func object(_ value: Any?, file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        try XCTUnwrap(value as? [String: Any], "不是 JSON 对象", file: file, line: line)
    }

    private func call(_ name: String, _ args: [String: Any], file: StaticString = #filePath, line: UInt = #line) async throws -> (content: [[String: Any]], isError: Bool) {
        let (status, body, _) = try await send("/mcp", method: "POST",
                                               json: ["jsonrpc": "2.0", "id": 11, "method": "tools/call",
                                                      "params": ["name": name, "arguments": args]])
        XCTAssertEqual(status, 200, file: file, line: line)
        let envelope = try object(body, file: file, line: line)
        let result = try object(envelope["result"], file: file, line: line)
        return (try XCTUnwrap(result["content"] as? [[String: Any]], file: file, line: line), result["isError"] as? Bool ?? false)
    }

    private func string(_ data: Data?) -> String { data.map { String(decoding: $0, as: UTF8.self) } ?? "" }

    private func seen(_ method: String, _ target: String) -> [MockUpstream.Seen] {
        upstream.requests.filter { $0.method == method && $0.target == target }
    }

    private func generateBody(_ seen: MockUpstream.Seen) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: seen.body) as? [String: Any])
    }

    // MARK: 目录

    func testModelsEndpointReturnsUnifiedCatalog() async throws {
        try await launchVenice()
        let (status, body, _) = try await send("/v1/images/models")
        XCTAssertEqual(status, 200)
        let list = try object(body)
        XCTAssertEqual(list["object"] as? String, "list")
        let data = try XCTUnwrap(list["data"] as? [[String: Any]])
        XCTAssertEqual(data.map { $0["id"] as? String }, ["venice/gpt-image-2-5-flare", "venice/flux-2-pro", "venice/venice-sd35"])
        XCTAssertEqual(data[0]["owned_by"] as? String, "venice")
        XCTAssertEqual(data.count, 3)
        let image = try object(try XCTUnwrap(data.first)["image"])
        let expectedSizing: [String: Any] = ["mode": "tiered", "aspects": ["1:1", "16:9", "9:16"],
                                             "tiers": ["1K", "2K", "4K"], "defaultAspect": "1:1", "defaultTier": "1K"]
        XCTAssertEqual(image["sizing"] as? NSDictionary, expectedSizing as NSDictionary)
        XCTAssertEqual(image["qualities"] as? [String], ["low", "medium", "high"])
        XCTAssertEqual(image["passthroughParams"] as? [String], ["cfg_scale", "embed", "enhance", "hide_watermark", "safe_mode", "steps", "style_preset"])
        XCTAssertEqual(image["defaultParams"] as? NSDictionary, ["hide_watermark": true] as NSDictionary, "Venice 默认隐藏水印")
        XCTAssertEqual(image["ref"] as? String, "venice/gpt-image-2-5-flare")
        XCTAssertEqual(image["providerName"] as? String, "Venice")
        // 目录只在第一次用到时向上游拉一次，之后走缓存
        XCTAssertEqual(seen("GET", "/models?type=image").count, 1)
        XCTAssertEqual(seen("GET", "/models?type=image").first?.headers["authorization"], "Bearer key-v")
        _ = try await send("/v1/images/models")
        XCTAssertEqual(seen("GET", "/models?type=image").count, 1)
    }

    func testLocalModelsEndpointAlsoReportsProviders() async throws {
        try await launchVenice()
        let (status, body, _) = try await send("/api/images/models")
        XCTAssertEqual(status, 200)
        let models = try object(body)
        XCTAssertEqual((models["models"] as? [[String: Any]])?.count, 3)
        let providers = try XCTUnwrap(models["providers"] as? [[String: Any]])
        XCTAssertEqual(providers.map { $0["provider"] as? String }, ["venice", "ark"], "有账户的排前面")
        XCTAssertEqual(providers[0]["displayName"] as? String, "Venice")
        XCTAssertEqual(providers[0]["routable"] as? Bool, true)
        XCTAssertEqual(providers[1]["routable"] as? Bool, false, "配了端点但没有账户")
    }

    // MARK: 统一生图接口

    func testGenerateUsesRecommendedModelAndNativeVeniceAPI() async throws {
        try await launchVenice()
        upstream.reply(.json(status: 200, body: ImageFixtures.veniceGenerate(images: [ImageFixtures.pngBase64, ImageFixtures.pngBase64])),
                       forSecret: "key-v", method: "POST", path: "/image/generate")
        let (status, body, _) = try await send("/v1/images/generations", method: "POST",
                                               json: ["prompt": "a cat in space", "n": 2, "aspect_ratio": "16:9"])
        XCTAssertEqual(status, 200, String(String(describing: body).prefix(300)))
        let response = try object(body)
        let data = try XCTUnwrap(response["data"] as? [[String: Any]])
        XCTAssertEqual(data.count, 2)
        for entry in data {
            let url = try XCTUnwrap(entry["url"] as? String)
            XCTAssertTrue(url.hasPrefix(store.baseURL + "/images/"), url)
        }
        let meta = try object(response["coding_balance"])
        XCTAssertEqual(meta["model"] as? String, "venice/gpt-image-2-5-flare")
        XCTAssertEqual(meta["provider"] as? String, "venice")
        XCTAssertEqual((meta["files"] as? [String])?.count, 2)

        // 上游收到的是 Venice 自己的格式，凭据是账户的真实 Key，客户端 Key 没有外泄
        let requests = seen("POST", "/image/generate")
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests[0].headers["authorization"], "Bearer key-v")
        let native = try generateBody(requests[0])
        XCTAssertEqual(native["model"] as? String, "gpt-image-2-5-flare")
        XCTAssertEqual(native["variants"] as? Int, 2)
        XCTAssertEqual(native["aspect_ratio"] as? String, "16:9")
        XCTAssertEqual(native["resolution"] as? String, "1K")
        XCTAssertEqual(native["prompt"] as? String, "a cat in space")
        XCTAssertEqual(native["hide_watermark"] as? Bool, true, "适配器的默认参数在请求里没给时补上")

        // 文件真的落盘了，内容与上游给的一致
        for file in meta["files"] as? [String] ?? [] {
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file)), ImageFixtures.pngData)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("images").path).count, 2)

        // 记录进入请求日志，标成生图
        await expect { self.store.requests.count == 1 }
        let record = try XCTUnwrap(store.requests.first)
        XCTAssertEqual(record.kind, .image)
        XCTAssertEqual(record.model, "venice/gpt-image-2-5-flare")
        XCTAssertEqual(record.provider, .venice)
        XCTAssertEqual(record.client, "测试")
        XCTAssertEqual(record.status, 200)
        XCTAssertNil(record.usage)
    }

    func testGenerateReturnsInlineContentWhenAsked() async throws {
        try await launchVenice()
        let (status, body, _) = try await send("/v1/images/generations", method: "POST",
                                               json: ["prompt": "x", "response_format": "b64_json"])
        XCTAssertEqual(status, 200)
        let data = try XCTUnwrap(try object(body)["data"] as? [[String: Any]])
        XCTAssertEqual(data.first?["b64_json"] as? String, ImageFixtures.pngBase64)
        XCTAssertNil(data.first?["url"])
    }

    func testGeneratedImageIsServedPublicly() async throws {
        try await launchVenice()
        let (_, body, _) = try await send("/api/images/generate", method: "POST", json: ["prompt": "x"])
        let item = try object(body)
        let sitePath = try XCTUnwrap((item["images"] as? [String])?.first)
        let (status, _, headers) = try await send(sitePath, authorized: false)
        XCTAssertEqual(status, 200)
        XCTAssertTrue(headers["content-type"]?.hasPrefix("image/png") == true)
        XCTAssertTrue(headers["cache-control"]?.contains("immutable") == true)
    }

    func testGenerateWithPrefixBadModelAndBadPrompt() async throws {
        try await launchVenice()
        let (ok, _, _) = try await send("/v1/images/generations", method: "POST", json: ["prompt": "x", "model": "venice/flux-2-pro"])
        XCTAssertEqual(ok, 200)
        let native = try generateBody(try XCTUnwrap(seen("POST", "/image/generate").last))
        XCTAssertEqual(native["model"] as? String, "flux-2-pro")
        XCTAssertNil(native["resolution"], "比例模式的模型不带分辨率档位")

        let (unknown, unknownBody, _) = try await send("/v1/images/generations", method: "POST", json: ["prompt": "x", "model": "nope"])
        XCTAssertEqual(unknown, 400)
        let message = ((try object(unknownBody)["error"] as? [String: Any])?["message"] as? String) ?? ""
        XCTAssertTrue(message.contains("未知模型"), message)

        let (noPrompt, _, _) = try await send("/v1/images/generations", method: "POST", json: ["model": "venice/flux-2-pro"])
        XCTAssertEqual(noPrompt, 400)
        let (notJSON, _, _) = try await send("/v1/images/generations", method: "POST", json: [1, 2, 3])
        XCTAssertEqual(notJSON, 400)
        let (wrongMethod, _, _) = try await send("/v1/images/generations")
        XCTAssertEqual(wrongMethod, 405)
    }

    func testImageBalanceFailureIsPassedThroughWithoutCoolingAccount() async throws {
        try await launchVenice()
        upstream.reply(.json(status: 402, body: #"{"error":{"message":"insufficient image balance"}}"#),
                       forSecret: "key-v", method: "POST", path: "/image/generate")
        upstream.reply(.json(status: 200, body: #"{"choices":[]}"#), forSecret: "key-v", method: "POST", path: "/chat/completions")
        let (status, body, _) = try await send("/v1/images/generations", method: "POST", json: ["prompt": "x"])
        XCTAssertEqual(status, 402)
        let message = ((try object(body)["error"] as? [String: Any])?["message"] as? String) ?? ""
        XCTAssertTrue(message.contains("insufficient image balance"), message)

        // 生图单独计费：这次 402 不冷却账户，对话照常走这家
        let (chat, _, _) = try await send("/v1/chat/completions", method: "POST",
                                          json: ["model": "venice/chat", "messages": [["role": "user", "content": "hi"]]])
        XCTAssertEqual(chat, 200)
        XCTAssertEqual(seen("POST", "/chat/completions").count, 1)
        await expect { self.store.requests.count == 2 }
        XCTAssertEqual(store.requests.first?.kind, .chat)
        XCTAssertEqual(store.requests.last?.status, 402)
        XCTAssertTrue(store.requests.last?.error?.contains("insufficient image balance") == true, "失败记录里有上游的错误摘要")
    }

    // MARK: 换一家供应商

    func testSecondProviderSpeakingOpenAIShapeWorksThroughTheSameEndpoints() async throws {
        let ark = makeArkAccount("方舟", inferenceKey: "key-a")
        try await launchVenice(extra: [ark])
        context.imageModels[ark.id] = [ImageFixtures.imageModel("seedream-x"), ImageFixtures.imageModel("kimi-text", modality: .text)]
        upstream.reply(.json(status: 200, body: ImageFixtures.openAIGenerate()), forSecret: "key-a", method: "POST", path: "/images/generations")

        // 目录里多出这家，能力按「不约束」描述
        let (_, modelsBody, _) = try await send("/v1/images/models")
        let data = try XCTUnwrap(try object(modelsBody)["data"] as? [[String: Any]])
        XCTAssertEqual(data.map { $0["id"] as? String }, ["venice/gpt-image-2-5-flare", "venice/flux-2-pro", "venice/venice-sd35", "ark/seedream-x"])
        XCTAssertEqual(data.count, 4)
        XCTAssertEqual((try object(try XCTUnwrap(data.last)["image"])["sizing"] as? [String: Any])?["mode"] as? String, "freeform")

        // 同一个入口：带前缀指定这家，上游收到的是 OpenAI 形状、用的是这家的凭据
        let (status, body, _) = try await send("/v1/images/generations", method: "POST",
                                               json: ["prompt": "a boat", "model": "ark/seedream-x", "size": "1024x768", "n": 2])
        XCTAssertEqual(status, 200)
        XCTAssertEqual(try object(body)["coding_balance"].flatMap { ($0 as? [String: Any])?["provider"] as? String }, "ark")
        let requests = seen("POST", "/images/generations")
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests[0].headers["authorization"], "Bearer key-a")
        let native = try generateBody(requests[0])
        XCTAssertEqual(native["model"] as? String, "seedream-x")
        XCTAssertEqual(native["size"] as? String, "1024x768")
        XCTAssertEqual(native["n"] as? Int, 2)
        XCTAssertEqual(native["response_format"] as? String, "b64_json")

        // MCP 工具同样可用，记录落在这一家名下
        let (content, isError) = try await call("image_generate", ["prompt": "a tree", "model": "ark/seedream-x"])
        XCTAssertFalse(isError)
        XCTAssertTrue((content.first?["text"] as? String ?? "").contains("ark/seedream-x"))
        await expect { self.store.requests.count == 2 }
        XCTAssertEqual(store.requests.first?.model, "ark/seedream-x")
        XCTAssertEqual(store.requests.first?.provider, .ark)
        XCTAssertTrue(seen("POST", "/image/generate").isEmpty, "没有碰 Venice 的生图接口")
    }

    func testDefaultModelSkipsProvidersWithoutRoutableAccount() async throws {
        let ark = makeArkAccount("方舟", inferenceKey: "key-a")
        let disabledVenice = makeVeniceAccount("Venice", apiKey: "key-v", disabled: true)
        try await launchVenice(venice: disabledVenice, extra: [ark])
        context.imageModels[ark.id] = [ImageFixtures.imageModel("seedream-x")]
        // 没有可调度账户时目录不带凭据去拉；这里让它成功，Venice 推荐的模型才会出现在目录里
        upstream.reply(.json(status: 200, body: ImageFixtures.veniceCatalog), forSecret: "", method: "GET", path: "/models")
        upstream.reply(.json(status: 200, body: ImageFixtures.openAIGenerate()), forSecret: "key-a", method: "POST", path: "/images/generations")
        let (status, body, _) = try await send("/v1/images/generations", method: "POST", json: ["prompt": "x"])
        XCTAssertEqual(status, 200)
        XCTAssertEqual(try object(body)["coding_balance"].flatMap { ($0 as? [String: Any])?["model"] as? String }, "ark/seedream-x",
                       "Venice 账户被禁用，默认模型不能落到它推荐的模型上")
        XCTAssertNil(seen("GET", "/models?type=image").first?.headers["authorization"], "没有可调度账户时目录不带凭据")
    }

    // MARK: 工作台后端

    func testWorkbenchAPIHistoryAndPrompts() async throws {
        try await launchVenice()
        let (status, body, _) = try await send("/api/images/generate", method: "POST",
                                               json: ["prompt": "a cat", "aspect_ratio": "16:9", "resolution": "2K", "quality": "low",
                                                      "format": "png", "seed": 3, "negative_prompt": "dog", "n": 1,
                                                      "params": ["cfg_scale": 7, "steps": 12] as [String: Any]])
        XCTAssertEqual(status, 200)
        let item = try object(body)
        XCTAssertEqual(item["model"] as? String, "venice/gpt-image-2-5-flare")
        XCTAssertEqual(item["aspectRatio"] as? String, "16:9")
        XCTAssertEqual(item["resolution"] as? String, "2K")
        XCTAssertEqual(item["quality"] as? String, "low")
        XCTAssertEqual(item["seed"] as? Int, 7, "种子以上游实际使用的为准")
        XCTAssertEqual(item["negativePrompt"] as? String, "dog")
        XCTAssertEqual(item["client"] as? String, "测试")
        XCTAssertEqual(item["request_id"] as? String, item["id"] as? String)
        let params = try XCTUnwrap(JSONSerialization.jsonObject(with: Data((item["paramsJSON"] as? String ?? "{}").utf8)) as? [String: Any])
        XCTAssertEqual(params["cfg_scale"] as? Int, 7)
        XCTAssertEqual(params["steps"] as? Int, 12)
        let native = try generateBody(try XCTUnwrap(seen("POST", "/image/generate").first))
        XCTAssertEqual(native["cfg_scale"] as? Int, 7)
        XCTAssertEqual(native["seed"] as? Int, 3, "发给上游的是请求里的种子")
        XCTAssertNil(native["steps"], "工作台传了 steps，但这个模型没有步数约束，不发给上游")

        let (_, historyBody, _) = try await send("/api/images/history")
        let items = try XCTUnwrap(try object(historyBody)["items"] as? [[String: Any]])
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0]["id"] as? String, item["id"] as? String)
        XCTAssertEqual((items[0]["images"] as? [String])?.count, 1)

        let id = try XCTUnwrap(item["id"] as? String)
        let file = try XCTUnwrap((item["files"] as? [String])?.first)
        let (deleted, _, _) = try await send("/api/images/history/\(id)", method: "DELETE")
        XCTAssertEqual(deleted, 200)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file))
        let (again, _, _) = try await send("/api/images/history/\(id)", method: "DELETE")
        XCTAssertEqual(again, 404)

        let (_, emptyPrompts, _) = try await send("/api/images/prompts")
        XCTAssertEqual((try object(emptyPrompts)["items"] as? [[String: Any]])?.count, 0, "测试里的静态目录没有提示词库")
        let (added, addedBody, _) = try await send("/api/images/prompts", method: "POST",
                                                   json: ["title": "夜景", "prompt": "city at night", "negative": "day"])
        XCTAssertEqual(added, 200)
        let prompt = try object(addedBody)
        XCTAssertEqual(prompt["category"] as? String, "custom")
        let (_, promptsBody, _) = try await send("/api/images/prompts")
        XCTAssertEqual((try object(promptsBody)["items"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual(try object(promptsBody)["negativeCommon"] as? String, "")
        let (badPrompt, _, _) = try await send("/api/images/prompts", method: "POST", json: ["title": "", "prompt": ""])
        XCTAssertEqual(badPrompt, 400)
        let promptID = try XCTUnwrap(prompt["id"] as? String)
        let (promptDeleted, _, _) = try await send("/api/images/prompts/\(promptID)", method: "DELETE")
        XCTAssertEqual(promptDeleted, 200)
        let (builtinDelete, _, _) = try await send("/api/images/prompts/builtin", method: "DELETE")
        XCTAssertEqual(builtinDelete, 404)
        let (_, afterBody, _) = try await send("/api/images/prompts")
        XCTAssertEqual((try object(afterBody)["items"] as? [[String: Any]])?.count, 0)
    }

    // MARK: MCP

    func testMCPHandshakeToolsAndCalls() async throws {
        try await launchVenice()
        let (_, initBody, headers) = try await send("/mcp", method: "POST",
                                                    json: ["jsonrpc": "2.0", "id": 1, "method": "initialize",
                                                           "params": ["protocolVersion": "2025-03-26", "capabilities": [:]]])
        XCTAssertEqual(headers["content-type"], "application/json; charset=utf-8")
        let envelope = try object(initBody)
        XCTAssertEqual(envelope["jsonrpc"] as? String, "2.0")
        XCTAssertEqual(envelope["id"] as? Int, 1)
        let result = try object(envelope["result"])
        XCTAssertEqual(result["protocolVersion"] as? String, "2025-03-26", "回客户端请求的版本")
        XCTAssertEqual((result["serverInfo"] as? [String: Any])?["name"] as? String, "coding-balance")
        XCTAssertNotNil((result["capabilities"] as? [String: Any])?["tools"])

        let (_, listBody, _) = try await send("/mcp", method: "POST", json: ["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        let tools = try XCTUnwrap(try object(listBody)["result"].flatMap { ($0 as? [String: Any])?["tools"] as? [[String: Any]] })
        XCTAssertEqual(tools.map { $0["name"] as? String }, ["image_generate", "image_models", "image_recent", "image_delete", "image_config"])
        let generate = try XCTUnwrap(tools.first)
        XCTAssertEqual((generate["inputSchema"] as? [String: Any])?["required"] as? [String], ["prompt"])
        XCTAssertFalse("\(tools)".lowercased().contains("venice"), "工具定义里不出现供应商字样")
        XCTAssertFalse("\(tools)".lowercased().contains("ark"), "工具定义里不出现供应商字样")

        // 生成：不传模型用默认的；内联返回图片内容
        let (content, isError) = try await call("image_generate", ["prompt": "a cat", "return_inline": true, "aspect_ratio": "9:16"])
        XCTAssertFalse(isError)
        let text = try XCTUnwrap(content.first?["text"] as? String)
        XCTAssertTrue(text.contains("已生成 1 张图片"))
        XCTAssertTrue(text.contains("本地文件: "))
        XCTAssertTrue(text.contains("venice/gpt-image-2-5-flare"))
        XCTAssertEqual(content.count, 2)
        XCTAssertEqual(content[1]["type"] as? String, "image")
        XCTAssertEqual(content[1]["data"] as? String, ImageFixtures.pngBase64)
        XCTAssertEqual(content[1]["mimeType"] as? String, "image/png")
        let file = try XCTUnwrap(text.split(separator: "\n").first { $0.contains("本地文件") }.flatMap { $0.split(separator: ": ").last }.map(String.init))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file.trimmingCharacters(in: .whitespaces))), ImageFixtures.pngData)

        let (models, modelsError) = try await call("image_models", ["provider": "venice"])
        XCTAssertFalse(modelsError)
        let modelsJSON = try object(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(models.first?["text"] as? String).utf8)))
        XCTAssertEqual((modelsJSON["models"] as? [[String: Any]])?.count, 3)

        let (recent, _) = try await call("image_recent", ["limit": 5])
        let recentJSON = try object(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(recent.first?["text"] as? String).utf8)))
        XCTAssertEqual((recentJSON["items"] as? [[String: Any]])?.count, 1)

        let (config, _) = try await call("image_config", [:])
        let configJSON = try object(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(config.first?["text"] as? String).utf8)))
        XCTAssertEqual(configJSON["mcpEndpoint"] as? String, store.baseURL + "/mcp")
        XCTAssertEqual(configJSON["imagesDir"] as? String, directory.appendingPathComponent("images").path)
        XCTAssertFalse("\(configJSON)".contains("key-v"), "不返回真实 Key")

        let (deleted, deleteError) = try await call("image_delete", ["id": try XCTUnwrap((recentJSON["items"] as? [[String: Any]])?.first?["id"] as? String)])
        XCTAssertFalse(deleteError)
        XCTAssertTrue((deleted.first?["text"] as? String ?? "").contains("已删除"))
        let (missing, missingError) = try await call("image_delete", ["id": "nope"])
        XCTAssertTrue(missingError)
        let (unknown, unknownError) = try await call("no_such_tool", [:])
        XCTAssertTrue(unknownError)
        let (failed, failedIsError) = try await call("image_generate", ["prompt": "x", "model": "nope"])
        XCTAssertTrue(failedIsError)
        XCTAssertTrue((failed.first?["text"] as? String ?? "").contains("未知模型"))
    }

    func testMCPNotificationsBatchesAndErrors() async throws {
        try await launchVenice()
        // 通知：不回内容
        let (notify, notifyBody, _) = try await send("/mcp", method: "POST",
                                                     json: ["jsonrpc": "2.0", "method": "notifications/initialized"])
        XCTAssertEqual(notify, 202)
        XCTAssertNil(notifyBody)
        // 批量：一条请求加一条通知，只回请求的那条
        let (_, batchBody, _) = try await send("/mcp", method: "POST",
                                               json: [["jsonrpc": "2.0", "id": "a", "method": "ping"],
                                                      ["jsonrpc": "2.0", "method": "notifications/cancelled"]])
        let batch = try XCTUnwrap(batchBody as? [[String: Any]])
        XCTAssertEqual(batch.count, 1)
        XCTAssertEqual(batch[0]["id"] as? String, "a")
        XCTAssertEqual((batch[0]["result"] as? [String: Any])?.count, 0)
        // 单条请求回单个对象，不是数组
        let (_, singleBody, _) = try await send("/mcp", method: "POST", json: ["jsonrpc": "2.0", "id": 5, "method": "ping"])
        XCTAssertTrue(singleBody is [String: Any])
        // 解析失败、未知方法
        var raw = URLRequest(url: URL(string: store.baseURL + "/mcp")!)
        raw.httpMethod = "POST"
        raw.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        raw.httpBody = Data("{not json".utf8)
        let (data, response) = try await client.data(for: raw)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(try object(JSONSerialization.jsonObject(with: data))["error"].flatMap { ($0 as? [String: Any])?["code"] as? Int }, -32700)
        let (_, unknownBody, _) = try await send("/mcp", method: "POST", json: ["jsonrpc": "2.0", "id": 6, "method": "resources/list"])
        XCTAssertEqual(try object(unknownBody)["error"].flatMap { ($0 as? [String: Any])?["code"] as? Int }, -32601)
        // 没 Key、用错方法
        let (noKey, _, _) = try await send("/mcp", method: "POST", json: ["jsonrpc": "2.0", "id": 7, "method": "ping"], authorized: false)
        XCTAssertEqual(noKey, 401)
        let (get, _, getHeaders) = try await send("/mcp")
        XCTAssertEqual(get, 405)
        XCTAssertEqual(getHeaders["allow"], "POST")
        let (delete, _, _) = try await send("/mcp", method: "DELETE")
        XCTAssertEqual(delete, 405)
    }

    // MARK: 静态页、公开信息与来源校验

    func testWorkbenchPagesAndPublicInfo() async throws {
        try await launchVenice()
        let (home, _, homeHeaders) = try await send("/", authorized: false)
        XCTAssertEqual(home, 200)
        XCTAssertTrue(homeHeaders["content-type"]?.hasPrefix("text/html") == true)
        let (docs, _, _) = try await send("/docs/", authorized: false)
        XCTAssertEqual(docs, 404, "测试里的静态目录没有文档页")

        let (config, configBody, _) = try await send("/api/config", authorized: false)
        XCTAssertEqual(config, 200)
        let configJSON = try object(configBody)
        XCTAssertEqual(configJSON["app"] as? String, "coding-balance")
        XCTAssertEqual(configJSON["port"] as? Int, store.listenPort)
        XCTAssertEqual(configJSON["gatewayBase"] as? String, store.baseURL)
        let providers = try XCTUnwrap(configJSON["providers"] as? [[String: Any]])
        XCTAssertEqual(providers.first?["provider"] as? String, "venice")
        XCTAssertEqual(providers.first?["routable"] as? Bool, true)
        XCTAssertFalse("\(configJSON)".contains("key-v"))

        let (unauthorized, _, _) = try await send("/api/images/models", authorized: false)
        XCTAssertEqual(unauthorized, 401)
        let (badKey, _, _) = try await send("/api/images/models", headers: ["Authorization": "Bearer cbk_wrong"])
        XCTAssertEqual(badKey, 401)
    }

    func testImageFilesCannotEscapeTheImageDirectory() async throws {
        try await launchVenice()
        try "secret".write(to: directory.appendingPathComponent("client-keys.json"), atomically: true, encoding: .utf8)
        let port = try XCTUnwrap(store.listenPort)
        for target in ["/images/../client-keys.json", "/images/%2e%2e/client-keys.json", "/images/..%2fclient-keys.json", "/images/sub/x.png"] {
            let raw = RawClient(port: port)
            defer { raw.cancel() }
            try await raw.connect()
            try await raw.send("GET \(target) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n")
            let response = await raw.receiveResponse()
            XCTAssertTrue(string(response).contains(" 404 "), "\(target) → \(string(response).prefix(40))")
        }
        XCTAssertTrue(ImageRoutes.isSafeName("abc-1.png"))
        XCTAssertFalse(ImageRoutes.isSafeName("../x.png"))
        XCTAssertFalse(ImageRoutes.isSafeName("a/b.png"))
        XCTAssertFalse(ImageRoutes.isSafeName(""))
    }

    func testWorkbenchOriginIsAllowedButOtherPagesAreNot() async throws {
        try await launchVenice()
        let port = try XCTUnwrap(store.listenPort)
        let body: [String: Any] = ["prompt": "x"]
        let (same, _, _) = try await send("/api/images/generate", method: "POST", json: body,
                                          headers: ["Origin": "http://127.0.0.1:\(port)"])
        XCTAssertEqual(same, 200, "工作台自己发出的同源请求")
        let (local, _, _) = try await send("/api/images/models", headers: ["Origin": "http://localhost:\(port)"])
        XCTAssertEqual(local, 200)
        let (otherPort, _, _) = try await send("/api/images/models", headers: ["Origin": "http://127.0.0.1:\(port + 1)"])
        XCTAssertEqual(otherPort, 403)
        let (otherHost, _, _) = try await send("/api/images/models", headers: ["Origin": "https://evil.example"])
        XCTAssertEqual(otherHost, 403)
        let (opaque, _, _) = try await send("/api/images/models", headers: ["Origin": "null"])
        XCTAssertEqual(opaque, 403)
        let (https, _, _) = try await send("/api/images/models", headers: ["Origin": "https://127.0.0.1:\(port)"])
        XCTAssertEqual(https, 403)
        XCTAssertTrue(HostRules.isSelfOrigin("http://127.0.0.1:18790", port: 18790))
        XCTAssertFalse(HostRules.isSelfOrigin("http://127.0.0.1:18790", port: nil))
    }

    // MARK: 工作台专用 Key

    private var workbenchKey: ClientKey? { store.clientKeys.first { $0.scope == .workbench } }
    private var workbenchToken: String? { workbenchKey.flatMap { store.clientKeyValue($0.id) } }

    /// 网页工作台不要求用户填 Key：应用自动创建一把专用 Key，网关只把它注入工作台的 HTML 文档
    func testWorkbenchKeyIsAutoCreatedAndEmbeddedOnlyInTheDocument() async throws {
        try "window.key = \"__CB_CLIENT_KEY__\";".write(to: web.appendingPathComponent("app.js"), atomically: true, encoding: .utf8)
        try await launchVenice()
        XCTAssertEqual(store.clientKeys.filter { $0.scope == .workbench }.map(\.name), ["本地工作台"])
        XCTAssertEqual(workbenchKey?.enabled, true)
        let token = try XCTUnwrap(workbenchToken)

        // 文档里带上了 Key，而且不允许缓存
        let request = URLRequest(url: URL(string: store.baseURL + "/")!)
        let (data, response) = try await client.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        let html = string(data)
        XCTAssertTrue(html.contains("content=\"\(token)\""), "工作台文档里带着专用 Key")
        XCTAssertFalse(html.contains(ImageRoutes.keyPlaceholder), "占位符已被替换")
        XCTAssertEqual(http.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        XCTAssertEqual(http.value(forHTTPHeaderField: "X-Content-Type-Options"), "nosniff")
        // 通过 /index.html 拿到的是同一份文档
        let (alias, _) = try await client.data(for: URLRequest(url: URL(string: store.baseURL + "/index.html")!))
        XCTAssertTrue(string(alias).contains(token))

        // 脚本文件里不能出现 Key：别的网页读不到 HTML，却能用 <script src> 读走能当脚本解析的文件
        let (script, scriptResponse) = try await client.data(for: URLRequest(url: URL(string: store.baseURL + "/app.js")!))
        XCTAssertEqual(string(script), "window.key = \"__CB_CLIENT_KEY__\";", "脚本文件原样返回，占位符不替换")
        XCTAssertTrue((scriptResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("text/javascript") == true)
        // 文档和脚本的响应头里也没有
        for headers in [http.allHeaderFields, (scriptResponse as? HTTPURLResponse)?.allHeaderFields ?? [:]] {
            XCTAssertFalse("\(headers.values)".contains(String(token.dropFirst(8))), "响应头里不带 Key")
        }
    }

    func testWorkbenchKeyIsLimitedToImageEndpoints() async throws {
        try await launchVenice()
        let token = try XCTUnwrap(workbenchToken)
        upstream.reply(.json(status: 200, body: #"{"choices":[]}"#), forSecret: "key-v", method: "POST", path: "/chat/completions")

        // 能用：生图接口、工作台后端、MCP
        let (generated, generateBody, _) = try await send("/v1/images/generations", method: "POST",
                                                           json: ["prompt": "x"], headers: ["Authorization": "Bearer \(token)"])
        XCTAssertEqual(generated, 200, String(String(describing: generateBody).prefix(200)))
        let (models, _, _) = try await send("/api/images/models", headers: ["Authorization": "Bearer \(token)"])
        XCTAssertEqual(models, 200)
        let (mcp, _, _) = try await send("/mcp", method: "POST", json: ["jsonrpc": "2.0", "id": 1, "method": "tools/list"],
                                         headers: ["Authorization": "Bearer \(token)"])
        XCTAssertEqual(mcp, 200)

        // 不能用：对话接口（两种协议）、模型列表透传
        for (path, body) in [("/v1/chat/completions", #"{"model":"venice/chat","messages":[]}"#),
                             ("/v1/messages", #"{"model":"venice/chat","max_tokens":8,"messages":[]}"#)] {
            let (status, errorBody, _) = try await send(path, method: "POST", json: try JSONSerialization.jsonObject(with: Data(body.utf8)),
                                                        headers: ["Authorization": "Bearer \(token)"])
            XCTAssertEqual(status, 403, path)
            let message = ((errorBody as? [String: Any])?["error"] as? [String: Any])?["message"] as? String
            XCTAssertTrue(message?.contains("只能用于生图工作台") == true, "\(path) → \(message ?? "没有 message")")
        }
        let (list, _, _) = try await send("/v1/models", headers: ["Authorization": "Bearer \(token)"])
        XCTAssertEqual(list, 403)
        XCTAssertTrue(seen("POST", "/chat/completions").isEmpty, "被拒绝的对话请求没有发到上游")
        await expect { self.store.requests.contains { $0.client == "本地工作台" } }
        XCTAssertEqual(store.requests.first { $0.client == "本地工作台" }?.kind, .image, "生图记录记在工作台专用 Key 名下")
    }

    func testWorkbenchKeyIsNotDuplicatedAndStaysDisabled() async throws {
        try await launchVenice()
        // 重启网关不会重复创建
        store.setEnabled(false)
        store.setEnabled(true)
        _ = await waitUntil { self.store.isListening }
        XCTAssertEqual(store.clientKeys.filter { $0.scope == .workbench }.count, 1)

        // 停用后：不会重建，文档里不再带 Key
        let key = try XCTUnwrap(workbenchKey)
        store.setClientKeyEnabled(key.id, false)
        store.setEnabled(false)
        store.setEnabled(true)
        _ = await waitUntil { self.store.isListening }
        XCTAssertEqual(store.clientKeys.filter { $0.scope == .workbench }.count, 1, "停用的专用 Key 不会被重建")
        XCTAssertEqual(workbenchKey?.enabled, false)
        let (data, _) = try await client.data(for: URLRequest(url: URL(string: store.baseURL + "/")!))
        XCTAssertFalse(string(data).contains("__CB_CLIENT_KEY__"), "占位符仍被替换掉")
        XCTAssertTrue(string(data).contains("content=\"\""), "专用 Key 停用时文档里是空的")
        let (unauthorized, _, _) = try await send("/api/images/models", headers: ["Authorization": "Bearer \(workbenchToken ?? "none")"])
        XCTAssertEqual(unauthorized, 401)

        // 重新启用后恢复
        store.setClientKeyEnabled(key.id, false)
        store.setEnabled(false)
        store.setEnabled(true)
        _ = await waitUntil { self.store.isListening }
        store.setClientKeyEnabled(key.id, true)
        try await Task.sleep(nanoseconds: 300_000_000)
        let (restored, _) = try await client.data(for: URLRequest(url: URL(string: store.baseURL + "/")!))
        XCTAssertTrue(string(restored).contains(try XCTUnwrap(workbenchToken)))

        // 删除后：下次开启网关重新创建
        store.deleteClientKey(key)
        store.setEnabled(false)
        store.setEnabled(true)
        _ = await waitUntil { self.store.isListening }
        XCTAssertEqual(store.clientKeys.filter { $0.scope == .workbench }.count, 1, "删除的专用 Key 会重新创建")
        XCTAssertNotEqual(workbenchKey?.id, key.id)
    }

    private func expect(_ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let ok = await waitUntil { condition() }
        XCTAssertTrue(ok, file: file, line: line)
    }
}
