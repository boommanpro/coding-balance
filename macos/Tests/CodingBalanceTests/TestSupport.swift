import Foundation
import Network
@testable import CodingBalance

// MARK: - 主线程上下文的测试实现

@MainActor
final class TestContext: GatewayContext {
    var accounts: [Account] = []
    var balances: [UUID: BalanceSnapshot] = [:]
    var models: [UUID: Set<String>] = [:]
    var inferenceEndpoints: [ProviderKind: [WireProtocol: URL]] = [:]
    /// 生图端点。按需指向模拟上游
    var imageEndpoints: [ProviderKind: URL] = [:]
    var upstreamProxyURL: String? = nil
    /// 各账户已知的图片模型，供没有目录接口的供应商（OpenAI 形状的适配器）使用
    var imageModels: [UUID: [ModelInfo]] = [:]
    /// 各账户已知的全部模型（文本与图片），供网关自己挑对话模型（改写提示词）使用
    var catalog: [UUID: [ModelInfo]] = [:]
    private(set) var refreshedAccountIDs: [UUID] = []

    func imageModelInfos(for accountID: UUID) -> [ModelInfo] {
        imageModels[accountID] ?? []
    }

    func modelInfos(for accountID: UUID) -> [ModelInfo] {
        catalog[accountID] ?? []
    }

    func balance(for accountID: UUID) -> BalanceSnapshot? {
        balances[accountID]
    }

    func modelNames(for accountID: UUID) -> Set<String> {
        models[accountID] ?? []
    }

    func refreshBalance(for accountID: UUID) {
        refreshedAccountIDs.append(accountID)
    }
}

// MARK: - 示例数据

func makeArkAccount(_ name: String, inferenceKey: String?, routing: Bool = true, disabled: Bool = false) -> Account {
    Account(name: name, provider: .ark, accessKey: "AK-test", secretKey: "SK-test",
            disabled: disabled, inferenceKey: inferenceKey, routingEnabled: routing)
}

func makeVeniceAccount(_ name: String, apiKey: String, routing: Bool = true, disabled: Bool = false) -> Account {
    Account(name: name, provider: .venice, accessKey: "", secretKey: "", apiKey: apiKey,
            disabled: disabled, routingEnabled: routing)
}

func arkBalance(fiveHourRemaining: Double, resetIn: TimeInterval = 3600,
                weekly: Double = 50, monthly: Double = 50) -> BalanceSnapshot {
    func window(_ remaining: Double, resetIn: TimeInterval) -> PlanWindow {
        PlanWindow(quota: nil, used: nil, usedPercent: 100 - remaining,
                   resetTime: Int64(Date().addingTimeInterval(resetIn).timeIntervalSince1970 * 1000))
    }
    return BalanceSnapshot(accountID: UUID(), provider: .ark, plan: .codingPlan, planType: "Pro",
                            status: "Running", endTime: nil,
                            fiveHour: window(fiveHourRemaining, resetIn: resetIn),
                            daily: nil,
                            weekly: window(weekly, resetIn: 3600 * 24),
                            monthly: window(monthly, resetIn: 3600 * 24 * 20),
                            updatedAt: Date())
}

func veniceBalance(_ amount: Double, canConsume: Bool = true) -> BalanceSnapshot {
    BalanceSnapshot(accountID: UUID(), provider: .venice, plan: .credit, planType: "paid", status: nil,
                    endTime: nil, fiveHour: nil, daily: nil, weekly: nil, monthly: nil, updatedAt: Date(),
                    credits: [CreditBalance(label: "附赠额度", amount: amount)],
                    canConsume: canConsume, tier: "paid", nextEpochBegins: nil)
}

// MARK: - 等待条件成立

@MainActor
func waitUntil(_ timeout: TimeInterval = 5, _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

func temporaryDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("coding-balance-tests-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

// MARK: - 模拟上游

/// 模拟上游。直接复用生产环境的 HTTPServer，按 Authorization 里的凭据决定怎么回应
final class MockUpstream: @unchecked Sendable {
    struct Seen {
        let method: String
        let target: String
        let headers: [String: String]
        let body: Data
    }

    enum Reply {
        case json(status: Int, body: String)
        /// 直接回一个文件，比如多图编辑接口成功时回的图片
        case binary(status: Int, contentType: String, body: Data)
        /// 分多个事件块下发，块之间停顿，用来验证流式转发
        case sse(events: [String], intervalMs: Int)
        /// 发出响应头后长时间不再有内容，直到被取消
        case hang(seconds: TimeInterval)
        /// 按请求体决定怎么回：同一个接口先后两次请求要给不同应答时用
        case scripted((Data) -> Reply)
    }

    private let lock = NSLock()
    private var seen: [Seen] = []
    private var replies: [String: Reply] = [:]
    /// 按「凭据 + 方法 + 路径」安排的应答，优先于只按凭据的
    private var routeReplies: [String: Reply] = [:]
    private var active = 0
    private var server: HTTPServer?
    private(set) var port = 0

    var baseURL: URL { URL(string: "http://127.0.0.1:\(port)")! }
    var requests: [Seen] {
        lock.lock()
        defer { lock.unlock() }
        return seen
    }
    var activeHandlers: Int {
        lock.lock()
        defer { lock.unlock() }
        return active
    }

    /// 端点表：把方舟 / Venice 的推理入口都指向这个模拟上游
    var endpoints: [ProviderKind: [WireProtocol: URL]] {
        [.ark: [.anthropic: baseURL, .openai: baseURL], .venice: [.openai: baseURL]]
    }

    func start() async throws {
        let server = HTTPServer { [weak self] request, writer in
            guard let self else { return false }
            return await self.handle(request, writer: writer)
        }
        self.server = server
        port = try await server.start(port: 30_000 + Int.random(in: 0...20_000), attempts: 5) { _ in }
    }

    func stop() {
        server?.stop()
        server = nil
    }

    /// 给某个凭据安排回应
    func reply(_ reply: Reply, forSecret secret: String) {
        lock.lock()
        replies[secret] = reply
        lock.unlock()
    }

    /// 只对某个凭据的某个方法与路径安排回应（比如同一家供应商的目录接口和生图接口用同一个凭据）。
    /// path 带查询串（/models?type=inpaint）时按完整请求目标匹配，不带时只看路径
    func reply(_ reply: Reply, forSecret secret: String, method: String, path: String) {
        lock.lock()
        routeReplies["\(secret) \(method) \(path)"] = reply
        lock.unlock()
    }

    private func handle(_ request: HTTPRequest, writer: HTTPResponseWriter) async -> Bool {
        lock.lock()
        var headers: [String: String] = [:]
        for header in request.head.headers { headers[header.name.lowercased()] = header.value }
        let secret = (headers["authorization"] ?? "").replacingOccurrences(of: "Bearer ", with: "")
        seen.append(Seen(method: request.head.method, target: request.head.target, headers: headers, body: request.body))
        var reply = routeReplies["\(secret) \(request.head.method) \(request.head.target)"]
            ?? routeReplies["\(secret) \(request.head.method) \(request.head.path)"]
            ?? replies[secret] ?? .json(status: 500, body: #"{"error":"no script for \#(secret)"}"#)
        if case .scripted(let make) = reply { reply = make(request.body) }
        active += 1
        lock.unlock()
        defer {
            lock.lock()
            active -= 1
            lock.unlock()
        }

        do {
            switch reply {
            case .json(let status, let body):
                try await writer.respond(status: status, headers: [("Content-Type", "application/json")],
                                         framing: .contentLength(body.utf8.count))
                try await writer.write(Data(body.utf8))
                try await writer.finish()
            case .binary(let status, let contentType, let body):
                try await writer.respond(status: status, headers: [("Content-Type", contentType)],
                                         framing: .contentLength(body.count))
                try await writer.write(body)
                try await writer.finish()
            case .sse(let events, let intervalMs):
                try await writer.respond(status: 200, headers: [("Content-Type", "text/event-stream")], framing: .chunked)
                for event in events {
                    try await writer.write(Data(event.utf8))
                    if intervalMs > 0 {
                        try await Task.sleep(nanoseconds: UInt64(intervalMs) * 1_000_000)
                    }
                }
                try await writer.finish()
            case .hang(let seconds):
                try await writer.respond(status: 200, headers: [("Content-Type", "text/event-stream")], framing: .chunked)
                try await writer.write(Data("data: {\"type\":\"start\"}\n\n".utf8))
                while true {
                    // 网关取消上游请求时会断开连接，这里的休眠被中断或下一次写入失败
                    try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                    try await writer.write(Data("data: {\"type\":\"ping\"}\n\n".utf8))
                }
            case .scripted:
                // 上面已经按请求体换成了具体的应答；走到这里说明脚本又回了一个脚本
                try await writer.respond(status: 500, headers: [("Content-Type", "application/json")], framing: .contentLength(0))
                try await writer.finish()
            }
            return true
        } catch {
            return false
        }
    }
}

// MARK: - 原始 TCP 客户端

/// 绕过 URLSession，用来发伪造 Host、带 Origin 的请求，以及模拟中途断开
final class RawClient: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "coding-balance-tests.raw-client")

    init(port: Int) {
        connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(port))!,
                                  using: NWParameters.tcp)
    }

    func connect() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var finished = false
            connection.stateUpdateHandler = { state in
                guard !finished else { return }
                switch state {
                case .ready:
                    finished = true
                    continuation.resume()
                case .failed(let error), .waiting(let error):
                    finished = true
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    func send(_ text: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: Data(text.utf8), completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    /// 读一批数据；超时或对端关闭时返回 nil
    func readChunk(timeout: TimeInterval = 5) async -> Data? {
        return (try? await withTimeout(seconds: timeout) { [self] in
            await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                    if let data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else {
                        continuation.resume(returning: nil)   // 对端关闭或出错
                    }
                }
            }
        }) ?? nil
    }

    /// 读到响应结束（按 Content-Length 或分块结束标记判断），或超时
    func receiveResponse(timeout: TimeInterval = 5) async -> Data {
        let deadline = Date().addingTimeInterval(timeout)
        var data = Data()
        while Date() < deadline, !Self.isComplete(data) {
            guard let chunk = await readChunk(timeout: deadline.timeIntervalSinceNow) else { break }
            data.append(chunk)
        }
        return data
    }

    func cancel() {
        connection.cancel()
    }

    /// 只关闭写端（发出 FIN），读端保持打开：客户端连接池回收空闲连接时就是这样
    func closeWrite() {
        connection.send(content: nil, contentContext: .finalMessage,
                        isComplete: true, completion: .contentProcessed { _ in })
    }

    /// 等对端关闭连接（读到 EOF 或出错）；超时返回 false。对端一直不关也不会挂住
    func waitForClose(timeout: TimeInterval = 5) async -> Bool {
        final class Once: @unchecked Sendable {
            var continuation: CheckedContinuation<Bool, Never>?
            func resume(_ value: Bool) {
                guard let continuation else { return }
                self.continuation = nil
                continuation.resume(returning: value)
            }
        }
        return await withCheckedContinuation { continuation in
            let once = Once()
            once.continuation = continuation
            // 回调和计时器都在同一个串行队列上，Once 的读写不会交错，所以标 @unchecked Sendable
            queue.asyncAfter(deadline: .now() + timeout) { once.resume(false) }
            func listen() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, isComplete, error in
                    if isComplete || error != nil {
                        once.resume(true)
                    } else {
                        listen()   // 还有数据没读完，继续
                    }
                }
            }
            listen()
        }
    }

    private static func isComplete(_ data: Data) -> Bool {
        guard let headEnd = data.range(of: Data("\r\n\r\n".utf8)) else { return false }
        let head = String(decoding: data.prefix(headEnd.lowerBound), as: UTF8.self).lowercased()
        if head.contains("transfer-encoding: chunked") {
            return data.range(of: Data("0\r\n\r\n".utf8), options: [.backwards]) != nil
        }
        for line in head.components(separatedBy: "\r\n") where line.hasPrefix("content-length:") {
            if let length = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) {
                return data.count - headEnd.upperBound >= length
            }
        }
        return false
    }
}

// MARK: - 生图夹具

enum ImageFixtures {
    /// 一张 1×1 的 PNG
    static let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
    static var pngData: Data { Data(base64Encoded: pngBase64)! }

    /// 一张 2×2 的 JPEG，用来区分引用图与「上游直接回图片文件」的格式
    static let jpegBase64 = "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDABsSFBcUERsXFhceHBsgKEIrKCUlKFE6PTBCYFVlZF9VXVtqeJmBanGQc1tdhbWGkJ6jq62rZ4C8ybqmx5moq6T/2wBDARweHigjKE4rK06kbl1upKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKT/wAARCAACAAIDASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwCjRRRXOewf/9k="
    static var jpegData: Data { Data(base64Encoded: jpegBase64)! }

    /// Venice 图片模型目录的精简版：档位模式、比例模式、像素模式各一个
    static let veniceCatalog = """
    {"data":[
      {"id":"gpt-image-2-5-flare","offline":false,"model_spec":{"name":"GPT Image 2.5 Flare","traits":["fastest"],
        "constraints":{"aspectRatios":["1:1","16:9","9:16"],"resolutions":["1K","2K","4K"],"defaultAspectRatio":"1:1","defaultResolution":"1K","promptCharacterLimit":10000},
        "pricing":{"resolutions":{"1K":{"usd":0.07},"2K":{"usd":0.15},"4K":{"usd":0.23}},
                   "quality":{"1K":{"high":{"usd":0.07},"low":{"usd":0.03},"medium":{"usd":0.04}}}}}},
      {"id":"flux-2-pro","offline":false,"model_spec":{"name":"Flux 2 Pro","constraints":{"aspectRatios":["1:1","16:9"],"defaultAspectRatio":"1:1","promptCharacterLimit":3000},
        "pricing":{"generation":{"usd":0.03}}}},
      {"id":"venice-sd35","offline":false,"model_spec":{"name":"Venice SD35",
        "constraints":{"widthHeightDivisor":16,"steps":{"default":25,"max":30},"promptCharacterLimit":1500},"pricing":{"generation":{"usd":0.01}}}}
    ]}
    """

    /// Venice 编辑模型目录的精简版：只有 gpt-image-2-5-flare 在这里有能用的同族编辑模型
    static let veniceEditCatalog = """
    {"data":[
      {"id":"gpt-image-2-5-flare-edit","model_spec":{"name":"GPT Image 2.5 Flare Edit","offline":false,
        "constraints":{"aspectRatios":["auto","1:1","16:9","9:16"],"resolutions":["1K","2K","4K"],"defaultResolution":"1K",
                       "qualities":["low","medium","high"],"combineImages":true,"maxInputImages":16,"promptCharacterLimit":10000},
        "pricing":{"inpaint":{"usd":0.03}}}},
      {"id":"venice-sd35-edit","model_spec":{"name":"离线的编辑模型","offline":true,"constraints":{"maxInputImages":9}}}
    ]}
    """

    /// 支持风格参考、但没有同族编辑模型的模型
    static let veniceStyleCatalog = """
    {"data":[{"id":"krea-v2-large","offline":false,"model_spec":{"name":"Krea v2 Large","supportsStyleReferences":true,
      "constraints":{"aspectRatios":["1:1","16:9"],"defaultAspectRatio":"1:1","maxStyleReferences":3,"supportsStyleReferenceStrength":true,"promptCharacterLimit":5000}}}]}
    """

    /// Venice 生图接口的响应
    static func veniceGenerate(images: [String] = [pngBase64], seed: Int? = 7) -> String {
        let list = images.map { "\"\($0)\"" }.joined(separator: ",")
        return "{\"images\":[\(list)],\"request\":{\"seed\":\(seed.map(String.init) ?? "null")},\"timing\":{\"inferenceDuration\":1234}}"
    }

    /// OpenAI Images 形状的生图响应
    static func openAIGenerate(images: [String] = [pngBase64]) -> String {
        let list = images.map { "{\"b64_json\":\"\($0)\"}" }.joined(separator: ",")
        return "{\"created\":1700000000,\"data\":[\(list)]}"
    }

    static func imageModel(_ name: String, modality: ModelModality = .image) -> ModelInfo {
        ModelInfo(name: name, rpm: nil, tpm: nil, tpd: nil, priceIn: nil, priceOut: nil,
                  priceExtra: modality == .image ? "0.04 元/张" : nil, isCodingPlan: false, modality: modality)
    }

    /// 对话接口的应答。content 可以是字符串，也可以按部分给
    /// 一次对话补全的应答。finish 是模型为什么停下：截断时是 length，一般不填
    static func chatCompletion(_ content: String = "a cat on a sofa", input: Int = 12, output: Int = 34, cost: Double? = 0.0012,
                               finish: String? = nil) -> String {
        let usage: [String] = ["\"prompt_tokens\":\(input)", "\"completion_tokens\":\(output)"]
        let reason = finish.map { ",\"finish_reason\":\(JSONQuote.escape($0))" } ?? ""
        return "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\(JSONQuote.escape(content))}\(reason)}],"
            + "\"usage\":{\(usage.joined(separator: ","))\(cost.map { ",\"cost\":{\"usd\":\($0)}" } ?? "")}}"
    }

    static func textModel(_ name: String, priceIn: Double, priceOut: Double, currency: PriceCurrency = .usd,
                          codingPlan: Bool = false) -> ModelInfo {
        ModelInfo(name: name, rpm: nil, tpm: nil, tpd: nil, priceIn: priceIn, priceOut: priceOut, priceExtra: nil,
                  isCodingPlan: codingPlan, modality: .text, priceCurrency: currency)
    }
}
