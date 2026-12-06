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

    /// 取原始字节：图片与静态文件
    private func sendRaw(_ path: String) async throws -> (Int, Data, [String: String]) {
        var request = URLRequest(url: URL(string: store.baseURL + path)!)
        request.httpMethod = "GET"
        let (data, response) = try await client.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        return (http.statusCode, data, http.allHeaderFields.reduce(into: [:]) { $0["\($1.key)".lowercased()] = "\($1.value)" })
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

    // MARK: 异步提交（工作台）

    /// 上游这次慢 1.5 秒：异步提交必须马上回来，两张图并行生成
    private func slowDownUpstream() {
        upstream.reply(.scripted { _ in
            Thread.sleep(forTimeInterval: 1.5)
            return .json(status: 200, body: ImageFixtures.veniceGenerate())
        }, forSecret: "key-v", method: "POST", path: "/image/generate")
    }

    func testAsyncSubmitReturnsAtOnceAndSettlesIntoHistory() async throws {
        try await launchVenice()
        slowDownUpstream()

        let started = Date()
        let (first, firstBody, _) = try await send("/api/images/generate", method: "POST",
                                                   json: ["prompt": "第一张", "async": true])
        let (second, secondBody, _) = try await send("/api/images/generate", method: "POST",
                                                     json: ["prompt": "第二张", "async": true])
        XCTAssertEqual(first, 200)
        XCTAssertEqual(second, 200)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.2, "两次提交都不等上游（每次要 1.5 秒），发完就能发下一单")

        let one = try object(firstBody)
        let two = try object(secondBody)
        XCTAssertEqual(one["status"] as? String, "running", "提交回的是「生成中」的记录")
        XCTAssertEqual(one["prompt"] as? String, "第一张")
        XCTAssertEqual(one["request_id"] as? String, one["id"] as? String)
        XCTAssertEqual((one["files"] as? [Any])?.count, 0, "挂起时还没有文件")
        XCTAssertNotEqual(one["id"] as? String, two["id"] as? String, "两单两个任务")

        // 生成期间历史里能看到「生成中」，最后两条都带着文件完成
        var sawRunning = false
        let settled = await waitUntil(10) {
            let history = self.store.imageService.history()
            if history.contains(where: \.isRunning) { sawRunning = true }
            return history.count >= 2 && history.allSatisfy { !$0.isRunning }
        }
        XCTAssertTrue(settled, "两条异步任务都应该完成")
        XCTAssertTrue(sawRunning, "完成之前历史里挂着「生成中」的记录")
        let history = store.imageService.history()
        XCTAssertEqual(Set(history.map(\.prompt)), ["第一张", "第二张"])
        XCTAssertTrue(history.allSatisfy { $0.status == nil && $0.files.count == 1 })
        XCTAssertTrue(history.allSatisfy { $0.model == "venice/gpt-image-2-5-flare" }, "完成时补上真实的模型")

        let (_, listBody, _) = try await send("/api/images/history")
        let items = try XCTUnwrap(object(listBody)["items"] as? [[String: Any]])
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items.allSatisfy { $0["status"] == nil }, "完成的记录不带状态字段，与旧记录同构")
    }

    func testAsyncSubmitWithUnknownModelFailsIntoHistory() async throws {
        try await launchVenice()
        let (status, body, _) = try await send("/api/images/generate", method: "POST",
                                               json: ["prompt": "x", "model": "venice/nope", "async": true])
        XCTAssertEqual(status, 200, "提交本身成功：失败记进这条记录")
        let id = try XCTUnwrap(object(body)["id"] as? String)
        let settled = await waitUntil(5) {
            self.store.imageService.history().first { $0.id == id }?.status == "failed"
        }
        XCTAssertTrue(settled)
        let record = try XCTUnwrap(store.imageService.history().first { $0.id == id })
        XCTAssertTrue(record.error?.contains("未知模型") == true, record.error ?? "没有失败原因")

        // 接口拒绝删除这条失败记录
        let (deleted, _, _) = try await send("/api/images/history/\(id)", method: "DELETE")
        XCTAssertEqual(deleted, 200)
    }

    func testOpenAIEndpointIgnoresAsyncFlagAndStaysSynchronous() async throws {
        try await launchVenice()
        let (status, body, _) = try await send("/v1/images/generations", method: "POST",
                                               json: ["prompt": "x", "async": true])
        XCTAssertEqual(status, 200)
        let shape = try object(body)
        XCTAssertNotNil(shape["created"], "OpenAI 形状保持同步语义，不转后台")
        XCTAssertNotNil(shape["data"])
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
        XCTAssertEqual(tools.map { $0["name"] as? String }, ["image_generate", "get_image_result", "image_models", "image_prompt_search",
                                                               "image_prompt_get", "image_prompt_refine", "image_recent", "image_delete", "image_config"])
        let generate = try XCTUnwrap(tools.first)
        XCTAssertEqual((generate["inputSchema"] as? [String: Any])?["required"] as? [String], ["prompt"])
        XCTAssertEqual(((generate["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])?.keys.sorted(),
                       ["aspect_ratio", "format", "height", "image", "images", "model", "n", "negative_prompt", "params", "prompt",
                        "quality", "resolution", "return_inline", "save_dir", "seed", "wait_seconds", "width"].sorted(),
                       "引用图有 images（数组）与 image（单个）两个参数")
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
        XCTAssertTrue((missing.first?["text"] as? String ?? "").contains("不存在"), "删一条不存在的记录要明说")
        let (_, unknownError) = try await call("no_such_tool", [:])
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

    // MARK: 引用图

    /// 让模拟上游同时给出编辑模型目录：gpt-image-2-5-flare 就有了同族的编辑模型。
    /// 模型目录有 5 分钟缓存，要在第一次用到目录之前安排好
    private func exposeEditCatalog() {
        upstream.reply(.json(status: 200, body: ImageFixtures.veniceEditCatalog), forSecret: "key-v", method: "GET", path: "/models?type=inpaint")
    }

    /// 停掉网关再建一个。模型目录的缓存跟着 ImageService 走，换一份目录要这样做才看得到
    private func relaunch() async throws {
        store.stop(status: nil)
        store = GatewayStore(context: context, secrets: InMemorySecretStore(), defaults: defaults,
                             directory: directory, webRoot: web, log: { _ in })
        // 「已开启」是存下来的，新网关不会因为再设一次而启动，得直接起
        await store.start()
        try await launchVenice()
    }

    func testModelsReportWhichOnesCanTakeReferences() async throws {
        try await launchVenice()
        let (_, plain, _) = try await send("/api/images/models")
        let before = try XCTUnwrap(try object(plain)["models"] as? [[String: Any]])
        XCTAssertEqual((before[0]["references"] as? [String: Any])?["limit"] as? Int, 0, "不知道谁能带图时先都按不支持处理")
        XCTAssertEqual(seen("GET", "/models?type=inpaint").count, 1, "编辑模型目录只拉一次")
        XCTAssertEqual(seen("GET", "/models?type=image").count, 1)

        exposeEditCatalog()
        try await relaunch()
        exposeEditCatalog()
        let (_, body, _) = try await send("/api/images/models")
        let models = try XCTUnwrap(try object(body)["models"] as? [[String: Any]])
        XCTAssertEqual((models[0]["references"] as? [String: Any])?["limit"] as? Int, 16)
        XCTAssertEqual((models[0]["references"] as? [String: Any])?["via"] as? String, "gpt-image-2-5-flare-edit")
        XCTAssertEqual((models[0]["references"] as? [String: Any])?["autoAspect"] as? Bool, true)
        XCTAssertEqual((models[0]["references"] as? [String: Any])?["omits"] as? [String], VeniceImageAdapter.editOmits)
        XCTAssertEqual((models[1]["references"] as? [String: Any])?["limit"] as? Int, 0)
        // MCP 里看到的也是同一份能力
        let (modelsText, _) = try await call("image_models", ["provider": "venice"])
        XCTAssertTrue((modelsText.first?["text"] as? String ?? "").contains(#""via" : "gpt-image-2-5-flare-edit""#), modelsText.first?["text"] as? String ?? "")
    }

    func testGenerateWithReferencesSwitchesToTheEditEndpoint() async throws {
        try await launchVenice()
        exposeEditCatalog()
        _ = try await send("/api/images/models")
        upstream.reply(.binary(status: 200, contentType: "image/jpeg", body: ImageFixtures.jpegData),
                       forSecret: "key-v", method: "POST", path: "/image/multi-edit")

        let (status, body, _) = try await send("/api/images/generate", method: "POST", json: [
            "prompt": "put a red hat on the cat", "aspect_ratio": "16:9", "resolution": "2K", "seed": 5, "negative_prompt": "dog",
            "images": ["data:image/png;base64,\(ImageFixtures.pngBase64)", ImageFixtures.jpegBase64],
        ] as [String: Any])
        XCTAssertEqual(status, 200, String(String(describing: body).prefix(300)))
        let item = try object(body)
        XCTAssertEqual(item["format"] as? String, "jpeg", "直接回的图片文件按内容判断格式")
        XCTAssertEqual(item["count"] as? Int, 1)
        let id = try XCTUnwrap(item["id"] as? String)
        let image = try XCTUnwrap((item["images"] as? [String])?.first)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: directory.appendingPathComponent("images").path + "/" + String(image.dropFirst("/images/".count)))),
                       ImageFixtures.jpegData)

        // 上游收到的是多图编辑请求：切到了同族的编辑模型，字段只有白名单里的那些
        let requests = seen("POST", "/image/multi-edit")
        XCTAssertEqual(requests.count, 1)
        XCTAssertTrue(seen("POST", "/image/generate").isEmpty, "没有走文生图接口")
        XCTAssertEqual(requests[0].headers["authorization"], "Bearer key-v")
        XCTAssertEqual(requests[0].headers["content-type"], "application/json")
        let native = try generateBody(requests[0])
        XCTAssertEqual(native["modelId"] as? String, "gpt-image-2-5-flare-edit")
        XCTAssertEqual(native["images"] as? [String], ["data:image/png;base64," + ImageFixtures.pngBase64, "data:image/jpeg;base64," + ImageFixtures.jpegBase64])
        XCTAssertEqual(native["aspect_ratio"] as? String, "16:9")
        XCTAssertEqual(native["resolution"] as? String, "2K")
        XCTAssertNil(native["seed"])
        XCTAssertNil(native["negative_prompt"])

        // 两张引用图各留了一份副本在默认目录，历史里带着它们
        let references = try XCTUnwrap(item["references"] as? [[String: Any]])
        XCTAssertEqual(references.map { $0["image"] as? String }, ["/images/\(id)-ref-1.png", "/images/\(id)-ref-2.jpg"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("images").path).count, 3)
        let (_, history, _) = try await send("/api/images/history")
        let stored = try XCTUnwrap((try object(history)["items"] as? [[String: Any]])?.first?["references"] as? [[String: Any]])
        XCTAssertEqual(stored.map { $0["image"] as? String }, references.map { $0["image"] as? String }, "历史里带着引用图")

        // 记录进请求日志，标成生图
        await expect { self.store.requests.count == 1 }
        XCTAssertEqual(store.requests.first?.kind, .image)
        XCTAssertEqual(store.requests.first?.status, 200)

        let (deleted, _, _) = try await send("/api/images/history/\(id)", method: "DELETE")
        XCTAssertEqual(deleted, 200)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("images").path), [], "引用图的副本随记录一起删")
    }

    func testGenerateWithoutEditCatalogRejectsReferencesBeforeSpendingMoney() async throws {
        try await launchVenice()
        var body: [String: Any] = ["prompt": "x", "images": [ImageFixtures.pngBase64]]
        let (unsupported, unsupportedBody, _) = try await send("/api/images/generate", method: "POST", json: body)
        XCTAssertEqual(unsupported, 400)
        XCTAssertTrue(((try object(unsupportedBody)["error"] as? [String: Any])?["message"] as? String ?? "").contains("不支持引用图"))

        // 换一份带编辑模型的目录
        exposeEditCatalog()
        try await relaunch()
        exposeEditCatalog()

        body["images"] = Array(repeating: ImageFixtures.pngBase64, count: 17)
        let (tooMany, tooManyBody, _) = try await send("/api/images/generate", method: "POST", json: body)
        XCTAssertEqual(tooMany, 400)
        XCTAssertTrue(((try object(tooManyBody)["error"] as? [String: Any])?["message"] as? String ?? "").contains("最多 16 张，传了 17 张"))

        body["images"] = [ImageFixtures.pngBase64, "not an image"]
        let (broken, brokenBody, _) = try await send("/api/images/generate", method: "POST", json: body)
        XCTAssertEqual(broken, 400)
        XCTAssertEqual(((try object(brokenBody)["error"] as? [String: Any])?["message"] as? String ?? ""), "第 2 张引用图不是 PNG / JPEG / WebP 图片")

        // 不带引用图时 auto 只是落回默认比例
        body = ["prompt": "x", "aspect_ratio": "auto"]
        let (auto, _, _) = try await send("/api/images/generate", method: "POST", json: body)
        XCTAssertEqual(auto, 200)
        XCTAssertEqual(try generateBody(try XCTUnwrap(seen("POST", "/image/generate").last))["aspect_ratio"] as? String, "1:1")

        // flux-2-pro 没有同族的编辑模型：带不了图，auto 也无从谈起
        body["images"] = [ImageFixtures.pngBase64]
        body["model"] = "venice/flux-2-pro"
        let (flux, fluxBody, _) = try await send("/api/images/generate", method: "POST", json: body)
        XCTAssertEqual(flux, 400)
        XCTAssertTrue(((try object(fluxBody)["error"] as? [String: Any])?["message"] as? String ?? "").contains("不支持引用图"))

        // 这些失败的请求都没有发到上游
        XCTAssertEqual(seen("POST", "/image/multi-edit").count, 0)
        XCTAssertEqual(seen("POST", "/image/generate").count, 1)
    }

    func testAutoAspectFollowsTheFirstReferenceWhenTheEditModelAllows() async throws {
        try await launchVenice()
        exposeEditCatalog()
        upstream.reply(.binary(status: 200, contentType: "image/jpeg", body: ImageFixtures.jpegData),
                       forSecret: "key-v", method: "POST", path: "/image/multi-edit")
        let (status, body, _) = try await send("/api/images/generate", method: "POST",
                                               json: ["prompt": "x", "aspect_ratio": "auto", "images": [ImageFixtures.pngBase64]] as [String: Any])
        XCTAssertEqual(status, 200, String(String(describing: body).prefix(300)))
        XCTAssertEqual(try generateBody(try XCTUnwrap(seen("POST", "/image/multi-edit").first))["aspect_ratio"] as? String, "auto")
        XCTAssertEqual(try object(body)["aspectRatio"] as? String, "auto", "历史里记下 auto，回填时还是跟随首图")
    }

    func testEditEndpointErrorsArePassedThrough() async throws {
        try await launchVenice()
        exposeEditCatalog()
        upstream.reply(.json(status: 400, body: #"{"error":"model does not support aspect ratio"}"#),
                       forSecret: "key-v", method: "POST", path: "/image/multi-edit")
        let (status, body, _) = try await send("/api/images/generate", method: "POST",
                                               json: ["prompt": "x", "images": [ImageFixtures.pngBase64]] as [String: Any])
        XCTAssertEqual(status, 400)
        XCTAssertTrue(((try object(body)["error"] as? [String: Any])?["message"] as? String ?? "").contains("aspect ratio"))

        // 成功状态但回的不是图片
        upstream.reply(.json(status: 200, body: #"{"images":["!!!not base64!!!"]}"#),
                       forSecret: "key-v", method: "POST", path: "/image/multi-edit")
        let (weird, weirdBody, _) = try await send("/api/images/generate", method: "POST",
                                                   json: ["prompt": "x", "images": [ImageFixtures.pngBase64]] as [String: Any])
        XCTAssertEqual(weird, 502)
        XCTAssertTrue(((try object(weirdBody)["error"] as? [String: Any])?["message"] as? String ?? "").contains("不是图片"))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("images").path).isEmpty, "失败时不留引用图的副本")
    }

    func testMCPGenerateAcceptsLocalFilesAsReferences() async throws {
        try await launchVenice()
        exposeEditCatalog()
        upstream.reply(.binary(status: 200, contentType: "image/jpeg", body: ImageFixtures.jpegData),
                       forSecret: "key-v", method: "POST", path: "/image/multi-edit")
        let file = temporaryDirectory().appendingPathComponent("cat.png")
        try ImageFixtures.pngData.write(to: file)

        // 本地工具手里通常只有文件路径
        let (content, isError) = try await call("image_generate", ["prompt": "add a red hat", "image": file.path])
        XCTAssertFalse(isError, content.first?["text"] as? String ?? "")
        XCTAssertTrue((content.first?["text"] as? String ?? "").contains("已生成 1 张图片"))
        let native = try generateBody(try XCTUnwrap(seen("POST", "/image/multi-edit").first))
        XCTAssertEqual(native["images"] as? [String], ["data:image/png;base64," + ImageFixtures.pngBase64])

        // 读不出来的引用图直接说明是第几张、什么问题，不扣费
        let (missing, missingError) = try await call("image_generate", ["prompt": "x", "images": ["/nope/missing.png"]])
        XCTAssertTrue(missingError)
        XCTAssertTrue((missing.first?["text"] as? String ?? "").contains("第 1 张引用图不是文件，或文件不存在"))
        XCTAssertEqual(seen("POST", "/image/multi-edit").count, 1)
    }

    func testOpenAIShapeProviderReceivesMultipartEdits() async throws {
        let ark = makeArkAccount("方舟", inferenceKey: "key-a")
        try await launchVenice(extra: [ark])
        context.imageModels[ark.id] = [ImageFixtures.imageModel("seedream-x")]
        upstream.reply(.json(status: 200, body: ImageFixtures.openAIGenerate()), forSecret: "key-a", method: "POST", path: "/images/edits")

        // 统一接口：引用图与模型前缀写法不变，换一家供应商照样可用
        let (status, body, _) = try await send("/v1/images/generations", method: "POST",
                                               json: ["prompt": "a boat", "model": "ark/seedream-x", "image": ImageFixtures.pngBase64] as [String: Any])
        XCTAssertEqual(status, 200, String(String(describing: body).prefix(300)))
        XCTAssertEqual(try object(body)["coding_balance"].flatMap { ($0 as? [String: Any])?["provider"] as? String }, "ark")
        let requests = seen("POST", "/images/edits")
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests[0].headers["authorization"], "Bearer key-a")
        XCTAssertTrue(requests[0].headers["content-type"]?.hasPrefix("multipart/form-data; boundary=") == true)
        let form = String(decoding: requests[0].body, as: UTF8.self)
        XCTAssertTrue(form.contains("name=\"model\"\r\n\r\nseedream-x\r\n"))
        XCTAssertTrue(form.contains("name=\"image\"; filename=\"reference-1.png\"\r\nContent-Type: image/png\r\n\r\n"))
        XCTAssertTrue(requests[0].body.range(of: ImageFixtures.pngData) != nil)
    }

    // MARK: 提示词库

    private static let testLibrary = """
    {"version":3,"digest":"abc123def456","negativeCommon":"blurry",
     "sources":[{"id":"awesome","name":"awesome-gpt-image-2","url":"https://github.com/freestylefly/awesome-gpt-image-2","license":"MIT","author":"freestylefly"},
                {"id":"builtin","name":"精选预设"}],
     "categories":[{"id":"cat-poster","name":"海报与排版","source":"awesome"},{"id":"landscape","name":"风景自然"},{"id":"custom","name":"我添加的"}],
     "templates":[{"id":"poster-layout-system","title":"海报排版系统","category":"cat-poster","tags":["Poster"],"useWhen":"用于活动海报",
                   "guidance":["先定网格"],"pitfalls":["别塞太多字"],"exampleCases":["case1","case2"]}],
     "items":[
       {"id":"case1","source":"awesome","category":"cat-poster","title":"咖啡店开业海报","prompt":"A minimal coffee shop opening poster with bold typography",
        "tags":["Poster","Typography"],"image":"/thumbs/case1.jpg","credit":"@someone","sourceURL":"https://x.com/someone/status/1","featured":true},
       {"id":"case2","source":"awesome","category":"cat-poster","title":"音乐节海报","prompt":"music festival poster, neon colors",
        "tags":["Poster"],"image":"/thumbs/case2.jpg","credit":"@someone","sourceURL":"https://x.com/someone/status/2"},
       {"id":"l1","category":"landscape","title":"雪山湖泊日出","prompt":"majestic snow-capped mountain range, alpine lake at sunrise","tags":["日出"]}
     ]}
    """

    /// 把一份提示词库放进工作台目录后重建网关：提示词库在网关启动时读取
    private func launchWithPromptLibrary() async throws {
        store.stop(status: nil)
        try Self.testLibrary.write(to: web.appendingPathComponent("prompts.json"), atomically: true, encoding: .utf8)
        let thumbs = web.appendingPathComponent("thumbs", isDirectory: true)
        try FileManager.default.createDirectory(at: thumbs, withIntermediateDirectories: true)
        try ImageFixtures.jpegData.write(to: thumbs.appendingPathComponent("case1.jpg"))
        store = GatewayStore(context: context, secrets: InMemorySecretStore(), defaults: defaults,
                             directory: directory, webRoot: web, log: { _ in })
        await store.start()
        try await launchVenice()
    }

    func testPromptLibraryEndpoints() async throws {
        try await launchWithPromptLibrary()

        let (_, libraryBody, _) = try await send("/api/images/prompts")
        let library = try object(libraryBody)
        let items = try XCTUnwrap(library["items"] as? [[String: Any]])
        XCTAssertEqual(items.map { $0["id"] as? String }, ["case1", "case2", "l1"])
        XCTAssertEqual(items[0]["image"] as? String, "/thumbs/case1.jpg")
        XCTAssertEqual(items[0]["credit"] as? String, "@someone")
        XCTAssertEqual(items[0]["featured"] as? Bool, true)
        XCTAssertNil(items[2]["image"], "没有预览图的条目不带这个字段")
        XCTAssertEqual(library["negativeCommon"] as? String, "blurry")
        XCTAssertEqual(library["digest"] as? String, "abc123def456")
        XCTAssertEqual((library["sources"] as? [[String: Any]])?.count, 2)
        XCTAssertEqual((library["templates"] as? [[String: Any]])?.first?["title"] as? String, "海报排版系统")
        XCTAssertEqual((library["categories"] as? [[String: Any]])?.map { $0["name"] as? String }, ["海报与排版", "风景自然", "我添加的"])
        XCTAssertEqual((library["favorites"] as? [String]) ?? [], [])

        // 搜索：中文标题、英文正文、分类
        let (_, searchBody, _) = try await send("/api/images/prompts/search?q=coffee&limit=5")
        let found = try XCTUnwrap(try object(searchBody)["items"] as? [[String: Any]])
        XCTAssertEqual(found.map { $0["id"] as? String }, ["case1"])
        XCTAssertNil(found[0]["prompt"], "搜索结果不带全文")
        XCTAssertEqual(found[0]["snippet"] as? String, "A minimal coffee shop opening poster with bold typography")
        let (_, byCategory, _) = try await send("/api/images/prompts/search?category=cat-poster")
        XCTAssertEqual((try object(byCategory)["items"] as? [[String: Any]])?.count, 2)
        let (_, encoded, _) = try await send("/api/images/prompts/search?q=%E9%9F%B3%E4%B9%90%E8%8A%82")
        XCTAssertEqual((try object(encoded)["items"] as? [[String: Any]])?.map { $0["id"] as? String }, ["case2"], "查询串做 percent-decoding")

        // 详情：全文、相似提示词、这类画面的写法指南
        let (_, detailBody, _) = try await send("/api/images/prompts/case1")
        let detail = try object(detailBody)
        XCTAssertEqual(detail["prompt"] as? String, "A minimal coffee shop opening poster with bold typography")
        XCTAssertEqual((detail["similar"] as? [[String: Any]])?.map { $0["id"] as? String }, ["case2"])
        let templates = try XCTUnwrap(detail["templates"] as? [[String: Any]])
        XCTAssertEqual(templates.map { $0["id"] as? String }, ["poster-layout-system"])
        XCTAssertEqual(templates[0]["guidance"] as? [String], ["先定网格"])
        XCTAssertEqual(templates[0]["pitfalls"] as? [String], ["别塞太多字"])
        let (missing, _, _) = try await send("/api/images/prompts/nope")
        XCTAssertEqual(missing, 404)

        // 收藏：写 on 就按 on，不写就取反；落盘后重建网关还在
        let (toggled, toggledBody, _) = try await send("/api/images/prompts/case2/favorite", method: "POST", json: [:] as [String: Any])
        XCTAssertEqual(toggled, 200)
        XCTAssertEqual(try object(toggledBody)["on"] as? Bool, true)
        XCTAssertEqual(try object(toggledBody)["favorites"] as? [String], ["case2"])
        let (off, _, _) = try await send("/api/images/prompts/case2/favorite", method: "POST", json: ["on": false] as [String: Any])
        XCTAssertEqual(off, 200)
        _ = try await send("/api/images/prompts/case2/favorite", method: "POST", json: ["on": true] as [String: Any])
        let (_, favoritesBody, _) = try await send("/api/images/prompts/search?favorites=1")
        XCTAssertEqual((try object(favoritesBody)["items"] as? [[String: Any]])?.map { $0["id"] as? String }, ["case2"])
        let (unknown, _, _) = try await send("/api/images/prompts/nope/favorite", method: "POST", json: [:] as [String: Any])
        XCTAssertEqual(unknown, 404)

        // 自己加的也能收藏；删掉后收藏跟着去掉
        let (added, addedBody, _) = try await send("/api/images/prompts", method: "POST",
                                                   json: ["title": "夜景", "prompt": "city night", "tags": ["夜景", "城市"]])
        XCTAssertEqual(added, 200)
        let promptID = try XCTUnwrap(try object(addedBody)["id"] as? String)
        _ = try await send("/api/images/prompts/\(promptID)/favorite", method: "POST", json: ["on": true] as [String: Any])
        XCTAssertEqual(ImageService(dataDirectory: directory, webRoot: web).favorites(), [promptID, "case2"], "收藏已落盘")
        _ = try await send("/api/images/prompts/\(promptID)", method: "DELETE")
        XCTAssertEqual(ImageService(dataDirectory: directory, webRoot: web).favorites(), ["case2"])
    }

    func testThumbsAreServedPubliclyAndCached() async throws {
        try await launchWithPromptLibrary()
        let (status, data, headers) = try await sendRaw("/thumbs/case1.jpg")
        XCTAssertEqual(status, 200)
        XCTAssertEqual(data, ImageFixtures.jpegData)
        XCTAssertEqual(headers["content-type"], "image/jpeg")
        XCTAssertEqual(headers["cache-control"], "public, max-age=31536000, immutable")
        // 工作台页面自己不带版本号，照常可以重新验证
        let (home, _, homeHeaders) = try await sendRaw("/")
        XCTAssertEqual(home, 200)
        XCTAssertEqual(homeHeaders["cache-control"], "no-store")
        // 提示词库的数据文件不对外：只走需要 Key 的接口
        let (leak, _, _) = try await sendRaw("/prompts.json")
        XCTAssertEqual(leak, 401)

        // 不能借缩略图目录读到别的文件
        try "secret".write(to: directory.appendingPathComponent("client-keys.json"), atomically: true, encoding: .utf8)
        let port = try XCTUnwrap(store.listenPort)
        for target in ["/thumbs/../client-keys.json", "/thumbs/%2e%2e/index.html", "/thumbs/..%2findex.html", "/thumbs/missing.jpg", "/thumbs/"] {
            let raw = RawClient(port: port)
            defer { raw.cancel() }
            try await raw.connect()
            try await raw.send("GET \(target) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n")
            let response = string(await raw.receiveResponse())
            XCTAssertTrue(response.contains(" 404 ") || response.contains(" 401 "), "\(target) → \(response.prefix(40))")
            XCTAssertFalse(response.contains("secret"), target)
        }
    }

    /// 应用里更新的提示词库的图片：缩略图与看过的原图对外公开，但只能取到这两类图片，别的文件、别的类型都不给
    func testImportedLibraryFilesAreServedPubliclyAndCannotEscape() async throws {
        try await launchVenice()
        let library = store.imageService.promptLibraryDirectory
        try FileManager.default.createDirectory(at: library.appendingPathComponent("thumbs"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: library.appendingPathComponent("originals"), withIntermediateDirectories: true)
        try ImageFixtures.jpegData.write(to: library.appendingPathComponent("thumbs/case1.jpg"))
        try ImageFixtures.pngData.write(to: library.appendingPathComponent("originals/case1.png"))
        try "secret".write(to: library.appendingPathComponent("library.json"), atomically: true, encoding: .utf8)
        try "secret".write(to: library.appendingPathComponent("originals/notes.txt"), atomically: true, encoding: .utf8)
        try "secret".write(to: directory.appendingPathComponent("client-keys.json"), atomically: true, encoding: .utf8)

        let (thumb, thumbData, thumbHeaders) = try await sendRaw("/library/thumbs/case1.jpg")
        XCTAssertEqual(thumb, 200)
        XCTAssertEqual(thumbData, ImageFixtures.jpegData)
        XCTAssertEqual(thumbHeaders["content-type"], "image/jpeg")
        XCTAssertEqual(thumbHeaders["cache-control"], "public, max-age=31536000, immutable")
        XCTAssertEqual(thumbHeaders["x-content-type-options"], "nosniff")
        let (original, originalData, originalHeaders) = try await sendRaw("/library/originals/case1.png")
        XCTAssertEqual(original, 200)
        XCTAssertEqual(originalData, ImageFixtures.pngData)
        XCTAssertEqual(originalHeaders["content-type"], "image/png")
        XCTAssertEqual(originalHeaders["cache-control"], "public, max-age=86400")
        XCTAssertEqual(originalHeaders["x-content-type-options"], "nosniff")

        let port = try XCTUnwrap(store.listenPort)
        let refused = ["/library/thumbs/../client-keys.json", "/library/thumbs/..%2fclient-keys.json", "/library/thumbs/%2e%2e%2flibrary.json",
                       "/library/originals/..%2f..%2fclient-keys.json", "/library/library.json", "/library/originals/notes.txt",
                       "/library/other/case1.jpg", "/library/thumbs/", "/library/thumbs/missing.jpg", "/library/thumbs/sub/x.jpg", "/library/thumbs/.."]
        for target in refused {
            let raw = RawClient(port: port)
            defer { raw.cancel() }
            try await raw.connect()
            try await raw.send("GET \(target) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n")
            let response = string(await raw.receiveResponse())
            XCTAssertTrue(response.contains(" 404 "), "\(target) → \(response.prefix(60))")
            XCTAssertFalse(response.contains("secret"), target)
        }
    }

    /// 工作台里的「更新提示词库」：网关在后台从各处取回、落盘，之后库换成新的；看大图时按需取回原图
    func testPromptLibraryUpdateAndOriginalEndpoints() async throws {
        try await launchWithPromptLibrary()
        let awesome = PromptSourceDefinition.all[0]
        let site = PromptWeb()
        site.set(awesome.raw + "/data/cases.json", Data(#"""
            {"cases":[{"id":2,"title":"音乐节海报","image":"/images/case2.jpg","category":"Poster","styles":["Poster"],"scenes":["music"],"prompt":"music festival poster, neon colors"},
                      {"id":7,"title":"夜城海报","image":"/images/case7.jpg","category":"Poster","styles":["Poster"],"scenes":["night"],"prompt":"night city poster, glowing windows"}]}
            """#.utf8))
        site.set(awesome.raw + "/data/style-library.json", Data(#"{"categories":[{"id":"cat-poster","value":"Poster","title":{"zh":"海报与排版","en":"Poster"}},{"id":"cat-landscape","value":"Landscape","title":{"zh":"风景","en":"Landscape"}}]}"#.utf8))
        site.set(awesome.raw + "/data/images/case7.jpg", ImageFixtures.jpegData)
        // 其余几家都没登记：取不到，照常算失败，不影响 awesome
        store.imageService.installPromptUpdater(ImagePromptUpdater(fetcher: { try site.fetch($0) }))
        let (_, before, _) = try await send("/api/images/prompts")
        XCTAssertEqual(try object(before)["importedAt"] as? String, "", "还没更新过：用的是随应用打包的")

        let (started, startedBody, _) = try await send("/api/images/prompts/update", method: "POST", json: [:] as [String: Any])
        XCTAssertEqual(started, 200)
        XCTAssertTrue(try object(startedBody)["running"] as? Bool == true, "已经在后台跑起来，立刻回进度")
        var status: [String: Any] = [:]
        for _ in 0..<100 {
            let (_, body, _) = try await send("/api/images/prompts/update")
            status = try object(body)
            if status["running"] as? Bool != true { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(status["running"] as? Bool, false)
        XCTAssertNil(status["error"])
        let sources = try XCTUnwrap(status["sources"] as? [[String: Any]])
        XCTAssertEqual(sources.first?["status"] as? String, "done")
        XCTAssertEqual(sources.first?["count"] as? Int, 2)
        XCTAssertEqual(sources.first?["added"] as? Int, 1)
        XCTAssertEqual(sources.first?["updated"] as? Int, 1)
        XCTAssertEqual(sources.dropFirst().filter { $0["status"] as? String == "failed" }.count, 6)
        let result = try object(status["result"])
        XCTAssertEqual(result["total"] as? Int, 3, "两条案例加一条预设")
        XCTAssertEqual((result["failedSources"] as? [String])?.count, 6)

        // 库换成了新的：应用里导入的时间有了，新案例的缩略图在 /library/ 下，旧案例沿用打包的缩略图
        let (_, libraryBody, _) = try await send("/api/images/prompts")
        let library = try object(libraryBody)
        XCTAssertFalse((library["importedAt"] as? String ?? "").isEmpty)
        XCTAssertNotEqual(library["digest"] as? String, "abc123def456", "摘要跟着内容变，缩略图的地址不会用旧的")
        let items = try XCTUnwrap(library["items"] as? [[String: Any]])
        XCTAssertEqual(items.map { $0["id"] as? String }, ["case2", "case7", "l1"])
        XCTAssertEqual(items[0]["image"] as? String, "/thumbs/case2.jpg")
        XCTAssertEqual(items[1]["image"] as? String, "/library/thumbs/case7.jpg")
        XCTAssertEqual(items[1]["original"] as? String, awesome.raw + "/data/images/case7.jpg")
        XCTAssertEqual((library["categories"] as? [[String: Any]])?.map { $0["id"] as? String }, ["cat-poster", "cat-landscape", "landscape", "custom"],
                       "来源的分类，后面跟着预设自己的分类")
        let (thumb, thumbData, thumbHeaders) = try await sendRaw("/library/thumbs/case7.jpg")
        XCTAssertEqual(thumb, 200)
        XCTAssertEqual(thumbHeaders["content-type"], "image/jpeg")
        XCTAssertEqual(ImagePromptThumbnails.size(of: thumbData)?.width, 2, "下载的图缩成了缩略图（2×2 的图不再放大）")

        // 看原图：第一次去来源取回并缓存，之后直接给
        let (original, originalBody, _) = try await send("/api/images/prompts/case7/original", method: "POST", json: [:] as [String: Any])
        XCTAssertEqual(original, 200)
        XCTAssertEqual(try object(originalBody)["url"] as? String, "/library/originals/case7.jpg")
        XCTAssertEqual(try object(originalBody)["width"] as? Int, 2)
        let (file, fileData, _) = try await sendRaw("/library/originals/case7.jpg")
        XCTAssertEqual(file, 200)
        XCTAssertEqual(fileData, ImageFixtures.jpegData, "原图原样保存")
        _ = try await send("/api/images/prompts/case7/original", method: "POST", json: [:] as [String: Any])
        XCTAssertEqual(site.hits(awesome.raw + "/data/images/case7.jpg"), 2, "缩略图一次、原图一次")
        let (missing, _, _) = try await send("/api/images/prompts/nope/original", method: "POST", json: [:] as [String: Any])
        XCTAssertEqual(missing, 404)
        let (none, noneBody, _) = try await send("/api/images/prompts/l1/original", method: "POST", json: [:] as [String: Any])
        XCTAssertEqual(none, 502)
        XCTAssertTrue(errorMessage(noneBody).contains("原图"), errorMessage(noneBody))
        // 不带 Key 取不到
        let (unauthorized, _, _) = try await send("/api/images/prompts/update", authorized: false)
        XCTAssertEqual(unauthorized, 401)

        // 重建网关：导入的那份还在，比打包的新，接着用
        store.stop(status: nil)
        let reloaded = ImageService(dataDirectory: directory, webRoot: web)
        XCTAssertEqual(reloaded.promptLibrary().items.map { $0.id }, ["case2", "case7", "l1"])
        XCTAssertTrue(reloaded.setFavorite(id: "case7", on: true), "新导入的也能收藏")
        XCTAssertTrue(reloaded.promptUpdateStatus().running == false)
    }

    func testMCPPromptToolsSearchThenGet() async throws {
        try await launchWithPromptLibrary()
        let (search, searchError) = try await call("image_prompt_search", ["query": "咖啡"])
        XCTAssertFalse(searchError)
        let found = try object(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(search.first?["text"] as? String).utf8)))
        let items = try XCTUnwrap(found["items"] as? [[String: Any]])
        XCTAssertEqual(items.map { $0["id"] as? String }, ["case1"])
        XCTAssertEqual(items[0]["categoryName"] as? String, "海报与排版")
        XCTAssertEqual(items[0]["image"] as? String, store.baseURL + "/thumbs/case1.jpg?v=abc123def456", "预览图给完整地址，按库的摘要带版本")
        XCTAssertNil(items[0]["prompt"], "搜索结果不带全文")
        XCTAssertEqual((found["categories"] as? [String: String])?["cat-poster"], "海报与排版")

        let (english, _) = try await call("image_prompt_search", ["query": "poster", "limit": 1])
        let limited = try object(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(english.first?["text"] as? String).utf8)))
        XCTAssertEqual((limited["items"] as? [[String: Any]])?.count, 1)

        // 先收藏再让 MCP 只看收藏：在工作台里整理好的提示词，写脚本时直接拿来用
        _ = try await send("/api/images/prompts/case2/favorite", method: "POST", json: ["on": true] as [String: Any])
        let (favorites, _) = try await call("image_prompt_search", ["favorites": true])
        let starred = try object(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(favorites.first?["text"] as? String).utf8)))
        XCTAssertEqual((starred["items"] as? [[String: Any]])?.map { $0["id"] as? String }, ["case2"])

        let (detail, detailError) = try await call("image_prompt_get", ["id": "case1"])
        XCTAssertFalse(detailError)
        let full = try object(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(detail.first?["text"] as? String).utf8)))
        XCTAssertEqual(full["prompt"] as? String, "A minimal coffee shop opening poster with bold typography")
        XCTAssertEqual(full["credit"] as? String, "@someone")
        XCTAssertEqual((full["similar"] as? [[String: Any]])?.map { $0["id"] as? String }, ["case2"])
        let templates = try XCTUnwrap(full["templates"] as? [[String: Any]])
        XCTAssertEqual(templates[0]["useWhen"] as? String, "用于活动海报")
        XCTAssertEqual(templates[0]["guidance"] as? [String], ["先定网格"])
        XCTAssertEqual(templates[0]["pitfalls"] as? [String], ["别塞太多字"])

        let (missing, missingError) = try await call("image_prompt_get", ["id": "nope"])
        XCTAssertTrue(missingError)
        XCTAssertTrue((missing.first?["text"] as? String ?? "").contains("image_prompt_search"))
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
        // 工作台的脚本与样式在 /assets/ 下，文件名带内容摘要
        try FileManager.default.createDirectory(at: web.appendingPathComponent("assets"), withIntermediateDirectories: true)
        try "window.key = \"__CB_CLIENT_KEY__\";".write(to: web.appendingPathComponent("assets/app-abc123.js"), atomically: true, encoding: .utf8)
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
        let (script, scriptResponse) = try await client.data(for: URLRequest(url: URL(string: store.baseURL + "/assets/app-abc123.js")!))
        XCTAssertEqual(string(script), "window.key = \"__CB_CLIENT_KEY__\";", "脚本文件原样返回，占位符不替换")
        XCTAssertTrue((scriptResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("text/javascript") == true)
        XCTAssertEqual((scriptResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "Cache-Control"), "public, max-age=31536000, immutable")
        // 工作台根目录下的别的文件不归生图入口管：没有 Key 取不到
        let (hidden, _, _) = try await send("/app.js", authorized: false)
        XCTAssertEqual(hidden, 401)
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

    // MARK: 提示词优化

    /// 在 launchVenice 的基础上给账户登记几个对话模型，并安排好对话接口的应答。
    /// 清单里故意混进别的文本模型和一个图片模型：验证优化只用指定的那两个
    private func launchWithChat(reply: MockUpstream.Reply? = nil, extra: [Account] = []) async throws {
        try await launchVenice(extra: extra)
        let account = try XCTUnwrap(context.accounts.first)
        context.catalog[account.id] = [
            ImageFixtures.textModel("claude-opus-5-5", priceIn: 4, priceOut: 20),
            ImageFixtures.textModel("qwen3-235b-a22b-instruct-2507", priceIn: 0.15, priceOut: 0.75),
            ImageFixtures.textModel("deepseek-v4-1-flash-1017", priceIn: 0.3, priceOut: 1.2),
            ImageFixtures.textModel("llama-3.3-70b", priceIn: 0.7, priceOut: 2.8),
            ImageFixtures.imageModel("gpt-image-2-5-flare"),
        ]
        context.models[account.id] = ["deepseek-v4-1-flash-1017", "claude-opus-5-5"]
        upstream.reply(reply ?? .json(status: 200, body: ImageFixtures.chatCompletion()), forSecret: "key-v", method: "POST", path: "/chat/completions")
    }

    /// 按地址回内容的假站点，给「更新提示词库」用；记下每个地址取了几次
    private final class PromptWeb: @unchecked Sendable {
        private let lock = NSLock()
        private var files: [String: Data] = [:]
        private var counts: [String: Int] = [:]

        func set(_ url: String, _ data: Data) {
            lock.lock()
            files[url] = data
            lock.unlock()
        }

        func fetch(_ url: URL) throws -> Data {
            lock.lock()
            defer { lock.unlock() }
            counts[url.absoluteString, default: 0] += 1
            guard let data = files[url.absoluteString] else { throw ImagePromptUpdater.Failure.http(404) }
            return data
        }

        func hits(_ url: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return counts[url] ?? 0
        }
    }

    private func errorMessage(_ body: Any?) -> String {
        ((body as? [String: Any])?["error"] as? [String: Any])?["message"] as? String ?? "\(String(describing: body).prefix(200))"
    }

    private func refine(_ json: [String: Any], file: StaticString = #filePath, line: UInt = #line) async throws -> (Int, [String: Any]) {
        let (status, body, _) = try await send("/api/images/refine", method: "POST", json: json)
        return (status, try object(body, file: file, line: line))
    }

    func testRefineOptionsListDirectionsAndOnlyTheTwoModels() async throws {
        try await launchWithChat()
        let (status, body, _) = try await send("/api/images/refine/options")
        XCTAssertEqual(status, 200)
        let result = try object(body)
        let directions = try XCTUnwrap(result["directions"] as? [[String: Any]])
        XCTAssertEqual(directions.map { $0["id"] as? String },
                       ["embed", "detail", "realistic", "composition", "style", "light", "concise", "text", "fix", "translate", "custom"])
        XCTAssertEqual(directions.first?["noteRequired"] as? Bool, true, "套用风格必须写指定内容")
        XCTAssertEqual(directions.first?["noteLabel"] as? String, "指定内容")
        XCTAssertEqual(directions.first?["name"] as? String, "套用风格，嵌入指定内容")
        XCTAssertTrue((directions[1]["hint"] as? String ?? "").contains("细节"))

        let models = try XCTUnwrap(result["models"] as? [[String: Any]])
        XCTAssertEqual(models.map { $0["ref"] as? String }, ["venice/deepseek-v4-1-flash-1017", "venice/claude-opus-5-5"],
                       "只列指定的两个，按指定的顺序；目录里的其他模型与图片模型都不出现")
        XCTAssertEqual(models.first?["priceIn"] as? Double, 0.3)
        XCTAssertEqual(models.first?["currency"] as? String, "usd")
        XCTAssertEqual(models.first?["providerName"] as? String, "Venice")
        XCTAssertEqual(result["default"] as? String, "venice/deepseek-v4-1-flash-1017", "排在前面的是默认模型")
        XCTAssertFalse("\(result)".contains("key-v"), "不返回任何 Key")

        // 目录里只有第二个：它就是默认
        let account = try XCTUnwrap(context.accounts.first)
        context.catalog[account.id] = [ImageFixtures.textModel("claude-opus-5-5", priceIn: 4, priceOut: 20), ImageFixtures.textModel("llama-3.3-70b", priceIn: 0.7, priceOut: 2.8)]
        var (_, onlyBody, _) = try await send("/api/images/refine/options")
        var only = try object(onlyBody)
        XCTAssertEqual((only["models"] as? [[String: Any]])?.map { $0["ref"] as? String }, ["venice/claude-opus-5-5"])
        XCTAssertEqual(only["default"] as? String, "venice/claude-opus-5-5")

        // 两个都没有：方向照常列出，模型为空
        context.catalog = [:]
        (_, onlyBody, _) = try await send("/api/images/refine/options")
        only = try object(onlyBody)
        XCTAssertEqual((only["models"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual(only["default"] as? String, "")
        XCTAssertEqual((only["directions"] as? [[String: Any]])?.count, 11)
        XCTAssertTrue((only["unavailable"] as? String ?? "").contains("deepseek-v4-1-flash-1017 与 claude-opus-5-5"), "说明缺的是哪两个模型")
    }

    func testRefineProducesANewPromptThroughTheChatEndpoint() async throws {
        try await launchWithChat()
        let (status, result) = try await refine(["prompt": "一只猫", "direction": "detail", "note": "保留留白"])
        XCTAssertEqual(status, 200, errorMessage(result))
        XCTAssertEqual(result["prompt"] as? String, "a cat on a sofa")
        XCTAssertEqual(result["model"] as? String, "venice/deepseek-v4-1-flash-1017", "不指定模型就用排在前面的那个")
        XCTAssertEqual(result["direction"] as? String, "detail")
        XCTAssertEqual((result["usage"] as? [String: Any])?["input"] as? Int, 12)
        XCTAssertEqual((result["usage"] as? [String: Any])?["output"] as? Int, 34)
        XCTAssertGreaterThan(result["ms"] as? Int ?? 0, 0)
        XCTAssertEqual((result["cost"] as? [String: Any])?["currency"] as? String, "usd")
        XCTAssertEqual((result["cost"] as? [String: Any])?["amount"] as? Double ?? 0, 0.0012, accuracy: 1e-9, "上游报了花费就用上游的")

        // 发到上游的是一条非流式对话请求：模型不带供应商前缀，参考提示词在最后
        let sent = try XCTUnwrap(seen("POST", "/chat/completions").first)
        XCTAssertEqual(sent.headers["authorization"], "Bearer key-v")
        XCTAssertEqual(sent.headers["content-type"], "application/json")
        let sentBody = try generateBody(sent)
        XCTAssertEqual(sentBody["model"] as? String, "deepseek-v4-1-flash-1017")
        XCTAssertEqual(sentBody["stream"] as? Bool, false)
        XCTAssertEqual(sentBody["temperature"] as? Double, 0.7)
        let tuning = try XCTUnwrap(sentBody["venice_parameters"] as? [String: Any])
        XCTAssertEqual(tuning["enable_web_search"] as? String, "off")
        XCTAssertEqual(tuning["include_venice_system_prompt"] as? Bool, false)
        XCTAssertEqual(tuning["strip_thinking_response"] as? Bool, true)
        let messages = try XCTUnwrap(sentBody["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.map { $0["role"] as? String }, ["system", "user"])
        XCTAssertEqual(messages.first?["content"] as? String, PromptRefine.systemPrompt)
        let user = try XCTUnwrap(messages.last?["content"] as? String)
        XCTAssertTrue(user.hasPrefix("【优化方向】\n丰富细节\n\n【改写要求】\n"))
        XCTAssertTrue(user.contains("\n补充要求：保留留白\n"))
        XCTAssertTrue(user.hasSuffix("【参考提示词】\n一只猫"))

        // 照常记入请求日志：记在发起的客户端 Key 名下，是一条对话请求
        await expect { self.store.requests.contains { $0.client == "测试" && $0.kind == .chat } }
        let record = try XCTUnwrap(store.requests.first { $0.client == "测试" && $0.kind == .chat })
        XCTAssertEqual(record.model, "deepseek-v4-1-flash-1017")
        XCTAssertEqual(record.provider, .venice)
        XCTAssertEqual(record.usage?.input, 12)
        XCTAssertEqual(record.usage?.output, 34)
        XCTAssertEqual(record.attempts.count, 1)
        XCTAssertEqual(record.error, nil)

        // 指定第二个模型：按「供应商/模型」锁定，模型名在请求体里不带前缀
        let (picked, pickedResult) = try await refine(["prompt": "一只猫", "direction": "fix", "model": "claude-opus-5-5"])
        XCTAssertEqual(picked, 200, errorMessage(pickedResult))
        XCTAssertEqual(pickedResult["model"] as? String, "venice/claude-opus-5-5")
        XCTAssertEqual(try generateBody(try XCTUnwrap(seen("POST", "/chat/completions").last))["model"] as? String, "claude-opus-5-5")
    }

    func testEmbedSendsTheContentAndTheStyleTemplate() async throws {
        try await launchWithChat(reply: .json(status: 200, body: ImageFixtures.chatCompletion("Role: 深海图鉴设计师。\nTask: 大王乌贼的图鉴…")))
        let template = "Role: Infographic designer.\nTask: Create a \"{argument name=\"主题\" default=\"海洋生物\"}\" infographic.\nAspect Ratio: 3:4."
        let (status, result) = try await refine(["prompt": template, "direction": "embed", "note": "深海图鉴，主角是大王乌贼，标题「大王乌贼」"])
        XCTAssertEqual(status, 200, errorMessage(result))
        XCTAssertEqual(result["prompt"] as? String, "Role: 深海图鉴设计师。\nTask: 大王乌贼的图鉴…")
        XCTAssertEqual(result["direction"] as? String, "embed")

        let sentBody = try generateBody(try XCTUnwrap(seen("POST", "/chat/completions").last))
        let user = try XCTUnwrap((sentBody["messages"] as? [[String: Any]])?.last?["content"] as? String)
        XCTAssertTrue(user.hasPrefix("【优化方向】\n套用风格，嵌入指定内容\n\n【改写要求】\n"))
        XCTAssertTrue(user.contains("\n\n【指定内容】\n深海图鉴，主角是大王乌贼，标题「大王乌贼」\n\n【参考提示词（风格模板）】\n"))
        XCTAssertTrue(user.hasSuffix(template), "模板原样交给模型")
        XCTAssertEqual(sentBody["temperature"] as? Double, 0.5)
    }

    func testRefineEstimatesCostWhenUpstreamDoesNotReportIt() async throws {
        try await launchWithChat(reply: .json(status: 200, body: ImageFixtures.chatCompletion("x", input: 10_000, output: 500, cost: nil)))
        let (_, result) = try await refine(["prompt": "一只猫", "direction": "style"])
        let cost = result["cost"] as? [String: Any]
        XCTAssertEqual(cost?["amount"] as? Double ?? 0, 0.0036, accuracy: 1e-9, "按登记的单价估：一万输入 × $0.3 + 五百输出 × $1.2（每百万 tokens）")
        XCTAssertEqual(cost?["currency"] as? String, "usd")
    }

    func testRefineRejectsBadInputBeforeSpendingMoney() async throws {
        try await launchWithChat()
        let cases: [([String: Any], String)] = [
            (["prompt": " ", "direction": "detail"], "不能为空"),
            (["prompt": "一只猫"], "优化方向"),
            (["prompt": "一只猫", "direction": "nope"], "优化方向"),
            (["prompt": "一只猫", "direction": "custom"], "优化要求"),
            (["prompt": "一只猫", "direction": "embed"], "指定内容"),
            (["prompt": "一只猫", "direction": "detail", "model": "qwen3-235b-a22b-instruct-2507"], "不支持的模型"),
            (["prompt": "一只猫", "direction": "detail", "model": "gpt-image-2-5-flare"], "不支持的模型"),
        ]
        for (json, expected) in cases {
            let (status, body, _) = try await send("/api/images/refine", method: "POST", json: json)
            XCTAssertEqual(status, 400, "\(json)")
            XCTAssertTrue(errorMessage(body).contains(expected), "\(json) → \(errorMessage(body))")
        }

        // 请求体不是 JSON 对象
        var raw = URLRequest(url: URL(string: store.baseURL + "/api/images/refine")!)
        raw.httpMethod = "POST"
        raw.httpBody = Data("prompt=一只猫".utf8)
        raw.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await client.data(for: raw)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 400)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("JSON"))

        // 没有 Key 进不来；以上都没有发到上游
        let (unauthorized, _, _) = try await send("/api/images/refine", method: "POST",
                                                  json: ["prompt": "一只猫", "direction": "embed", "note": "x"], authorized: false)
        XCTAssertEqual(unauthorized, 401)
        XCTAssertTrue(seen("POST", "/chat/completions").isEmpty)
    }

    func testRefineFailuresAreReportedWithoutLeakingTheKey() async throws {
        try await launchWithChat(reply: .json(status: 500, body: #"{"error":{"message":"boom, your key is key-v"}}"#))
        // 上游出错：换成 502，说明里带着脱敏后的上游摘要
        let (status, body, _) = try await send("/api/images/refine", method: "POST",
                                               json: ["prompt": "一只猫", "direction": "concise"])
        XCTAssertEqual(status, 502)
        let message = errorMessage(body)
        XCTAssertTrue(message.contains("HTTP 500"), message)
        XCTAssertTrue(message.contains("boom"), message)
        XCTAssertFalse(message.contains("key-v"), "上游回显的凭据要抹掉：\(message)")

        // 账户因上游故障进入冷却，又没有别的账户可转移：503，并说明最早什么时候恢复
        let (cooling, coolingBody, headers) = try await send("/api/images/refine", method: "POST",
                                                             json: ["prompt": "一只猫", "direction": "concise"])
        XCTAssertEqual(cooling, 503)
        let coolingMessage = errorMessage(coolingBody)
        XCTAssertTrue(coolingMessage.contains("Coding Balance：Venice"), coolingMessage)
        XCTAssertTrue(coolingMessage.contains("恢复"), coolingMessage)
        XCTAssertEqual(headers["retry-after"], "30", "冷却时间不长时带上 Retry-After")
        XCTAssertEqual(seen("POST", "/chat/completions").count, 1, "冷却期间不再发往上游")
        await expect { self.store.requests.filter { $0.kind == .chat }.count == 2 }
        // 请求日志新的在前：最新这条没有发往上游，带着「全部不可用」的说明
        let newest = try XCTUnwrap(store.requests.first { $0.kind == .chat })
        XCTAssertEqual(newest.attempts.isEmpty, true, "没发出去就没有尝试")
        XCTAssertTrue(newest.error?.contains("不可用") == true, newest.error ?? "没有说明")
    }

    func testRefinePassesRequestRejectionsThrough() async throws {
        try await launchWithChat(reply: .json(status: 404, body: #"{"error":"model not found"}"#))
        // 模型不存在、限流、余额不足说的是请求与账户，状态码照常交给调用方
        let (status, body, _) = try await send("/api/images/refine", method: "POST", json: ["prompt": "一只猫", "direction": "light"])
        XCTAssertEqual(status, 404)
        XCTAssertTrue(errorMessage(body).contains("model not found"))
    }

    func testRefineCredentialRejectionBecomes502() async throws {
        try await launchWithChat(reply: .json(status: 401, body: #"{"error":"unauthorized"}"#))
        let (status, body, _) = try await send("/api/images/refine", method: "POST", json: ["prompt": "一只猫", "direction": "light"])
        XCTAssertEqual(status, 502)
        let message = errorMessage(body)
        XCTAssertTrue(message.contains("账户凭据"), message)
        XCTAssertTrue(message.contains("HTTP 401"), message)
    }

    func testRefineNeedsOneOfTheTwoModelsOnARoutableAccount() async throws {
        try await launchVenice()
        let account = try XCTUnwrap(context.accounts.first)
        // 账户可调度，但一个能用的模型都没登记：说明里点出只支持哪两个
        let (empty, emptyBody, _) = try await send("/api/images/refine", method: "POST", json: ["prompt": "一只猫", "direction": "embed", "note": "大王乌贼"])
        XCTAssertEqual(empty, 503)
        XCTAssertTrue(errorMessage(emptyBody).contains("deepseek-v4-1-flash-1017 与 claude-opus-5-5"), errorMessage(emptyBody))

        // 登记了别的对话模型，但不是指定的两个：还是不可用
        context.catalog[account.id] = [ImageFixtures.textModel("llama-3.3-70b", priceIn: 0.7, priceOut: 2.8)]
        var (_, idleBody, _) = try await send("/api/images/refine", method: "POST", json: ["prompt": "一只猫", "direction": "embed", "note": "大王乌贼"])
        XCTAssertEqual(errorMessage(idleBody).contains("没有可用的对话模型"), true, errorMessage(idleBody))

        // 登记了指定的模型，但账户不参与调度：模型清单只算可调度账户的
        context.catalog[account.id] = [ImageFixtures.textModel("deepseek-v4-1-flash-1017", priceIn: 0.3, priceOut: 1.2)]
        context.accounts[0].routingEnabled = false
        (_, idleBody, _) = try await send("/api/images/refine", method: "POST", json: ["prompt": "一只猫", "direction": "embed", "note": "大王乌贼"])
        XCTAssertTrue(errorMessage(idleBody).contains("没有可用的对话模型"), errorMessage(idleBody))
        XCTAssertTrue(seen("POST", "/chat/completions").isEmpty)
    }

    func testRefineRetriesOnceWithoutTemperatureWhenUpstreamRejectsIt() async throws {
        try await launchWithChat(reply: .json(status: 400, body: #"{"error":{"message":"Unsupported value: 'temperature' does not support 0.7 with this model"}}"#))
        let (rejected, body, _) = try await send("/api/images/refine", method: "POST", json: ["prompt": "一只猫", "direction": "style"])
        XCTAssertEqual(rejected, 400)
        XCTAssertTrue(errorMessage(body).contains("temperature"), "两次都被拒才把上游的说明交给调用方")
        XCTAssertEqual(seen("POST", "/chat/completions").count, 2, "先按原样发，被拒后去掉温度与输出上限再发一次")
        XCTAssertNil(try generateBody(try XCTUnwrap(seen("POST", "/chat/completions").last))["temperature"])
        XCTAssertNil(try generateBody(try XCTUnwrap(seen("POST", "/chat/completions").last))["max_completion_tokens"])
        XCTAssertEqual(store.requests.filter { $0.kind == .chat }.count, 2, "每次发往上游的尝试都记进请求日志")
        XCTAssertTrue(store.requests.filter { $0.kind == .chat }.allSatisfy { $0.failed })
    }

    func testRefineRetriesWithAWiderOutputLimitWhenTheAnswerIsCutOff() async throws {
        try await launchWithChat()
        // 短提示词的输出上限是 1024。第一次输出正好用完上限（上游没说为什么停）；放宽后给完整的结果
        upstream.reply(.scripted { body in
            let limit = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["max_completion_tokens"] as? Int ?? 0
            return limit > 1024
                ? .json(status: 200, body: ImageFixtures.chatCompletion("a complete cat", input: 12, output: 40))
                : .json(status: 200, body: ImageFixtures.chatCompletion("a cut-off ca", input: 12, output: limit))
        }, forSecret: "key-v", method: "POST", path: "/chat/completions")

        let (status, result) = try await refine(["prompt": "一只猫", "direction": "detail"])
        XCTAssertEqual(status, 200, errorMessage(result))
        XCTAssertEqual(result["prompt"] as? String, "a complete cat", "截断的那次不能当结果")
        XCTAssertEqual((result["usage"] as? [String: Any])?["output"] as? Int, 40)
        let sent = seen("POST", "/chat/completions")
        XCTAssertEqual(sent.count, 2, "放宽上限重发一次")
        XCTAssertEqual(try generateBody(try XCTUnwrap(sent.first))["max_completion_tokens"] as? Int, 1024)
        XCTAssertEqual(try generateBody(try XCTUnwrap(sent.last))["max_completion_tokens"] as? Int, 4096)
        XCTAssertEqual(store.requests.filter { $0.kind == .chat }.count, 2, "两次都记进请求日志")
    }

    func testRefineReportsAnAnswerThatStaysCutOff() async throws {
        try await launchWithChat(reply: .json(status: 200, body: ImageFixtures.chatCompletion("一只猫", input: 12, output: 4096, finish: "length")))
        let (status, body, _) = try await send("/api/images/refine", method: "POST", json: ["prompt": "一只猫", "direction": "detail"])
        XCTAssertEqual(status, 502)
        XCTAssertTrue(errorMessage(body).contains("被截断"), errorMessage(body))
        XCTAssertEqual(seen("POST", "/chat/completions").count, 2, "放宽上限试过一次才放弃")
    }

    func testRefineFallsOverToTheNextAccount() async throws {
        let second = makeVeniceAccount("Venice 备用", apiKey: "key-v2")
        try await launchWithChat(extra: [second])
        context.catalog[second.id] = [ImageFixtures.textModel("deepseek-v4-1-flash-1017", priceIn: 0.3, priceOut: 1.2)]
        context.balances[second.id] = veniceBalance(20)
        upstream.reply(.json(status: 503, body: #"{"error":"overloaded"}"#), forSecret: "key-v", method: "POST", path: "/chat/completions")
        upstream.reply(.json(status: 200, body: ImageFixtures.chatCompletion("a cat, retried")), forSecret: "key-v2", method: "POST", path: "/chat/completions")

        let (status, result) = try await refine(["prompt": "一只猫", "direction": "realistic"])
        XCTAssertEqual(status, 200, errorMessage(result))
        XCTAssertEqual(result["prompt"] as? String, "a cat, retried")
        XCTAssertEqual(seen("POST", "/chat/completions").map { $0.headers["authorization"] }, ["Bearer key-v", "Bearer key-v2"])
        let record = try XCTUnwrap(store.requests.first { $0.kind == .chat })
        XCTAssertEqual(record.attempts.map { $0.status }, [503, 200], "请求日志里看得出转移")
        XCTAssertTrue(record.isFailover)
    }

    func testRefineModelWithoutAnswerIsReported() async throws {
        try await launchWithChat(reply: .json(status: 200, body: #"{"choices":[{"message":{"content":"<think>想了很久"}}]}"#))
        let (status, body, _) = try await send("/api/images/refine", method: "POST", json: ["prompt": "一只猫", "direction": "fix"])
        XCTAssertEqual(status, 502)
        XCTAssertTrue(errorMessage(body).contains("没有返回改写结果"))
    }

    func testMCPPromptRefineListsOptionsEmbedsAndRefines() async throws {
        try await launchWithChat()
        // 不带 prompt：列出可选项
        let (options, optionsError) = try await call("image_prompt_refine", [:])
        XCTAssertFalse(optionsError)
        let optionsJSON = try object(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(options.first?["text"] as? String).utf8)))
        XCTAssertEqual((optionsJSON["directions"] as? [[String: Any]])?.count, 11)
        XCTAssertEqual(optionsJSON["default"] as? String, "venice/deepseek-v4-1-flash-1017")

        // 套用风格：指定内容写在 note 里
        let (embedded, embeddedError) = try await call("image_prompt_refine",
                                                       ["prompt": "Role: Infographic designer.\nTask: …", "direction": "embed", "note": "深海图鉴：大王乌贼"])
        XCTAssertFalse(embeddedError)
        let embeddedJSON = try object(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(embedded.first?["text"] as? String).utf8)))
        XCTAssertEqual(embeddedJSON["prompt"] as? String, "a cat on a sofa")
        XCTAssertEqual(embeddedJSON["direction"] as? String, "embed")
        let user = try XCTUnwrap((try generateBody(try XCTUnwrap(seen("POST", "/chat/completions").last))["messages"] as? [[String: Any]])?.last?["content"] as? String)
        XCTAssertTrue(user.contains("【指定内容】\n深海图鉴：大王乌贼"))

        let (translated, translateError) = try await call("image_prompt_refine", ["prompt": "一只猫", "direction": "translate", "model": "claude-opus-5-5"])
        XCTAssertFalse(translateError)
        let translatedJSON = try object(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(translated.first?["text"] as? String).utf8)))
        XCTAssertEqual(translatedJSON["model"] as? String, "venice/claude-opus-5-5")
        XCTAssertEqual((translatedJSON["usage"] as? [String: Any])?["input"] as? Int, 12)

        // 不写指定内容、点了不支持的模型：明说
        let (failed, failedError) = try await call("image_prompt_refine", ["prompt": "一只猫", "direction": "embed"])
        XCTAssertTrue(failedError)
        XCTAssertTrue((failed.first?["text"] as? String ?? "").contains("指定内容"))
        let (unsupported, unsupportedError) = try await call("image_prompt_refine", ["prompt": "一只猫", "direction": "detail", "model": "venice/llama-3.3-70b"])
        XCTAssertTrue(unsupportedError)
        XCTAssertTrue((unsupported.first?["text"] as? String ?? "").contains("不支持的模型"))
    }

    func testWorkbenchKeyCanRefineButNotCallChatEndpoints() async throws {
        try await launchWithChat()
        let token = try XCTUnwrap(workbenchToken)
        let (status, body, _) = try await send("/api/images/refine", method: "POST",
                                               json: ["prompt": "一只猫", "direction": "embed", "note": "戴帽子的猫"], headers: ["Authorization": "Bearer \(token)"])
        XCTAssertEqual(status, 200, errorMessage(body))
        // 对话接口本身仍然不对工作台专用 Key 开放
        let (chat, _, _) = try await send("/v1/chat/completions", method: "POST", json: ["model": "venice/deepseek-v4-1-flash-1017", "messages": []],
                                          headers: ["Authorization": "Bearer \(token)"])
        XCTAssertEqual(chat, 403)
        await expect { self.store.requests.contains { $0.client == "本地工作台" && $0.kind == .chat } }
    }

    private func expect(_ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let ok = await waitUntil { condition() }
        XCTAssertTrue(ok, file: file, line: line)
    }
}
