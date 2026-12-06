import CryptoKit
import Foundation
import Network

// MARK: - 网关需要的主线程上下文

@MainActor
protocol GatewayContext: AnyObject {
    /// 全部账户。「账户」页的顺序即调度优先级
    var accounts: [Account] { get }
    func balance(for accountID: UUID) -> BalanceSnapshot?
    func modelNames(for accountID: UUID) -> Set<String>
    /// 立即刷新一次额度。收到 429 后调用，让下一次调度用上新数据
    func refreshBalance(for accountID: UUID)
    /// Venice 请求走的网络代理，留空跟随系统代理
    var upstreamProxyURL: String? { get }
    /// 推理端点。测试时可替换
    var inferenceEndpoints: [ProviderKind: [WireProtocol: URL]] { get }
    /// 生图端点。测试时可替换
    var imageEndpoints: [ProviderKind: URL] { get }
    /// 账户已知的图片模型（应用自己的模型目录里模态为图像的那些），没有 OpenAI 形状目录接口的供应商用它
    func imageModelInfos(for accountID: UUID) -> [ModelInfo]
    /// 账户已知的全部模型（应用自己的模型目录）。网关自己要发起对话时（比如改写提示词）从这里挑文本模型
    func modelInfos(for accountID: UUID) -> [ModelInfo]
}

extension GatewayContext {
    var upstreamProxyURL: String? { nil }

    var imageEndpoints: [ProviderKind: URL] { InferenceEndpoints.imageTable }

    func imageModelInfos(for accountID: UUID) -> [ModelInfo] { [] }

    func modelInfos(for accountID: UUID) -> [ModelInfo] { [] }

    var inferenceEndpoints: [ProviderKind: [WireProtocol: URL]] {
        var table: [ProviderKind: [WireProtocol: URL]] = [:]
        for provider in ProviderKind.allCases {
            for proto in [WireProtocol.anthropic, .openai] {
                if let url = InferenceEndpoints.upstream(provider: provider, proto: proto) {
                    table[provider, default: [:]][proto] = url
                }
            }
        }
        return table
    }

    func routingSnapshot() -> GatewayRouter.Snapshot {
        var balances: [UUID: BalanceSnapshot] = [:]
        var models: [UUID: Set<String>] = [:]
        for account in accounts {
            balances[account.id] = balance(for: account.id)
            models[account.id] = modelNames(for: account.id)
        }
        return GatewayRouter.Snapshot(accounts: accounts, balances: balances, models: models,
                                      endpoints: inferenceEndpoints)
    }
}

enum GatewayEvent: Sendable {
    case finished(RequestRecord)
}

// MARK: - 客户端 Key 校验

/// 已启用的客户端 Key。只保存名称与 SHA-256 摘要；比较时对每一把都做完整比对，不提前返回
final class ClientKeyRegistry: @unchecked Sendable {
    struct Match {
        let id: UUID
        let name: String
        let scope: ClientKeyScope
    }

    private struct Entry {
        let id: UUID
        let name: String
        let scope: ClientKeyScope
        let digest: SHA256Digest
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var workbenchToken: String?

    /// 只登记启用的、且能从钥匙串读到明文的 Key
    func set(_ keys: [(id: UUID, name: String, scope: ClientKeyScope, token: String?)]) {
        let updated = keys.compactMap { key -> Entry? in
            guard let token = key.token, !token.isEmpty else { return nil }
            return Entry(id: key.id, name: key.name, scope: key.scope, digest: SHA256.hash(data: Data(token.utf8)))
        }
        lock.lock()
        entries = updated
        workbenchToken = keys.first { $0.scope == .workbench }?.token.flatMap { $0.isEmpty ? nil : $0 }
        lock.unlock()
    }

    /// 工作台专用 Key 的明文。网关把它注入工作台的网页文档，页面不用让用户填写
    var workbenchTokenValue: String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return workbenchToken
        }
    }

    var isEmpty: Bool {
        lock.lock()
        defer { lock.unlock() }
        return entries.isEmpty
    }

    func match(_ token: String) -> Match? {
        guard token.hasPrefix("cbk_") else { return nil }
        let presented = SHA256.hash(data: Data(token.utf8))
        lock.lock()
        let candidates = entries
        lock.unlock()
        var hit: Entry?
        for entry in candidates where Self.equals(presented, entry.digest) {
            hit = entry
        }
        return hit.map { Match(id: $0.id, name: $0.name, scope: $0.scope) }
    }

    private static func equals(_ lhs: SHA256Digest, _ rhs: SHA256Digest) -> Bool {
        var difference: UInt8 = 0
        for (l, r) in zip(lhs, rhs) { difference |= l ^ r }
        return difference == 0
    }
}

// MARK: - 网关核心

/// 接收请求、校验、选账户、转发、记账。不依赖界面
final class GatewayEngine: @unchecked Sendable {
    let router: GatewayRouter
    // 以下成员对生图扩展（GatewayEngine+Images.swift）开放：生图复用同一套账户、会话、Key 与日志
    weak var context: (any GatewayContext)?
    let registry = ClientKeyRegistry()
    let delegate = UpstreamSessionDelegate()
    var sessions: [ProviderKind: URLSession] = [:]
    let eventSink: @Sendable (GatewayEvent) -> Void
    let log: @Sendable (String) -> Void
    /// 生图服务：目录、校验、落盘、历史
    let imageService: ImageService
    /// 生图的各个入口：HTTP 接口、MCP、工作台静态页。
    /// 它要回头引用引擎，所以等其他属性都初始化后再建，初始化结束后一定有值
    private(set) var imageRoutes: ImageRoutes!
    // 生图扩展（GatewayEngine+Images.swift）用的状态；扩展里不能放存储属性
    let imageDownloadLock = NSLock()
    var imageDownloadSessions: [ProviderKind: URLSession] = [:]

    private let portLock = NSLock()
    private var portValue: Int?
    /// 实际监听的端口。生图工作台的页面以它判断请求是不是自己发出的
    var listenPort: Int? {
        get {
            portLock.lock()
            defer { portLock.unlock() }
            return portValue
        }
        set {
            portLock.lock()
            portValue = newValue
            portLock.unlock()
        }
    }

    /// 错误体里最多保留的上游错误文本长度
    private static let errorTextLimit = 200
    /// 超过这个时长的恢复时间不带 Retry-After，免得客户端傻等
    private static let retryAfterLimit: TimeInterval = 30

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    init(settings: GatewaySettings, context: any GatewayContext, proxyURL: String?,
         images: ImageService, webRoot: URL? = nil,
         eventSink: @escaping @Sendable (GatewayEvent) -> Void,
         log: @escaping @Sendable (String) -> Void) {
        self.router = GatewayRouter(settings: settings.validated())
        self.context = context
        self.eventSink = eventSink
        self.log = log
        self.imageService = images
        var sessions: [ProviderKind: URLSession] = [:]
        for provider in ProviderKind.allCases {
            sessions[provider] = UpstreamSession.make(proxyURL: provider == .venice ? proxyURL : nil, delegate: delegate)
        }
        self.sessions = sessions
        imageRoutes = ImageRoutes(engine: self, service: images, webRoot: webRoot)
        // 提示词库的更新走应用里设置的网络代理；没下载到的缩略图记进应用日志
        images.installPromptUpdater(ImagePromptUpdater(proxyURL: proxyURL, log: log))
    }

    deinit {
        sessions.values.forEach { $0.finishTasksAndInvalidate() }
    }

    /// 界面里客户端 Key 有增减时同步
    func setClientKeys(_ keys: [(id: UUID, name: String, scope: ClientKeyScope, token: String?)]) {
        registry.set(keys)
    }

    /// 网页工作台自动带的 Key（见 ClientKeyScope.workbench）
    var workbenchToken: String? { registry.workbenchTokenValue }

    // MARK: 请求入口

    func handle(_ request: HTTPRequest, writer: HTTPResponseWriter) async -> Bool {
        let started = Date()
        let path = request.head.path
        // 错误响应按客户端使用的协议组织
        let proto: WireProtocol = path == "/v1/messages" || path.hasPrefix("/ark/anthropic") ? .anthropic : .openai
        var record = RequestRecord(client: "", proto: proto, model: "", stream: false)
        let settings = await router.currentSettings()

        // 守卫
        guard HostRules.isLocal(request.head.header("Host")) else {
            log("拒绝请求：Host 不是本机回环地址（\(request.head.header("Host") ?? "")）")
            return await sendError(writer, proto: proto, status: 403, type: "forbidden",
                                   message: "Coding Balance 网关只接受发往 127.0.0.1 或 localhost 的请求", retryAfter: nil)
        }
        if let origin = request.head.header("Origin"), !HostRules.isSelfOrigin(origin, port: listenPort) {
            log("拒绝请求：来自网页的请求（Origin: \(origin)）")
            return await sendError(writer, proto: proto, status: 403, type: "forbidden",
                                   message: "Coding Balance 网关不接受来自网页的请求", retryAfter: nil)
        }
        if path == "/health", request.head.method == "GET" {
            return await sendHealth(writer, proto: proto)
        }

        // 生图的入口（统一接口、工作台、MCP）。静态页和公开信息不需要 Key，其余照常校验
        if imageRoutes.owns(path) {
            if imageRoutes.isPublic(request) {
                return await imageRoutes.handle(request, writer: writer, key: nil)
            }
            guard let key = registry.match(token(in: request) ?? "") else {
                return await sendError(writer, proto: proto, status: 401, type: "invalid_request_error",
                                       message: "客户端 Key 无效。请在 Coding Balance 的「接入」页复制正确的 Key", retryAfter: nil)
            }
            return await imageRoutes.handle(request, writer: writer, key: (key.id, key.name))
        }

        // 客户端 Key
        guard let key = registry.match(token(in: request) ?? "") else {
            log("拒绝请求：客户端 Key 无效（\(request.head.method) \(path)）")
            return await sendError(writer, proto: proto, status: 401,
                                   type: proto == .anthropic ? "authentication_error" : "invalid_request_error",
                                   message: "客户端 Key 无效。请在 Coding Balance 的「接入」页复制正确的 Key", retryAfter: nil)
        }
        guard key.scope == .full else {
            log("拒绝请求：这把 Key 只能用于生图工作台（\(request.head.method) \(path)）")
            return await sendError(writer, proto: proto, status: 403,
                                   type: proto == .anthropic ? "permission_error" : "invalid_request_error",
                                   message: "这把客户端 Key 只能用于生图工作台，不能调用对话接口", retryAfter: nil)
        }
        record.clientKeyID = key.id
        record.client = key.name

        // 路由
        guard let resolved = RouteResolver.resolve(path: path) else {
            log("拒绝请求：接口不存在（\(request.head.method) \(path)）")
            return await sendError(writer, proto: proto, status: 404,
                                   type: proto == .anthropic ? "not_found_error" : "invalid_request_error",
                                   message: "接口不存在：\(path)。Anthropic 协议用 /v1/messages，OpenAI 协议用 /v1/*",
                                   retryAfter: nil)
        }
        var route = resolved
        record.proto = route.proto
        // 上游路径里带 /image 的是生图请求（Venice 的 /image/generate、OpenAI 形状的 /images/generations）
        let imageRoute = route.upstreamPath.localizedCaseInsensitiveContains("/image")
        record.kind = imageRoute ? .image : .chat

        let info = RequestBodyParser.parse(request.body, headers: request.head.headers)
        record.model = info.model ?? ""
        record.stream = info.stream

        // 客户端用「ark/模型」「venice/模型」指定了供应商：路由定到它，并把请求体里的模型名去掉前缀
        var upstreamRequest = request
        var model = info.model
        if route.provider == nil, let forced = ModelRouting.providerPrefix(of: model ?? "") {
            route = ResolvedRoute(proto: route.proto, provider: forced.provider, upstreamPath: route.upstreamPath)
            model = forced.model
            if let rewritten = Self.rewritingModel(in: request.body, to: forced.model) {
                upstreamRequest = HTTPRequest(head: request.head, body: rewritten)
            }
        }

        // 选账户
        let sessionKey = settings.sessionAffinity ? info.sessionKey(route: route) : nil
        let snapshot = await snapshot()
        let plan = await router.plan(route: route, model: model, sessionKey: sessionKey, snapshot: snapshot)

        switch plan {
        case .unavailable(let provider, let message, let retryAfter):
            record.provider = provider
            record.totalMs = Self.elapsed(since: started)
            record.error = message
            log("全部不可用：\(provider?.displayName ?? "-") \(message)")
            eventSink(.finished(record))
            var text = "Coding Balance：\(provider?.displayName ?? "网关")\(message)"
            if let retryAfter {
                text += "，最早 \(Self.timeFormatter.string(from: retryAfter)) 恢复"
            }
            return await sendError(writer, proto: route.proto, status: 503,
                                   type: route.proto == .anthropic ? "overloaded_error" : "server_error",
                                   message: text, retryAfter: retryAfter)

        case .routed(let provider, let upstreamBase, let candidates):
            record.provider = provider
            let (finished, keepAlive) = await run(candidates: candidates, provider: provider, upstreamBase: upstreamBase,
                                                  route: route, request: upstreamRequest, model: model,
                                                  sessionKey: sessionKey, record: record, snapshot: snapshot,
                                                  settings: settings, writer: writer, started: started,
                                                  balanceCooldown: !imageRoute,
                                                  modelEndpoint: RouteResolver.isModelAddressed(route.upstreamPath))
            record = finished
            eventSink(.finished(record))
            log("请求完成 client=\(record.client) \(request.head.method) \(path) model=\(record.model) attempts=\(record.attempts.count) "
                + "status=\(record.status.map(String.init) ?? "-") \(record.totalMs)ms"
                + (record.error.map { " error=\($0)" } ?? ""))
            return keepAlive
        }
    }

    /// 依次尝试候选账户，直到成功或不再转移
    private func run(candidates: [GatewayRouter.Candidate], provider: ProviderKind, upstreamBase: URL, route: ResolvedRoute,
                     request: HTTPRequest, model: String?, sessionKey: String?, record base: RequestRecord,
                     snapshot: GatewayRouter.Snapshot, settings: GatewaySettings,
                     writer: HTTPResponseWriter, started: Date, balanceCooldown: Bool, modelEndpoint: Bool) async -> (RequestRecord, Bool) {
        var record = base
        var remaining = candidates
        let connectionTokens = request.head.connectionTokens

        while let candidate = remaining.first {
            remaining.removeFirst()
            let attemptStarted = Date()
            guard let url = RouteResolver.upstreamURL(base: upstreamBase, path: route.upstreamPath,
                                                      query: request.head.query) else {
                record.error = "无法构造上游地址"
                return (record, await sendError(writer, proto: route.proto, status: 500, type: "api_error",
                                                message: "Coding Balance 网关：无法构造上游地址", retryAfter: nil))
            }
            let outcome = await forward(request, to: url, secret: candidate.secret, provider: provider,
                                        proto: route.proto, writer: writer, connectionTokens: connectionTokens)
            let elapsedMs = Self.elapsed(since: attemptStarted)

            switch outcome {
            case .delivered(let status, let ttftMs, let usage):
                record.attempts.append(RequestAttempt(accountID: candidate.account.id, account: candidate.account.shortLabel,
                                                      status: status, elapsedMs: elapsedMs, note: nil))
                record.ttftMs = ttftMs
                record.usage = usage
                record.totalMs = Self.elapsed(since: started)
                await router.noteSuccess(accountID: candidate.account.id, model: model, sessionKey: sessionKey)
                return (record, true)

            case .upstreamStatus(let status, let headers, let body, let text):
                let decision = await router.noteFailure(accountID: candidate.account.id, model: model,
                                                        sessionKey: sessionKey, status: status, text: text,
                                                        balance: snapshot.balances[candidate.account.id],
                                                        balanceCooldown: balanceCooldown, modelEndpoint: modelEndpoint)
                record.attempts.append(RequestAttempt(accountID: candidate.account.id, account: candidate.account.shortLabel,
                                                      status: status, elapsedMs: elapsedMs, note: decision.reason))
                if status == 429 {
                    await MainActor.run { context?.refreshBalance(for: candidate.account.id) }
                }
                log("上游返回 \(status)：\(candidate.account.shortLabel) \(decision.reason ?? "")"
                    + (decision.retry && !remaining.isEmpty ? "，转移到 \(remaining[0].account.shortLabel)" : ""))

                if settings.autoFallback, decision.retry, !remaining.isEmpty {
                    continue
                }
                // 不再转移：上游的错误原样交给客户端
                record.totalMs = Self.elapsed(since: started)
                record.error = Self.errorSummary(status: status, text: text, secret: candidate.secret)
                do {
                    try await writer.respond(status: status, headers: headers, framing: .contentLength(body.count))
                    try await writer.write(body)
                    try await writer.finish()
                    return (record, true)
                } catch {
                    writer.abort()
                    return (record, false)
                }

            case .network(let description):
                let decision = await router.noteFailure(accountID: candidate.account.id, model: model,
                                                        sessionKey: sessionKey, status: nil, text: nil,
                                                        balance: snapshot.balances[candidate.account.id])
                record.attempts.append(RequestAttempt(accountID: candidate.account.id, account: candidate.account.shortLabel,
                                                      status: nil, elapsedMs: elapsedMs, note: decision.reason))
                log("连不上上游：\(candidate.account.shortLabel) \(description)")
                if settings.autoFallback, !remaining.isEmpty {
                    continue
                }
                record.totalMs = Self.elapsed(since: started)
                record.error = description
                let ok = await sendError(writer, proto: route.proto, status: 502,
                                         type: route.proto == .anthropic ? "api_error" : "server_error",
                                         message: "Coding Balance：上游连接失败（\(description)）", retryAfter: nil)
                return (record, ok)

            case .brokenAfterHead(let status):
                record.attempts.append(RequestAttempt(accountID: candidate.account.id, account: candidate.account.shortLabel,
                                                      status: status, elapsedMs: elapsedMs, note: "响应中途中断"))
                record.totalMs = Self.elapsed(since: started)
                record.error = "上游响应中途中断"
                writer.abort()
                return (record, false)

            case .clientGone:
                record.totalMs = Self.elapsed(since: started)
                record.cancelled = true
                return (record, false)
            }
        }
        record.totalMs = Self.elapsed(since: started)
        return (record, false)
    }

    // MARK: 转发

    private enum Outcome {
        case delivered(status: Int, ttftMs: Int?, usage: TokenUsage?)
        /// 上游返回了错误状态，响应体已读完但还没写给客户端
        case upstreamStatus(status: Int, headers: [(String, String)], body: Data, text: String)
        /// 连不上上游，还没写任何响应
        case network(String)
        case brokenAfterHead(status: Int)
        case clientGone
    }

    private func forward(_ request: HTTPRequest, to url: URL, secret: String, provider: ProviderKind,
                         proto: WireProtocol, writer: HTTPResponseWriter,
                         connectionTokens: Set<String>) async -> Outcome {
        var upstream = URLRequest(url: url)
        upstream.httpMethod = request.head.method
        if !request.body.isEmpty { upstream.httpBody = request.body }
        for (name, value) in request.head.headers where ForwardRules.forwardsRequestHeader(name, connectionTokens: connectionTokens) {
            upstream.setValue(value, forHTTPHeaderField: name)
        }
        // 不让上游压缩：响应体原样透传，长度与编码由网关重新表达
        upstream.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        upstream.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")

        guard let session = sessions[provider] else { return .network("没有可用的上游会话") }
        let started = Date()
        let stream = UpstreamStream()
        var extractor: UsageExtractor?
        var status = 0
        var ttftMs: Int?
        var errorBody = Data()
        var responseHeaders: [(String, String)] = []

        do {
            for try await event in stream.events(for: upstream, session: session, delegate: delegate) {
                switch event {
                case .head(let response):
                    status = response.statusCode
                    responseHeaders = ForwardRules.responseHeaders(response, connectionTokens: connectionTokens)
                    if status >= 400 {
                        continue   // 错误响应整体读完再决定是否转移，不先写给客户端
                    }
                    let framing: HTTPResponseWriter.Framing = request.head.version == "HTTP/1.1" ? .chunked : .closeDelimited
                    try await writer.respond(status: status, headers: responseHeaders, framing: framing)
                    ttftMs = Self.elapsed(since: started)
                    extractor = UsageExtractor(contentType: response.value(forHTTPHeaderField: "Content-Type"), style: proto == .anthropic ? .anthropic : .openAI)
                case .body(let data):
                    if status >= 400 {
                        if errorBody.count < 2 * 1024 * 1024 { errorBody.append(data) }
                    } else {
                        extractor?.feed(data)
                        try await writer.write(data)
                    }
                }
            }
        } catch {
            stream.cancel()
            if Task.isCancelled { return .clientGone }
            // 写给客户端失败 = 客户端已断开；其余错误在响应头发出前是连不上上游，发出后是响应中断
            if error is NWError { return .clientGone }
            if writer.headSent { return .brokenAfterHead(status: status) }
            return .network(Self.describe(error))
        }

        if Task.isCancelled {
            stream.cancel()
            return .clientGone
        }
        if status >= 400 {
            let text = String(decoding: errorBody.prefix(4096), as: UTF8.self)
            return .upstreamStatus(status: status, headers: responseHeaders, body: errorBody, text: text)
        }
        do {
            try await writer.finish()
        } catch {
            return .clientGone
        }
        return .delivered(status: status, ttftMs: ttftMs, usage: extractor?.finish())
    }

    // MARK: 响应

    private func sendError(_ writer: HTTPResponseWriter, proto: WireProtocol, status: Int, type: String,
                           message: String, retryAfter: Date?) async -> Bool {
        let quoted = JSONQuote.escape(message)
        let body: String
        switch proto {
        case .anthropic:
            body = "{\"type\":\"error\",\"error\":{\"type\":\"\(type)\",\"message\":\(quoted)}}"
        case .openai:
            body = "{\"error\":{\"type\":\"\(type)\",\"message\":\(quoted)}}"
        }
        var headers = [("Content-Type", "application/json")]
        if let retryAfter {
            let seconds = retryAfter.timeIntervalSinceNow
            if seconds <= Self.retryAfterLimit {
                headers.append(("Retry-After", "\(max(1, Int(seconds.rounded(.up))))"))
            }
        }
        do {
            try await writer.respond(status: status, headers: headers, framing: .contentLength(body.utf8.count))
            try await writer.write(Data(body.utf8))
            try await writer.finish()
            return true
        } catch {
            writer.abort()
            return false
        }
    }

    private func sendHealth(_ writer: HTTPResponseWriter, proto: WireProtocol) async -> Bool {
        let accounts = await MainActor.run { context?.accounts.filter { $0.participatesInRouting }.count } ?? 0
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        let body = "{\"status\":\"ok\",\"service\":\"coding-balance\",\"version\":\(JSONQuote.escape(version)),\"accounts\":\(accounts)}"
        do {
            try await writer.respond(status: 200, headers: [("Content-Type", "application/json")],
                                     framing: .contentLength(body.utf8.count))
            try await writer.write(Data(body.utf8))
            try await writer.finish()
            return true
        } catch {
            writer.abort()
            return false
        }
    }

    // MARK: 内部

    func snapshot() async -> GatewayRouter.Snapshot {
        guard let context else {
            return GatewayRouter.Snapshot()
        }
        return await context.routingSnapshot()
    }

    /// 把 JSON 请求体里的 model 换成指定值。只在客户端用「供应商/模型」指定了供应商时调用；
    /// 请求体不是 JSON 对象时返回 nil，按原样转发
    static func rewritingModel(in body: Data, to model: String) -> Data? {
        guard let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        var updated = root
        updated["model"] = model
        return try? JSONSerialization.data(withJSONObject: updated)
    }

    func token(in request: HTTPRequest) -> String? {
        if let authorization = request.head.header("Authorization") {
            if authorization.lowercased().hasPrefix("bearer ") {
                return authorization.dropFirst(7).trimmingCharacters(in: .whitespaces)
            }
            return authorization.trimmingCharacters(in: .whitespaces)
        }
        return request.head.header("x-api-key")?.trimmingCharacters(in: .whitespaces)
    }

    /// 给客户端和日志看的上游错误摘要：去掉换行、截断，并抹掉可能被回显的凭据
    static func errorSummary(status: Int, text: String, secret: String) -> String {
        var flat = text
            .replacingOccurrences(of: secret, with: "••••")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if flat.count > errorTextLimit { flat = String(flat.prefix(errorTextLimit)) + "…" }
        return "HTTP \(status)" + (flat.isEmpty ? "" : " \(flat)")
    }

    static func describe(_ error: Error) -> String {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut: return "连接超时"
            case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed: return "无法连接到上游"
            case .secureConnectionFailed: return "TLS 握手失败"
            case .cancelled: return "请求被取消"
            default: return urlError.localizedDescription
            }
        }
        return error.localizedDescription
    }

    static func elapsed(since date: Date) -> Int {
        Int(Date().timeIntervalSince(date) * 1000)
    }
}
